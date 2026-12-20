"""Categorical palette definitions and GMT # CATEGORICAL CPT generation."""

import math
import os
from typing import List, Tuple

import numpy as np

from .npz_cache import NETCDF_LOCK
from .plot_config import _is_track_spec


CATEGORICAL_RGB: List[Tuple[int, int, int]] = [
    (31, 119, 180),
    (255, 127, 14),
    (44, 160, 44),
    (214, 39, 40),
    (148, 103, 189),
    (140, 86, 75),
    (227, 119, 194),
    (188, 189, 34),
    (23, 190, 207),
    (174, 199, 232),
    (255, 187, 120),
    (152, 223, 138),
    (255, 152, 150),
    (197, 176, 213),
    (196, 156, 148),
    (247, 182, 210),
    (219, 219, 141),
    (158, 218, 229),
    (57, 59, 121),
    (99, 121, 57),
    (140, 109, 49),
    (132, 60, 57),
    (123, 65, 115),
    (82, 84, 163),
]


def extract_categorical_values(engine, config, grid) -> List[float]:
    if config.flag_values:
        out: List[float] = []
        seen = set()
        for v in config.flag_values:
            fv = float(v)
            if math.isfinite(fv) and fv not in seen:
                seen.add(fv)
                out.append(fv)
        if out:
            return out[:64]

    if _is_track_spec(grid):
        values = np.unique(engine._track_values(grid, config.region, config.mask_mode))
        if values.size > 64:
            raise ValueError("Categorical mode requires at most 64 distinct track values.")
        return values.tolist()

    file_path, var_name, slice_tuple = engine._parse_grid_spec(grid)
    if os.path.isfile(file_path):
        try:
            import netCDF4

            with NETCDF_LOCK, netCDF4.Dataset(file_path, "r") as ds:
                vname = var_name or next(
                    (k for k, v in ds.variables.items() if k not in ds.dimensions and v.ndim >= 2),
                    None,
                )
                if vname and vname in ds.variables:
                    var = ds.variables[vname]
                    ny, nx = var.shape[-2], var.shape[-1]
                    sy = max(1, ny // 512)
                    sx = max(1, nx // 512)
                    indexer = tuple(slice_tuple) + (slice(None, None, sy), slice(None, None, sx))
                    arr = np.asarray(var[indexer], dtype=np.float64)
                    vals = np.unique(arr[np.isfinite(arr)])
                    del arr
                    if vals.size > 0:
                        return [float(v) for v in vals[:64]]
        except Exception:
            pass

    info = engine.get_grid_info(grid, scan=True)
    lo, hi = int(round(info["z_min"])), int(round(info["z_max"]))
    if hi >= lo and (hi - lo) < 64:
        return [float(v) for v in range(lo, hi + 1)]
    raise ValueError("Categorical mode requires CF flag_values or <= 64 distinct discrete values.")


def sample_cpt_colors(engine, cpt_name: str, count: int, reverse: bool) -> List[Tuple[int, int, int]]:
    n = max(1, count)
    name_low = (cpt_name or "").strip().lower()
    if name_low in ("categorical", "paired", ""):
        base = [CATEGORICAL_RGB[i % len(CATEGORICAL_RGB)] for i in range(n)]
        return list(reversed(base)) if reverse else base

    try:
        args = ["makecpt", f"-C{cpt_name}", f"-T0/{max(1, n - 1)}/{n}+n", "-Z"]
        if reverse:
            args.append("-Ic")
        out = engine._run(args).stdout
        parsed: List[Tuple[int, int, int]] = []
        for raw_line in out.splitlines():
            line = raw_line.strip()
            if not line or line.startswith(("#", "B", "F", "N")):
                continue
            cols = line.split()
            if len(cols) >= 2 and "/" in cols[1]:
                rgb = cols[1].split("/")
                if len(rgb) == 3:
                    parsed.append((int(float(rgb[0])), int(float(rgb[1])), int(float(rgb[2]))))
            elif len(cols) >= 4:
                parsed.append((int(float(cols[1])), int(float(cols[2])), int(float(cols[3]))))
        if len(parsed) >= n:
            return parsed[:n]
    except Exception:
        pass
    base = [CATEGORICAL_RGB[i % len(CATEGORICAL_RGB)] for i in range(n)]
    return list(reversed(base)) if reverse else base


def categorical_cpt_text(engine, config, grid) -> str:
    values = extract_categorical_values(engine, config, grid)
    meanings = list(config.flag_meanings or ())
    colors = sample_cpt_colors(engine, config.cpt, len(values), config.cpt_reverse)
    use_neutral_zero = (config.cpt or "").strip().lower() in ("categorical", "paired", "")

    lines = ["# COLOR_MODEL = RGB", "# CATEGORICAL"]
    for idx, val in enumerate(values):
        key = str(int(round(val))) if abs(val - round(val)) < 1e-6 else f"{val:g}"
        meaning = meanings[idx].strip() if idx < len(meanings) else ""
        r, g, b = colors[idx]
        if use_neutral_zero and abs(val) < 1e-9 and any(
            w in meaning.lower() for w in ("land", "none", "nodata", "background")
        ):
            r, g, b = (215, 215, 215)
        if len(values) <= 8 and meaning:
            clean_m = meaning.replace("_", " ")[:14].strip()
            label = f"{key} {clean_m}"
        else:
            label = key
        lines.append(f"{key}\t{r}/{g}/{b}\t;{label}")
    lines.extend(["B\tblack", "F\twhite", "N\t-" if _is_track_spec(grid) else f"N\t{config.nan_color}"])
    return "\n".join(lines) + "\n"
