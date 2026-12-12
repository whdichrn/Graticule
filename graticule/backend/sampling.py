"""Read nearby source values without loading a complete raster."""
import numpy as np
import netCDF4

from .gmt_engine import GMTEngine, _is_track_spec
from .npz_cache import NETCDF_LOCK


class ValueSampler:
    """One cached grid tile or track, invalidated on file and slice changes."""

    def __init__(self):
        self.key = None
        self.axes = None
        self.tile = None

    def sample(self, spec, x, y, geographic, tolerance):
        key = GMTEngine._source_key(spec)
        path, name, indices = GMTEngine._parse_grid_spec(key[0])
        if self.key != key:
            with NETCDF_LOCK, netCDF4.Dataset(path) as ds:
                if _is_track_spec(spec):
                    if any(ds[k].ndim != 1 for k in name.split("/")):
                        return None
                    axes = tuple(np.ma.asarray(ds[k][:], dtype=float).filled(np.nan)
                                 for k in name.split("/"))
                else:
                    var = ds[name]
                    if var.ndim != len(indices) + 2:
                        return None
                    axes = []
                    for dim, size in zip(var.dimensions[-2:], var.shape[-2:]):
                        # Regular grids have already passed uniform-spacing validation.
                        first, last = (float(ds[dim][0]), float(ds[dim][-1])) if dim in ds.variables else (0, size - 1)
                        axes.append((first, last, size))
            self.axes, self.key, self.tile = axes, key, None

        if _is_track_spec(spec):
            lon, lat, values = self.axes
            dx, dy = tolerance
            if not lon.size or dx <= 0 or dy <= 0:
                return None
            offset = (lon - x + 180) % 360 - 180
            distance = (offset / dx) ** 2 + ((lat - y) / dy) ** 2
            distance[~np.isfinite(distance) | ~np.isfinite(values)] = np.inf
            idx = distance.argmin()
            return float(values[idx]) if distance[idx] <= 1 else None

        (south, north, rows), (west, east, cols) = self.axes
        if geographic:
            x += 360 * round(((west + east) / 2 - x) / 360)
        if south == north or west == east:
            return None
        i = (x - west) * (cols - 1) / (east - west)
        j = (y - south) * (rows - 1) / (north - south)
        if not (-0.5 <= i <= cols - 0.5 and -0.5 <= j <= rows - 0.5):
            return None
        col, row = min(cols - 1, round(i)), min(rows - 1, round(j))
        left, top = col // 256 * 256, row // 256 * 256
        if self.tile is None or self.tile[:2] != (left, top):
            with NETCDF_LOCK, netCDF4.Dataset(path) as ds:
                block = ds[name][indices + (slice(top, top + 256), slice(left, left + 256))]
                self.tile = (left, top, np.ma.asarray(block, dtype=float).filled(np.nan))
        value = self.tile[2][row - top, col - left]
        return float(value) if np.isfinite(value) else None
