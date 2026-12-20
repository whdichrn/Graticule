"""
NetCDF Metadata Reader.
Parses file metadata, dimensions, coordinates, and variables lazily without loading full data arrays into memory.
"""

from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple, Any
import os
import netCDF4
import xarray as xr
import numpy as np

from .npz_cache import NETCDF_LOCK, resolve_nc_path
from .projections import clean_extent_region, clean_float


@dataclass
class VarMeta:
    name: str
    dimensions: List[str]
    shape: Tuple[int, ...]
    dtype: str
    attrs: Dict[str, Any] = field(default_factory=dict)
    is_2d_plotable: bool = False
    is_track: bool = False

    # Identified axis dimensions
    x_dim: Optional[str] = None
    y_dim: Optional[str] = None
    slice_dims: List[str] = field(default_factory=list)  # Extra dimensions like time, level

    is_geographic: bool = True
    unsupported_reason: str = ""

    # Coordinate ranges [min, max]
    x_range: Optional[Tuple[float, float]] = None
    y_range: Optional[Tuple[float, float]] = None
    v_range: Optional[Tuple[float, float]] = None
    flag_values: List[float] = field(default_factory=list)
    flag_meanings: List[str] = field(default_factory=list)
    is_categorical: bool = False

    @property
    def is_plottable(self) -> bool:
        return self.is_2d_plotable or self.is_track

    @property
    def display_title(self) -> str:
        long_name = self.attrs.get("long_name") or self.attrs.get("standard_name") or self.name
        units = self.attrs.get("units")
        unit_str = str(units).strip() if units is not None else ""
        if unit_str and unit_str.lower() not in ("1", "none", "unitless", "-"):
            return f"{long_name} ({unit_str})"
        return str(long_name)


@dataclass
class DatasetMeta:
    file_path: str
    dimensions: Dict[str, int]
    dimension_coords: Dict[str, List[Any]]  # Coordinates values for sliders (e.g. time strings, levels)
    variables: Dict[str, VarMeta]
    global_attrs: Dict[str, Any]


