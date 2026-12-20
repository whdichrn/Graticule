"""
GMT Execution Engine.
Manages GMT 6 subprocess execution, grid metadata & decimated previews,
inverse projection, and rendering dispatch. Domain helpers live in focused
sibling modules (plot_config, projections, cn_borders, cpt, gmt_script) and
are re-exported/delegated here for backwards compatibility.
"""

from collections import OrderedDict
from dataclasses import asdict, replace
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from typing import Any, Dict, List, Optional, Tuple
import uuid

import numpy as np

from . import cn_borders, cpt as cpt_mod, gmt_script, projections
from .npz_cache import NETCDF_LOCK, resolve_nc_path
from .plot_config import (
    CPT_OPTIONS,
    PALETTE_STOPS,
    PlotConfig,
    _is_track_spec,
    _track_columns,
    default_style_for_variable,
    parse_gmt_conf,
)
from .process_runner import ProcessRunner
from .slurm_executor import SlurmExecutor

__all__ = ["GMTEngine", "PlotConfig", "PALETTE_STOPS", "parse_gmt_conf", "_is_track_spec", "_track_columns"]


class GMTEngine:
    """Interface to the GMT 6 binary."""

    CPT_OPTIONS = CPT_OPTIONS
    CATEGORICAL_RGB = cpt_mod.CATEGORICAL_RGB
    PROJECTIONS = projections.BASELINE_PROJECTIONS
    SECTORS = projections.INTERRUPTED_OCEAN_SECTORS
    DEFAULT_CN_BORDER_DIR = cn_borders.DEFAULT_CN_BORDER_DIR

    @classmethod
    def get_recommended_projections(
        cls,
        region: Optional[Tuple[float, float, float, float]] = None,
        var_name: str = "",
        var_attrs: Optional[Dict[str, Any]] = None,
        is_track: bool = False,
    ) -> List[Tuple[str, str, str]]:
        return projections.get_recommended_projections(region, var_name, var_attrs, is_track=is_track)

    @staticmethod
    def default_style_for_variable(var_name: str) -> Tuple[str, bool]:
        return default_style_for_variable(var_name)

    @classmethod
    def find_cn_border_file(cls, variant: str = "l1", explicit_dir: str = "") -> Optional[str]:
        return cn_borders.find_cn_border_file(variant, explicit_dir)

    @classmethod
    def cn_border_status(cls, explicit_dir: str = "") -> Dict[str, Any]:
        return cn_borders.cn_border_status(explicit_dir)

    @classmethod
    def install_cn_border_from_zip(cls, zip_path: str, dest_dir: Optional[str] = None) -> Dict[str, Any]:
        return cn_borders.install_cn_border_from_zip(zip_path, dest_dir)

    @classmethod
    def download_cn_border_dataset(cls, dest_dir: Optional[str] = None) -> Dict[str, Any]:
        return cn_borders.download_cn_border_dataset(dest_dir)

    def __init__(self, gmt_bin: Optional[str] = None, enable_slurm: bool = True):
        self.gmt_bin = self._find_gmt(gmt_bin)
        if not self.gmt_bin:
            raise RuntimeError("GMT 6 was not found. Install GMT and Ghostscript in the Python environment, add GMT to PATH, or set GMT_BIN.")
        self._cache_owner = tempfile.TemporaryDirectory(prefix="graticule_cache_")
        self._temp_cache_dir = self._cache_owner.name
        self._grid_info_cache = OrderedDict()
        self._preview_cache = OrderedDict()
        self._dims_cache = OrderedDict()
        self._lock = threading.RLock()
        self._runner = ProcessRunner()
        self._slurm = SlurmExecutor(enabled=enable_slurm)

    @classmethod
    def _find_gmt(cls, explicit_path=None):
        candidates = [
            explicit_path,
            os.environ.get("GMT_BIN"),
            str(Path(sys.executable).parent / "gmt"),
            shutil.which("gmt"),
            "/opt/local/lib/gmt6/bin/gmt",
            "/opt/local/bin/gmt6",
            "/opt/local/bin/gmt",
            "/opt/homebrew/bin/gmt",
            "/usr/local/bin/gmt",
            "/usr/bin/gmt",
        ]
        return next((os.path.abspath(p) for p in candidates if p and os.path.isfile(p) and os.access(p, os.X_OK)), None)

    def close(self):
        self._runner.terminate_all()
        self._cache_owner.cleanup()

    def child_path(self, base_path: Optional[str] = None) -> str:
        """Build a child PATH containing GMT, MacPorts/Homebrew bins (for gs), and Python."""
        raw_path = os.environ.get("PATH", "") if base_path is None else base_path
        gmt_dir = os.path.dirname(self.gmt_bin)
        candidates: List[str] = [gmt_dir]

        gmt_path = Path(self.gmt_bin)
        for parent in gmt_path.parents:
            if parent.name.startswith("gmt") and parent.parent.name == "lib":
                prefix_bin = str(parent.parent.parent / "bin")
                candidates.append(prefix_bin)
                break

        candidates.extend([
            str(Path(sys.executable).parent),
            "/opt/local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ])
        candidates.extend(raw_path.split(os.pathsep) if raw_path else [])
        candidates.extend(["/usr/bin", "/bin"])

        seen = set()
        ordered: List[str] = []
        for entry in candidates:
            if entry and entry not in seen:
                seen.add(entry)
                ordered.append(entry)
        return os.pathsep.join(ordered)

    def _env(self, directory):
        env = os.environ.copy()
        env.update(
            GMT_USERDIR=directory,
            GMT_TMPDIR=directory,
            GMT_SESSION_NAME=uuid.uuid4().hex,
            GMT_HISTORY="false",
        )
        env["PATH"] = self.child_path(env.get("PATH", ""))
        return env

    def _run(self, args, input=None):
        """Classic operations have isolated histories and never modify the user's cwd."""
        with tempfile.TemporaryDirectory() as td:
            res = self._runner.run(
                [self.gmt_bin, *args, "--GMT_HISTORY=false"],
                input=input,
                cwd=td,
                env=self._env(td),
                timeout=180,
            )
        if res.returncode:
            raise RuntimeError(f"GMT {args[0]} failed:\n{res.stderr.strip()}")
        return res

    @staticmethod
    def _remember(cache, key, value, limit=64):
        cache[key] = value
        cache.move_to_end(key)
        while len(cache) > limit:
            _, old = cache.popitem(last=False)
            if isinstance(old, str) and os.path.isfile(old):
                os.unlink(old)
        return value

    @staticmethod
    def _resolve_grid_spec(grid_spec: str) -> str:
        file_path, var_name, slice_tuple = GMTEngine._parse_grid_spec(grid_spec)
        if not file_path or not file_path.lower().endswith(".npz"):
            return grid_spec
        resolved = resolve_nc_path(file_path)
        if var_name is None:
            return resolved
        suffix = "[" + ",".join(str(i) for i in slice_tuple) + "]" if slice_tuple else ""
        return f"{resolved}?{var_name}{suffix}"

    @staticmethod
    def _source_key(grid_spec):
        resolved_spec = GMTEngine._resolve_grid_spec(grid_spec)
        path = resolved_spec.split("?", 1)[0]
        stat = os.stat(path)
        return resolved_spec, stat.st_mtime_ns, stat.st_size

    def get_version(self):
        return subprocess.run([self.gmt_bin, "--version"], capture_output=True, text=True, check=True).stdout.strip()

    def get_grid_info(self, grid_spec, force_refresh=False, scan=True):
        grid_spec = self._resolve_grid_spec(grid_spec)
        key = self._source_key(grid_spec) + (scan,)
        with self._lock:
            if not force_refresh and key in self._grid_info_cache:
                return self._grid_info_cache[key].copy()
        args = ["grdinfo", grid_spec, "-Cn"]
        if scan:
            args.append("-M")
        tokens = self._run(args).stdout.split()
        if len(tokens) < 10:
            raise ValueError("GMT returned incomplete grid metadata.")
        names = ("x_min", "x_max", "y_min", "y_max", "z_min", "z_max", "dx", "dy", "nx", "ny")
        info = {name: (int(float(val)) if name in ("nx", "ny") else float(val)) for name, val in zip(names, tokens)}
        info["file"] = grid_spec
        with self._lock:
            self._remember(self._grid_info_cache, key, info)
        return info.copy()

    @staticmethod
    def _parse_grid_spec(grid_spec: str) -> Tuple[str, Optional[str], Tuple[int, ...]]:
        if "?" not in grid_spec:
            return grid_spec, None, ()
        file_path, rest = grid_spec.split("?", 1)
        if "[" in rest and rest.endswith("]"):
            var_part, idx_part = rest[:-1].split("[", 1)
            indices = tuple(int(x.strip()) for x in idx_part.split(",") if x.strip())
            return file_path, (var_part or None), indices
        return file_path, (rest or None), ()

    @staticmethod
    def _region_covers_grid(region: Optional[Tuple[float, float, float, float]], info: Dict[str, Any]) -> bool:
        if region is None:
            return True
        w, e, s, n = region
        dx = max(0.0, float(info.get("dx", 0.0)))
        dy = max(0.0, float(info.get("dy", 0.0)))
        covers_x = (w <= info["x_min"] + dx and e >= info["x_max"] - dx) or (
            (info["x_max"] - info["x_min"]) >= 359.5 and (e - w) >= 359.5
        )
        covers_y = s <= info["y_min"] + dy and n >= info["y_max"] - dy
        return covers_x and covers_y

    @staticmethod
    def _estimated_cells(info: Dict[str, Any], region: Optional[Tuple[float, float, float, float]]) -> float:
        nx = max(1, int(info["nx"]))
        ny = max(1, int(info["ny"]))
        if region is None:
            return float(nx * ny)
        w, e, s, n = region
        dx = max(1e-12, float(info["dx"]))
        dy = max(1e-12, float(info["dy"]))
        span_x = max(0.0, min(e, info["x_max"]) - max(w, info["x_min"]))
        span_y = max(0.0, min(n, info["y_max"]) - max(s, info["y_min"]))
        if span_x <= 0.0 or span_y <= 0.0:
            span_x = min(e - w, info["x_max"] - info["x_min"])
            span_y = min(n - s, info["y_max"] - info["y_min"])
        est_nx = min(nx, max(1.0, span_x / dx + 1.0))
        est_ny = min(ny, max(1.0, span_y / dy + 1.0))
        return est_nx * est_ny

    @staticmethod
    def _sample_grid(var, indices, rows, cols):
        """Gather source samples in output order without rereading compressed tiles."""
        out = np.empty((len(rows), len(cols)), dtype=np.float32)
        chunks = var.chunking()
        span = var.shape[-1]
        if chunks and chunks != "contiguous":
            chunk_bytes = math.prod(chunks) * var.dtype.itemsize
            budget = 16 * 1024**2
            cache_bytes, slots, _ = var.get_var_chunk_cache()
            if cache_bytes < 2 * budget:
                var.set_var_chunk_cache(size=2 * budget)
            per_band = max(1, min(budget // chunk_bytes, slots // 2))
            span = chunks[-1] * per_band

        bands = cols // span
        for band in np.unique(bands):
            dst = np.flatnonzero(bands == band)
            src = cols[dst]
            left, right = int(src.min()), int(src.max()) + 1
            local_cols = src - left
            for i, row in enumerate(rows):
                if i and row == rows[i - 1]:
                    out[i, dst] = out[i - 1, dst]
                    continue
                data = var[indices + (int(row), slice(left, right))]
                selected = data[local_cols]
                out[i, dst] = np.ma.asarray(selected, dtype=np.float32).filled(np.nan)
        return out

    def _fast_netcdf_subgrid(
        self,
        grid_spec: str,
        region: Optional[Tuple[float, float, float, float]],
        target_path: str,
        max_nx: int = 2000,
        max_ny: int = 1000,
    ) -> bool:
        """Decimate a regular NetCDF grid without loading the full array into RAM."""
        file_path, var_name, slice_tuple = self._parse_grid_spec(grid_spec)
        if not os.path.isfile(file_path):
            return False
        try:
            import netCDF4
        except ImportError:
            return False

        try:
            with NETCDF_LOCK, netCDF4.Dataset(file_path, "r") as ds:
                if var_name is None:
                    var_name = next(
                        (
                            k for k, v in ds.variables.items()
                            if k not in ds.dimensions and v.ndim >= 2 and np.issubdtype(v.dtype, np.number)
                        ),
                        None,
                    )
                if not var_name or var_name not in ds.variables:
                    return False
                var = ds.variables[var_name]
                if var.ndim < 2 or len(slice_tuple) + 2 != var.ndim:
                    return False
                y_dim, x_dim = var.dimensions[-2], var.dimensions[-1]
                if y_dim not in ds.variables or x_dim not in ds.variables:
                    return False

                x_var = ds.variables[x_dim]
                y_var = ds.variables[y_dim]
                x_vals = np.asarray(x_var[:], dtype=np.float64)
                y_vals = np.asarray(y_var[:], dtype=np.float64)
                if x_vals.ndim != 1 or y_vals.ndim != 1 or x_vals.size < 2 or y_vals.size < 2:
                    return False
                if not (np.isfinite(x_vals).all() and np.isfinite(y_vals).all()):
                    return False

                dx_diffs = np.diff(x_vals)
                dy_diffs = np.diff(y_vals)
                if abs(dx_diffs[0]) <= 0 or abs(dy_diffs[0]) <= 0:
                    return False
                if not (
                    np.allclose(dx_diffs, dx_diffs[0], rtol=1e-4, atol=1e-8)
                    and np.allclose(dy_diffs, dy_diffs[0], rtol=1e-4, atol=1e-8)
                ):
                    return False

                nx_src = int(x_vals.size)
                ny_src = int(y_vals.size)
                x_min = float(min(x_vals[0], x_vals[-1]))
                x_max = float(max(x_vals[0], x_vals[-1]))
                y_min = float(min(y_vals[0], y_vals[-1]))
                y_max = float(max(y_vals[0], y_vals[-1]))
                dx_signed = float(x_vals[-1] - x_vals[0]) / float(nx_src - 1)
                dy_signed = float(y_vals[-1] - y_vals[0]) / float(ny_src - 1)
                dx_src = abs(dx_signed)
                dy_src = abs(dy_signed)

                x_units = str(getattr(x_var, "units", "")).lower()
                y_units = str(getattr(y_var, "units", "")).lower()
                x_std = str(getattr(x_var, "standard_name", "")).lower()
                y_std = str(getattr(y_var, "standard_name", "")).lower()
                is_geo = (
                    (x_dim.lower() in ("lon", "longitude", "glon") or "degree" in x_units or x_std == "longitude")
                    and (y_dim.lower() in ("lat", "latitude", "glat") or "degree" in y_units or y_std == "latitude")
                )
                is_global_x = is_geo and ((x_max - x_min + dx_src) >= 359.9)
                is_global_y = is_geo and ((y_max - y_min + dy_src) >= 179.9)

                if region is None:
                    out_w, out_e = ((-180.0, 180.0) if x_min < -1.0 else (0.0, 360.0)) if is_global_x else (x_min, x_max)
                    out_s, out_n = (-90.0, 90.0) if is_global_y else (y_min, y_max)
                else:
                    rw, re_, rs, rn = region
                    if is_global_x and (re_ - rw) >= 359.0:
                        out_w, out_e = (-180.0, 180.0) if rw < -1.0 else (0.0, 360.0)
                    elif is_global_x:
                        out_w, out_e = rw - dx_src, re_ + dx_src
                    else:
                        out_w = max(x_min, rw - dx_src)
                        out_e = min(x_max, re_ + dx_src)

                    if is_global_y and (rn - rs) >= 179.0:
                        out_s, out_n = -90.0, 90.0
                    else:
                        out_s = -90.0 if (is_global_y and rs <= -89.9) else max(y_min, rs - dy_src)
                        out_n = 90.0 if (is_global_y and rn >= 89.9) else min(y_max, rn + dy_src)

                if out_e <= out_w or out_n <= out_s:
                    return False

                sub_nx = max(2, int(round((out_e - out_w) / dx_src)) + 1)
                sub_ny = max(2, int(round((out_n - out_s) / dy_src)) + 1)
                target_nx = min(sub_nx, max_nx)
                target_ny = min(sub_ny, max_ny)

                out_x = np.linspace(out_w, out_e, target_nx, dtype=np.float64)
                out_y = np.linspace(out_s, out_n, target_ny, dtype=np.float64)

                src_y_idx = np.clip(np.rint((out_y - float(y_vals[0])) / dy_signed).astype(np.int64), 0, ny_src - 1)
                if is_global_x:
                    if dx_signed > 0:
                        src_x_idx = np.rint(((out_x - float(x_vals[0])) % 360.0) / dx_src).astype(np.int64) % nx_src
                    else:
                        src_x_idx = np.rint(((float(x_vals[0]) - out_x) % 360.0) / dx_src).astype(np.int64) % nx_src
                else:
                    src_x_idx = np.clip(np.rint((out_x - float(x_vals[0])) / dx_signed).astype(np.int64), 0, nx_src - 1)

                var.set_auto_maskandscale(True)
                out = self._sample_grid(var, slice_tuple, src_y_idx, src_x_idx)

                with netCDF4.Dataset(target_path, "w", format="NETCDF4_CLASSIC") as dst:
                    dst.Conventions = "CF-1.7"
                    y_out_name = "lat" if is_geo else "y"
                    x_out_name = "lon" if is_geo else "x"
                    dst.createDimension(y_out_name, target_ny)
                    dst.createDimension(x_out_name, target_nx)

                    vy = dst.createVariable(y_out_name, "f8", (y_out_name,))
                    vx = dst.createVariable(x_out_name, "f8", (x_out_name,))
                    vy[:] = out_y
                    vx[:] = out_x
                    vx.actual_range = [float(out_w), float(out_e)]
                    vy.actual_range = [float(out_s), float(out_n)]
                    if is_geo:
                        vx.long_name = "longitude"
                        vx.units = "degrees_east"
                        vx.standard_name = "longitude"
                        vx.axis = "X"
                        vy.long_name = "latitude"
                        vy.units = "degrees_north"
                        vy.standard_name = "latitude"
                        vy.axis = "Y"

                    vz = dst.createVariable("z", "f4", (y_out_name, x_out_name), fill_value=np.float32(np.nan))
                    vz.node_offset = 0
                    vz[:] = out
                    finite_mask = np.isfinite(out)
                    if finite_mask.any():
                        vz.actual_range = [
                            float(out.min(where=finite_mask, initial=np.inf)),
                            float(out.max(where=finite_mask, initial=-np.inf)),
                        ]
                    for attr_name in ("long_name", "standard_name", "units"):
                        if hasattr(var, attr_name):
                            setattr(vz, attr_name, getattr(var, attr_name))
            return True
        except (OSError, RuntimeError, ValueError):
            if os.path.exists(target_path):
                try:
                    os.unlink(target_path)
                except OSError:
                    pass
            return False

    def _track_values(self, spec, region, mask_mode):
        args = ["select", spec, "-fg", "-s", "-o2", "--FORMAT_FLOAT_OUT=%.17g", "--IO_SEGMENT_MARKER=B"]
        if region:
            args.append(self._region_flag(region))
        if mask_mode != "none":
            args.extend(["-Dl", "-Nk/s" if mask_mode == "land" else "-Ns/k"])
        values = np.fromstring(self._run(args).stdout, sep=" ")
        values = values[np.isfinite(values)]
        if not values.size:
            variable = spec.rsplit("/", 1)[-1]
            raise ValueError(f"No valid track observations for {variable} in this region. Check missing values and masking.")
        return values

    def get_masked_grid_info(self, grid_spec, region, mask_mode):
        key = self._source_key(grid_spec) + (tuple(region) if region else None, mask_mode)
        with self._lock:
            if key in self._grid_info_cache:
                return self._grid_info_cache[key].copy()

        if _is_track_spec(grid_spec):
            values = self._track_values(grid_spec, region, mask_mode)
            info = dict(file=grid_spec, z_min=float(values.min()), z_max=float(values.max()))
            with self._lock:
                self._remember(self._grid_info_cache, key, info)
            return info.copy()

        base_info = self.get_grid_info(grid_spec, scan=False)
        scan_source = grid_spec
        if self._estimated_cells(base_info, region) > 16_000_000:
            scan_source = self._get_or_create_preview_grid(
                grid_spec,
                region,
                max_nx=4000,
                max_ny=2000,
                cell_threshold=16_000_000,
            )
            base_info = self.get_grid_info(scan_source, scan=False)

        with tempfile.TemporaryDirectory(dir=self._temp_cache_dir) as td:
            grid = scan_source
            if region and not self._region_covers_grid(region, base_info):
                cut_region = tuple(region)
                if (base_info["x_max"] - base_info["x_min"]) >= 359.5 and (cut_region[1] - cut_region[0]) >= 359.5:
                    cut_region = (base_info["x_min"], base_info["x_max"], cut_region[2], cut_region[3])
                grid = os.path.join(td, "cut.nc")
                self._run(["grdcut", scan_source, self._region_flag(cut_region), f"-G{grid}"])
            if mask_mode != "none":
                mask = os.path.join(td, "mask.nc")
                masked = os.path.join(td, "masked.nc")
                self._run(["grdlandmask", f"-R{grid}", f"-G{mask}", "-N1/NaN" if mask_mode == "land" else "-NNaN/1", "-Dl"])
                self._run(["grdmath", grid, mask, "MUL", "=", masked])
                grid = masked
            info = self.get_grid_info(grid)
        if not all(math.isfinite(info[k]) for k in ("z_min", "z_max")):
            raise ValueError("The selected region/slice contains no finite, unmasked data.")
        info["file"] = grid_spec
        with self._lock:
            self._remember(self._grid_info_cache, key, info)
        return info

    @staticmethod
    def _region_flag(region):
        return gmt_script.region_flag(region)

    @staticmethod
    def _projection_settings(gmt_conf):
        return tuple((k, v) for k, v in parse_gmt_conf(gmt_conf).items() if k.startswith("PROJ_") and k != "PROJ_LENGTH_UNIT")

    def get_map_dimensions_cm(self, region, projection, gmt_conf=""):
        if projection == "IntMollOcean":
            return 36.0, 18.0
        key = (tuple(region) if region else (0, 360, -90, 90), projection, self._projection_settings(gmt_conf))
        with self._lock:
            if key in self._dims_cache:
                return self._dims_cache[key]
        values = self._run(
            ["mapproject", self._region_flag(key[0]), f"-J{projection}", "-W", "-Dc", *[f"--{k}={v}" for k, v in key[2]]]
        ).stdout.split()
        dims = tuple(map(float, values[:2]))
        if len(dims) != 2 or not all(math.isfinite(x) and 0 < x < 500 for x in dims):
            raise ValueError("Projection has invalid or excessive map dimensions. Check its parameters and region.")
        with self._lock:
            self._remember(self._dims_cache, key, dims)
        return dims

    def inverse_project_points(self, points, region, projection, dims_cm, gmt_conf=""):
        """Exact GMT inverse, in a single batch; blank map corners remain NaN."""
        points = np.asarray(points, dtype=float).reshape(-1, 2)
        result = np.full_like(points, np.nan)
        if projection == "IntMollOcean":
            xy = points * np.asarray(dims_cm)
            for clon, width, sector, ox, oy in self.SECTORS:
                dims = self.get_map_dimensions_cm(sector, f"W{clon}/{width}c", gmt_conf)
                inside = (
                    (xy[:, 0] >= ox) & (xy[:, 0] <= ox + dims[0])
                    & (xy[:, 1] >= oy) & (xy[:, 1] <= oy + dims[1])
                )
                if inside.any():
                    local = (xy[inside] - [ox, oy]) / dims
                    vals = self.inverse_project_points(local, sector, f"W{clon}/{width}c", dims, gmt_conf)
                    ids = np.flatnonzero(inside)
                    good = np.isfinite(vals).all(axis=1)
                    result[ids[good]] = vals[good]
            return result
        text = "\n".join(f"{u*dims_cm[0]:.15g}\t{v*dims_cm[1]:.15g}" for u, v in points)
        res = self._run(
            [
                "mapproject", self._region_flag(region), f"-J{projection}", "-I", "-Dc",
                "--FORMAT_FLOAT_OUT=%.15g", *[f"--{k}={v}" for k, v in self._projection_settings(gmt_conf)],
            ],
            input=text,
        )
        rows = res.stdout.splitlines()
        if len(rows) != len(points):
            return result
        for i, row in enumerate(rows):
            try:
                result[i] = list(map(float, row.split()[:2]))
            except ValueError:
                continue
        if not projection.startswith(("X", "x")):
            w, e, s, n = region
            result[:, 0] += 360 * np.round(((w + e) / 2 - result[:, 0]) / 360)
            eps = 1e-6
            good = (
                (result[:, 0] >= w - eps) & (result[:, 0] <= e + eps)
                & (result[:, 1] >= s - eps) & (result[:, 1] <= n + eps)
            )
            result[~good] = np.nan
        result[~np.isfinite(result).all(axis=1)] = np.nan
        return result

    def inverse_project_point(self, u, v, region, projection, dims_cm, gmt_conf=""):
        return tuple(self.inverse_project_points([(u, v)], region, projection, dims_cm, gmt_conf)[0])

    def compute_selection_region(
        self,
        u0: float,
        v0: float,
        u1: float,
        v1: float,
        region: Tuple[float, float, float, float],
        projection: str,
        dims_cm: Tuple[float, float],
        gmt_conf: str = "",
        exact: bool = False,
    ) -> Optional[Tuple[float, float, float, float]]:
        return projections.compute_selection_region(
            self.inverse_project_points, u0, v0, u1, v1, region, projection, dims_cm, gmt_conf, exact=exact
        )

    def _get_or_create_preview_grid(
        self,
        grid_spec,
        region,
        max_nx: int = 2000,
        max_ny: int = 1000,
        cell_threshold: int = 3_000_000,
    ):
        if _is_track_spec(grid_spec):
            return grid_spec
        info = self.get_grid_info(grid_spec, scan=False)
        r = tuple(region) if region else tuple(info[k] for k in ("x_min", "x_max", "y_min", "y_max"))
        cells = self._estimated_cells(info, r)
        if cells <= cell_threshold:
            return grid_spec
        key = self._source_key(grid_spec) + (r, max_nx, max_ny)
        with self._lock:
            if key in self._preview_cache and os.path.isfile(self._preview_cache[key]):
                self._preview_cache.move_to_end(key)
                return self._preview_cache[key]
            target = os.path.join(self._temp_cache_dir, uuid.uuid4().hex + ".nc")
            if not self._fast_netcdf_subgrid(grid_spec, region, target, max_nx=max_nx, max_ny=max_ny):
                if cells > 50_000_000:
                    raise RuntimeError(
                        "Grid exceeds 50M cells and is not a standard NetCDF regular grid; "
                        "crop the region or pre-resample before plotting."
                    )
                self._run(["grdsample", grid_spec, self._region_flag(r), f"-I{max_nx}+n/{max_ny}+n", f"-G{target}", "-nl+c"])
            return self._remember(self._preview_cache, key, target, 8)

    def resolve_config(self, config):
        config = replace(config, grid_spec=self._resolve_grid_spec(config.grid_spec), slice_indices=dict(config.slice_indices))
        if config.region is None and _is_track_spec(config.grid_spec):
            from .nc_reader import NetCDFMetadataReader
            path = config.grid_spec.partition("?")[0]
            track = NetCDFMetadataReader.open(path).variables[_track_columns(config.grid_spec)[-1]]
            if not track.is_track:
                raise ValueError("Invalid track coordinates.")
            config.region = (*track.x_range, *track.y_range)
        if config.region is None:
            info = self.get_grid_info(config.grid_spec, scan=False)
            config.region = projections.clean_extent_region(
                tuple(info[k] for k in ("x_min", "x_max", "y_min", "y_max")),
                is_geographic=config.is_geographic,
                dx=float(info.get("dx", 0.0)),
                dy=float(info.get("dy", 0.0)),
            )
        if config.projection_mode == "auto":
            config.projection = self.get_recommended_projections(
                config.region, config.variable_name, {"description": config.variable_description},
                is_track=_is_track_spec(config.grid_spec),
            )[0][1] if config.is_geographic else "X16c/10c"
        if os.path.isfile(config.cpt):
            config.cpt = os.path.abspath(config.cpt)
        config.validate()
        if _is_track_spec(config.grid_spec) and (config.cpt_range or config.cpt_categorical):
            self.get_masked_grid_info(config.grid_spec, config.region, config.mask_mode)
        if config.cpt_categorical:
            if config.cpt_range is None:
                if config.flag_values:
                    lo, hi = float(min(config.flag_values)), float(max(config.flag_values))
                    config.cpt_range = (lo, hi) if lo < hi else (lo - 1.0, hi + 1.0)
                else:
                    config.cpt_range = (0.0, 1.0)
            return config
        if config.cpt_range is None:
            scan_grid = self._get_or_create_preview_grid(config.grid_spec, config.region) if config.preview else config.grid_spec
            info = self.get_masked_grid_info(scan_grid, config.region, config.mask_mode)
            lo, hi = info["z_min"], info["z_max"]
            if config.symmetric_cpt:
                hi = max(abs(lo), abs(hi))
                lo = -hi
            config.cpt_range = (lo, hi) if lo < hi else (lo - 1, hi + 1)
        return config

    # Delegating wrappers preserving full backwards compatibility with internal/test callers.
    def _frame_args(self, config, title=True):
        return gmt_script.frame_args(config, title=title)

    @staticmethod
    def _ps_escape(text):
        return gmt_script.ps_escape(text)

    @classmethod
    def _label(cls, text):
        return gmt_script.label_text(text)

    @staticmethod
    def _ps_unescape(text):
        return gmt_script.ps_unescape(text)

    def _coast_command(self, config):
        return gmt_script.coast_command(config)

    @staticmethod
    def _settings(config):
        return gmt_script.gmt_settings(config)

    @staticmethod
    def _merge_options(base, extra):
        return gmt_script.merge_options(base, extra)

    def _extract_categorical_values(self, config, grid) -> List[float]:
        return cpt_mod.extract_categorical_values(self, config, grid)

    def _sample_cpt_colors(self, cpt_name: str, count: int, reverse: bool) -> List[Tuple[int, int, int]]:
        return cpt_mod.sample_cpt_colors(self, cpt_name, count, reverse)

    def _categorical_cpt_text(self, config, grid) -> str:
        return cpt_mod.categorical_cpt_text(self, config, grid)

    def _commands(self, config, target, fmt, grid=None, cat_cpt_path=None):
        return gmt_script.build_commands(self, config, target, fmt, grid=grid, cat_cpt_path=cat_cpt_path)

    @staticmethod
    def _output_spec(path):
        base, ext = os.path.splitext(os.path.abspath(path))
        fmt = ext.lower().lstrip(".")
        fmt = {"jpeg": "jpg", "tiff": "tif"}.get(fmt, fmt)
        if fmt not in ("png", "pdf", "jpg", "svg", "eps", "tif", "ps"):
            raise ValueError("Output requires a supported extension: png, pdf, jpg, svg, eps, tif, ps.")
        return base, fmt

    def render(self, config, output_image_path, *, canvas_pixels=None):
        config = self.resolve_config(config)
        target, fmt = self._output_spec(output_image_path)
        Path(target).parent.mkdir(parents=True, exist_ok=True)
        dims = self.get_map_dimensions_cm(config.region, config.projection, config.gmt_conf)
        if _is_track_spec(config.grid_spec):
            grid = config.grid_spec
        elif config.preview:
            grid = self._get_or_create_preview_grid(config.grid_spec, config.region)
        else:
            info = self.get_grid_info(config.grid_spec, scan=False)
            if self._estimated_cells(info, config.region) > 25_000_000:
                max_nx = min(6000, max(4000, int(dims[0] / 2.54 * config.dpi * 1.5)))
                max_ny = min(3000, max(2000, int(dims[1] / 2.54 * config.dpi * 1.5)))
                grid = self._get_or_create_preview_grid(
                    config.grid_spec,
                    config.region,
                    max_nx=max_nx,
                    max_ny=max_ny,
                    cell_threshold=25_000_000,
                )
            else:
                grid = config.grid_spec
        render_cfg = config
        if config.preview and canvas_pixels:
            fit = min(px * 2.54 / cm for px, cm in zip(canvas_pixels, dims))
            render_cfg = replace(config, dpi=min(config.dpi, max(96, math.ceil(fit))))
        elif config.preview and config.dpi >= 120:
            if config.projection == "IntMollOcean":
                render_dpi = min(220, max(config.dpi, 180)) if config.dpi <= 220 else config.dpi
            else:
                target_dpi = int(round(2100.0 * 2.54 / max(1.0, max(dims[0], dims[1]))))
                render_dpi = min(300, max(config.dpi, target_dpi))
            if render_dpi != config.dpi:
                render_cfg = replace(config, dpi=render_dpi)
        with tempfile.TemporaryDirectory() as td:
            env = self._env(td)
            if fmt != "ps" and not shutil.which("gs", path=env["PATH"]):
                raise RuntimeError(
                    "Ghostscript (gs) was not found in PATH for psconvert. "
                    "Install Ghostscript (for example via conda/micromamba, Homebrew, or MacPorts) and ensure gs is accessible."
                )
            cat_cpt_path = None
            if render_cfg.cpt_categorical:
                cat_cpt_path = os.path.join(td, "categorical.cpt")
                Path(cat_cpt_path).write_text(self._categorical_cpt_text(render_cfg, grid), encoding="utf-8")
            ps_target = os.path.join(td, "map")
            for args in self._commands(render_cfg, ps_target, "ps", grid, cat_cpt_path=cat_cpt_path):
                res = self._runner.run([self.gmt_bin, *args], cwd=td, env=env, timeout=180)
                if res.returncode:
                    raise RuntimeError(f"GMT {args[0]} failed:\n{res.stderr.strip()}")
            psfile = ps_target + ".ps"
            if fmt == "ps":
                shutil.copyfile(psfile, output_image_path)
                return config
            code = {"png": "g", "jpg": "j", "pdf": "f", "eps": "e", "tif": "t", "svg": "f"}[fmt]
            conv_target = os.path.join(td, "converted")
            res = self._runner.run(
                [self.gmt_bin, "psconvert", psfile, "-A", f"-T{code}", f"-E{render_cfg.dpi}", f"-F{conv_target}", "-V"],
                cwd=td,
                env=env,
                timeout=180,
            )
            if res.returncode:
                raise RuntimeError(f"GMT psconvert failed:\n{res.stderr}")
            ext = "pdf" if fmt == "svg" else fmt
            rendered = conv_target + "." + ext
            if fmt == "svg":
                cairo = shutil.which("pdftocairo", path=env["PATH"])
                if not cairo:
                    raise RuntimeError("SVG export requires pdftocairo (Poppler). PDF export is also available.")
                self._runner.run([cairo, "-svg", rendered, conv_target + ".svg"], timeout=180, check=True)
                rendered = conv_target + ".svg"
            shutil.copyfile(rendered, output_image_path)
            match = re.search(r"\[([-+\d.eE]+) ([-+\d.eE]+) ([-+\d.eE]+) ([-+\d.eE]+)\]", res.stderr)
            if fmt in ("png", "jpg", "tif") and match:
                xmin, ymin, xmax, ymax = map(float, match.groups())
                scale = render_cfg.dpi / 72
                pt = 72 / 2.54
                bbox = [
                    (5 * pt - xmin) * scale,
                    (ymax - (5 + dims[1]) * pt) * scale,
                    ((5 + dims[0]) * pt - xmin) * scale,
                    (ymax - 5 * pt) * scale,
                ]
                metadata = {"bbox": bbox, "dims_cm": dims, "config": asdict(config)}
                Path(str(output_image_path) + ".map.json").write_text(json.dumps(metadata), encoding="utf-8")
        return config

    def generate_script(self, config, output_filename="output.png"):
        return gmt_script.generate_script(self, config, output_filename=output_filename)

    @classmethod
    def parse_script_to_config(cls, script_text, fallback_config):
        return gmt_script.parse_script_to_config(script_text, fallback_config)