class NetCDFMetadataReader:
    """Reads NetCDF metadata with lazy evaluation."""

    # Common coordinate keywords for geographic / cartesian identification
    X_KEYWORDS = {"lon", "longitude", "x", "glon", "xdim", "rlon"}
    Y_KEYWORDS = {"lat", "latitude", "y", "glat", "ydim", "rlat"}

    @staticmethod
    def _track_axes(ds):
        """Find paired geographic coordinates sharing one observation dimension."""
        axes = {}
        for name, var in ds.variables.items():
            if var.ndim != 1 or var.dtype.kind not in "iuf":
                continue
            standard = str(var.attrs.get("standard_name", "")).lower()
            units = str(var.attrs.get("units", "")).lower()
            if name.lower() in ("lon", "longitude") or standard == "longitude" or units in ("degrees_east", "degree_east"):
                axis = "lon"
            elif name.lower() in ("lat", "latitude") or standard == "latitude" or units in ("degrees_north", "degree_north"):
                axis = "lat"
            else:
                continue
            axes.setdefault(var.dims[0], {}).setdefault(axis, []).append(name)

        tracks = {}
        for dim, pair in axes.items():
            if len(pair.get("lon", [])) != 1 or len(pair.get("lat", [])) != 1:
                continue
            x, y = pair["lon"][0], pair["lat"][0]
            lon, lat = ds[x].values, ds[y].values
            valid = np.isfinite(lon) & np.isfinite(lat) & (np.abs(lat) <= 90)
            if not valid.any():
                continue
            lon, lat = lon[valid].astype(float), lat[valid].astype(float)
            # Keep tracks crossing Greenwich or the antimeridian together.
            lon = min((lon % 360, (lon + 180) % 360 - 180), key=np.ptp)
            w, e, s, n = map(float, (lon.min(), lon.max(), lat.min(), lat.max()))
            pad = max(0.01, 0.04 * max(e - w, n - s))
            # Leave room for a vertical track, without spanning more than a globe.
            width = min(360, max(e - w + 2 * pad, (n - s) / 2))
            dx = (width - (e - w)) / 2
            tracks[dim] = (x, y, (w - dx, e + dx), (max(-90, s - pad), min(90, n + pad)))
        return tracks

    @classmethod
    def open(cls, file_path: str) -> DatasetMeta:
        """Opens a NetCDF or NPZ dataset and extracts metadata lazily."""
        if not os.path.exists(file_path):
            raise FileNotFoundError(f"File not found: {file_path}")

        readable_path = resolve_nc_path(file_path)
        meta = DatasetMeta(os.path.abspath(file_path), {}, {}, {}, {})
        with NETCDF_LOCK, netCDF4.Dataset(readable_path) as root:
            cls._read_group(root, meta)
        return meta

    @classmethod
    def _read_group(cls, group, meta: DatasetMeta):
        # All xarray views borrow the same file handle until open() returns.
        ds = xr.open_dataset(xr.backends.NetCDF4DataStore(group))
        prefix = group.path.strip("/")
        if prefix:
            prefix += "/"
        else:
            meta.global_attrs = dict(ds.attrs)

        dimensions = {str(k): int(v) for k, v in ds.sizes.items()}

        # Spatial coordinate arrays are not copied into millions of Python objects.
        slice_names = set()
        for da in ds.data_vars.values():
            if da.ndim >= 2:
                slice_names.update(cls._identify_axes(list(da.dims), ds)[2])

        # Extract only slice coordinates used by sliders
        dim_coords: Dict[str, List[Any]] = {}
        for dim_name in slice_names:
            if dim_name in ds.coords:
                coord_vals = ds.coords[dim_name].isel({dim_name: slice(0, 10000)}).values
                # If time or datetime, format to readable string
                if np.issubdtype(coord_vals.dtype, np.datetime64):
                    dim_coords[dim_name] = [str(t)[:19] for t in coord_vals]
                else:
                    dim_coords[dim_name] = [
                        float(x) if isinstance(x, (np.floating, float)) else str(x)
                        for x in coord_vals
                    ]
            else:
                dim_coords[dim_name] = list(range(min(10000, dimensions[dim_name])))

        tracks = cls._track_axes(ds)

        # Process all data variables and coordinates (including 1D coords for CDL & Coordinates & Other)
        seen_var_names = set(ds.data_vars.keys())
        all_candidate_vars = list(ds.data_vars.items()) + [
            (k, v) for k, v in ds.coords.items() if k not in seen_var_names
        ]

        for var_name, da in all_candidate_vars:
            shape = tuple(da.shape)
            dims = [str(d) for d in da.dims]
            attrs = dict(da.attrs)
            is_coord_var = var_name in ds.coords and var_name not in seen_var_names

            if is_coord_var and len(shape) < 2:
                name = prefix + str(var_name)
                meta.variables[name] = VarMeta(
                    name=name,
                    dimensions=[prefix + d for d in dims],
                    shape=shape,
                    dtype=str(da.dtype),
                    attrs=attrs,
                    is_2d_plotable=False,
                    is_track=False,
                    x_dim=None,
                    y_dim=None,
                    slice_dims=[],
                    is_geographic=False,
                    unsupported_reason="",
                    x_range=None,
                    y_range=None,
                    v_range=None,
                )
                continue

            # Check if it's 2D or higher dimension (eligible for 2D map plot)
            is_2d_plotable = len(shape) >= 2 and np.issubdtype(da.dtype, np.number)

            x_dim, y_dim, slice_dims = cls._identify_axes(dims, ds)
            x_range = None
            y_range = None
            dx = 0.0
            dy = 0.0

            if x_dim and x_dim in ds.coords:
                x_vals = ds.coords[x_dim].values
                if len(x_vals) > 0 and np.issubdtype(x_vals.dtype, np.number):
                    x_range = (float(np.nanmin(x_vals)), float(np.nanmax(x_vals)))
                    if x_vals.ndim == 1 and len(x_vals) >= 2:
                        dx = abs(float(x_vals[1] - x_vals[0]))

            if y_dim and y_dim in ds.coords:
                y_vals = ds.coords[y_dim].values
                if len(y_vals) > 0 and np.issubdtype(y_vals.dtype, np.number):
                    y_range = (float(np.nanmin(y_vals)), float(np.nanmax(y_vals)))
                    if y_vals.ndim == 1 and len(y_vals) >= 2:
                        dy = abs(float(y_vals[1] - y_vals[0]))

            unsupported_reason = ""
            if is_2d_plotable:
                if dims[-2:] != [y_dim, x_dim]:
                    unsupported_reason = "GMT needs the last two dimensions in Y, X order. Transpose this variable before plotting."
                for axis in (x_dim, y_dim):
                    if axis in ds.coords:
                        vals = np.asarray(ds.coords[axis].values)
                        if vals.ndim != 1 or not np.issubdtype(vals.dtype, np.number) or vals.size < 2:
                            unsupported_reason = "GMT requires one-dimensional numeric spatial coordinates with at least two points."
                        elif not np.isfinite(vals).all() or not np.allclose(np.diff(vals), np.diff(vals)[0], rtol=1e-4, atol=max(1e-8, np.finfo(vals.dtype).eps * max(1.0, float(np.max(np.abs(vals))))*4) if np.issubdtype(vals.dtype, np.floating) else 1e-8):
                            unsupported_reason = "Irregular or curvilinear coordinates need regridding before GMT plotting."
                # A 2D auxiliary lon/lat coordinate means index axes are not geographic.
                if any(c.ndim == 2 and str(c.attrs.get("standard_name", c.name)).lower() in ("longitude", "latitude", "lon", "lat") for c in da.coords.values()):
                    unsupported_reason = "Curvilinear coordinates need regridding before GMT plotting."
            if unsupported_reason:
                is_2d_plotable = False
            x_units = str(ds[x_dim].attrs.get("units", "")).lower() if x_dim in ds else ""
            y_units = str(ds[y_dim].attrs.get("units", "")).lower() if y_dim in ds else ""
            is_geographic = bool((x_dim and x_dim.lower() in {"lon", "longitude", "glon"}) or
                                 ("degree" in x_units and "degree" in y_units))
            is_track = False
            if not is_coord_var and da.ndim == 1 and da.dtype.kind in "iuf":
                track = tracks.get(dims[0])
                if track and var_name not in track[:2]:
                    x_dim, y_dim, x_range, y_range = track
                    is_track = is_geographic = True
                    slice_dims = []
                elif not track:
                    unsupported_reason = "A track needs longitude and latitude on the same dimension as the observations."
            if x_dim and x_range is None and dimensions[x_dim] > 1:
                x_range = (0.0, float(dimensions[x_dim]-1))
            if y_dim and y_range is None and dimensions[y_dim] > 1:
                y_range = (0.0, float(dimensions[y_dim]-1))
            if x_range is not None and y_range is not None:
                cw, ce, cs, cn = clean_extent_region(
                    (*x_range, *y_range),
                    is_geographic=is_geographic,
                    dx=dx,
                    dy=dy,
                )
                x_range = (cw, ce)
                y_range = (cs, cn)
            else:
                if x_range is not None:
                    sx = abs(x_range[1] - x_range[0])
                    x_range = (clean_float(x_range[0], sx), clean_float(x_range[1], sx))
                if y_range is not None:
                    sy = abs(y_range[1] - y_range[0])
                    y_range = (clean_float(y_range[0], sy), clean_float(y_range[1], sy))

            # Check for explicit valid_range or actual_range in attributes
            v_range = None
            if "valid_range" in attrs:
                try:
                    v_range = (float(attrs["valid_range"][0]), float(attrs["valid_range"][1]))
                except Exception:
                    pass
            elif "actual_range" in attrs:
                try:
                    v_range = (float(attrs["actual_range"][0]), float(attrs["actual_range"][1]))
                except Exception:
                    pass

            flag_values: List[float] = []
            flag_meanings: List[str] = []
            if "flag_values" in attrs:
                try:
                    raw_flags = np.atleast_1d(np.asarray(attrs["flag_values"], dtype=float)).ravel()
                    seen_flags = set()
                    for fv in raw_flags:
                        val = float(fv)
                        if np.isfinite(val) and val not in seen_flags:
                            seen_flags.add(val)
                            flag_values.append(val)
                except Exception:
                    flag_values = []
            if "flag_meanings" in attrs:
                try:
                    raw_meanings = attrs["flag_meanings"]
                    if isinstance(raw_meanings, (list, tuple, np.ndarray)):
                        flag_meanings = [str(m) for m in raw_meanings]
                    else:
                        flag_meanings = [tok for tok in str(raw_meanings).split() if tok]
                except Exception:
                    flag_meanings = []
            is_categorical = 2 <= len(flag_values) <= 64
            if is_categorical and v_range is None:
                v_range = (float(min(flag_values)), float(max(flag_values)))

            name = prefix + str(var_name)
            if prefix and is_2d_plotable:
                is_2d_plotable = False
                unsupported_reason = "GMT cannot read grids inside NetCDF groups. Export the grid to a root variable first."
            if is_track and any(len((prefix + k).encode()) >= 64 or "," in k or "," in prefix
                                for k in (x_dim, y_dim, var_name)):
                is_track = False
                unsupported_reason = "GMT track column paths must be under 64 bytes and contain no commas."

            meta.variables[name] = VarMeta(
                name=name,
                dimensions=[prefix + d for d in dims],
                shape=shape,
                dtype=str(da.dtype),
                attrs=attrs,
                is_2d_plotable=is_2d_plotable,
                is_track=is_track,
                x_dim=prefix + x_dim if x_dim else None,
                y_dim=prefix + y_dim if y_dim else None,
                slice_dims=[prefix + d for d in slice_dims],
                x_range=x_range,
                y_range=y_range,
                v_range=v_range,
                flag_values=flag_values,
                flag_meanings=flag_meanings,
                is_categorical=is_categorical,
                is_geographic=is_geographic,
                unsupported_reason=unsupported_reason
            )

        meta.dimensions.update({prefix + k: v for k, v in dimensions.items()})
        meta.dimension_coords.update({prefix + k: v for k, v in dim_coords.items()})
        for child in group.groups.values():
            cls._read_group(child, meta)

    @classmethod
    def _identify_axes(cls, dims: List[str], ds=None) -> Tuple[Optional[str], Optional[str], List[str]]:
        """Prefer CF axis attributes, then exact names; never match 'x' in 'depth'."""
        if len(dims) < 2:
            return None, None, dims
        x_dim = y_dim = None
        for d in dims:
            attrs = ds[d].attrs if ds is not None and d in ds else {}
            axis = str(attrs.get("axis", "")).upper()
            standard = str(attrs.get("standard_name", "")).lower()
            units = str(attrs.get("units", "")).lower()
            if axis == "X" or standard in ("longitude", "projection_x_coordinate") or "degrees_east" in units:
                x_dim = d
            if axis == "Y" or standard in ("latitude", "projection_y_coordinate") or "degrees_north" in units:
                y_dim = d
        x_dim = x_dim or next((d for d in reversed(dims) if d.lower() in cls.X_KEYWORDS), None)
        y_dim = y_dim or next((d for d in reversed(dims) if d.lower() in cls.Y_KEYWORDS and d != x_dim), None)
        x_dim = x_dim or next(d for d in reversed(dims) if d != y_dim)
        y_dim = y_dim or next(d for d in reversed(dims) if d != x_dim)
        return x_dim, y_dim, [d for d in dims if d not in (x_dim, y_dim)]

    @staticmethod
    def build_gmt_grid_spec(file_path: str, var_meta: VarMeta, slice_indices: Dict[str, int]) -> str:
        """Build a GMT NetCDF table (?lon/lat/value) or grid (?temp[2,1]) source."""
        if var_meta.is_track:
            if slice_indices:
                raise ValueError("Track observations do not have slice dimensions.")
            # GMT uses commas when slashes are part of a group path.
            separator = "," if "/" in var_meta.name else "/"
            columns = separator.join((var_meta.x_dim, var_meta.y_dim, var_meta.name))
            return f"{resolve_nc_path(file_path)}?{columns}"
        if not var_meta.is_2d_plotable:
            raise ValueError(var_meta.unsupported_reason or "Select a numeric 2D grid variable.")
        unknown = set(slice_indices)-set(var_meta.slice_dims)
        if unknown:
            raise ValueError(f"Unknown slice dimensions: {', '.join(sorted(unknown))}")
        indices = []
        for dim in var_meta.slice_dims:
            index = slice_indices.get(dim, 0)
            size = var_meta.shape[var_meta.dimensions.index(dim)]
            if not isinstance(index, int) or not 0 <= index < size:
                raise ValueError(f"Slice {dim}={index} is outside 0..{size-1}.")
            indices.append(str(index))
        readable_path = resolve_nc_path(file_path)
        suffix = "["+",".join(indices)+"]" if indices else ""
        return f"{readable_path}?{var_meta.name}{suffix}"


def _cdl_escape(value: object) -> str:
    return (
        str(value)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
    )


def format_cdl(meta: DatasetMeta) -> str:
    """Format DatasetMeta as ncdump -h style CDL text."""
    base_name = Path(meta.file_path).stem
    lines: List[str] = [f"netcdf {base_name} {{"]

    if meta.dimensions:
        lines.append("dimensions:")
        for key in sorted(meta.dimensions):
            lines.append(f"\t{key} = {meta.dimensions[key]} ;")

    if meta.variables:
        lines.append("variables:")
        for var in meta.variables.values():
            dims = ", ".join(var.dimensions)
            lines.append(f"\t{var.dtype} {var.name}({dims}) ;")
            for attr_key, attr_val in var.attrs.items():
                lines.append(f'\t\t{var.name}:{attr_key} = "{_cdl_escape(attr_val)}" ;')

    if meta.global_attrs:
        lines.append("")
        lines.append("// global attributes:")
        for attr_key, attr_val in meta.global_attrs.items():
            lines.append(f'\t\t:{attr_key} = "{_cdl_escape(attr_val)}" ;')

    lines.append("}")
    return "\n".join(lines)
