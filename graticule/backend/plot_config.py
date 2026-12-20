"""Plot configuration model, palette catalog, and default style heuristics."""

from dataclasses import dataclass, field
import math
import re
import shlex
from typing import Dict, Optional, Tuple


CPT_OPTIONS = [
    "panoply",     # Classic NASA Panoply rainbow (GMT built-in)
    "turbo",       # Google Turbo smoothed rainbow
    "rainbow",     # Classic GMT rainbow
    "seis",        # Seismic red-white-blue diverging
    "polar",       # Blue-white-red diverging
    "vik",         # Crameri perceptually uniform diverging
    "roma",        # Crameri diverging
    "batlow",      # Crameri modern geoscientific standard
    "viridis",     # Perceptually uniform sequential
    "plasma",      # Warm sequential
    "magma",       # Magma sequential
    "inferno",     # Inferno sequential
    "jet",         # Classic Jet
    "relief",      # Shaded relief topography
    "topo",        # Sandwell/Smith land/sea topography
    "ocean",       # Ocean bathymetry
    "haxby",       # Geophysical rainbow
    "gray",        # Grayscale
    "categorical", # Discrete qualitative palette for flag/class grids
]

# Canonical CSS gradient color stops shared across GUI and Web UI.
PALETTE_STOPS = {
    "panoply": ["rgb(8,36,166)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    "turbo": ["rgb(48,18,59)", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    "rainbow": ["#8e24aa", "#007aff", "#00c8ff", "#28cd41", "#ffd60a", "#ff9500", "#ff3b30"],
    "seis": ["rgb(166,0,33)", "#ff9500", "#ffd60a", "#ffffff", "#00c8ff", "#007aff"],
    "polar": ["rgb(13,64,191)", "#00c8ff", "#ffffff", "#ff9500", "rgb(191,26,26)"],
    "jet": ["rgb(0,0,128)", "#007aff", "#00c8ff", "#ffd60a", "#ff3b30", "rgb(128,0,0)"],
    "vik": ["rgb(0,18,97)", "rgb(69,148,204)", "#ffffff", "rgb(199,89,46)", "rgb(89,0,8)"],
    "roma": ["rgb(125,23,10)", "#ff9500", "rgb(217,235,166)", "#30b0c7", "rgb(20,51,122)"],
    "batlow": ["rgb(3,26,89)", "rgb(28,89,97)", "rgb(125,130,51)", "rgb(230,156,122)", "rgb(252,207,204)"],
    "viridis": ["rgb(69,0,84)", "rgb(48,105,143)", "rgb(54,184,120)", "rgb(252,232,38)"],
    "plasma": ["rgb(13,8,135)", "rgb(125,3,168)", "rgb(204,71,120)", "rgb(247,148,64)", "rgb(240,250,33)"],
    "relief": ["rgb(13,56,140)", "rgb(64,158,217)", "rgb(51,158,77)", "rgb(217,191,115)", "#ffffff"],
    "topo": ["rgb(13,56,140)", "rgb(64,158,217)", "rgb(51,158,77)", "rgb(217,191,115)", "#ffffff"],
    "haxby": ["rgb(10,0,121)", "rgb(0,23,211)", "rgb(22,164,253)", "rgb(103,231,231)", "rgb(189,250,165)", "rgb(250,205,98)", "rgb(242,83,81)", "rgb(246,181,177)", "rgb(255,254,253)"],
    "ocean": ["rgb(5,15,56)", "rgb(10,64,133)", "rgb(33,140,191)", "rgb(148,224,235)"],
    "magma": ["#000000", "rgb(82,18,125)", "rgb(184,54,120)", "rgb(252,138,97)", "rgb(252,252,191)"],
    "inferno": ["#000000", "rgb(87,15,110)", "rgb(186,54,84)", "rgb(250,140,10)", "rgb(252,255,163)"],
    "gray": ["#000000", "#8e8e93", "#ffffff"],
    "categorical": ["rgb(31,120,181)", "rgb(255,128,13)", "rgb(43,161,43)", "rgb(214,38,41)", "rgb(148,102,189)", "rgb(23,191,207)"],
}


def _is_track_spec(spec: str) -> bool:
    return bool(_track_columns(spec))


def _track_columns(spec: str) -> Tuple[str, ...]:
    """Parse GMT XYZ columns without splitting group paths or slice indices."""
    names = spec.partition("?")[2]
    if "[" in names:
        return ()
    parts = names.split("," if "," in names else "/")
    return tuple(parts) if len(parts) == 3 and all(parts) else ()


def parse_gmt_conf(value: str) -> Dict[str, str]:
    """Split on assignment boundaries, preserving commas in font and pen values."""
    result = {}
    for item in re.split(r"[,;\s]+(?=[A-Za-z][A-Za-z0-9_]*\s*=)", value.strip()):
        if not item:
            continue
        if "=" not in item:
            raise ValueError(f"Invalid GMT setting: {item}. Use KEY=value.")
        key, val = item.split("=", 1)
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", key.strip()) or not val.strip():
            raise ValueError(f"Invalid GMT setting: {item}")
        result[key.strip()] = val.strip()
    return result


def default_style_for_variable(var_name: str) -> Tuple[str, bool]:
    """Return default (cpt, symmetric) heuristic for a variable name."""
    name = (var_name or "").rsplit("/", 1)[-1].lower()
    symmetric = any(k in name for k in ("txx", "tyy", "tzz", "txy", "txz", "tyz", "anom", "dov"))
    if symmetric:
        return "polar", True
    if any(k in name for k in ("elev", "dem", "topo", "altitude")):
        return "relief", False
    if any(k in name for k in ("bathymetry", "bathy", "depth")):
        return "ocean", False
    return "turbo", False


@dataclass
class PlotConfig:
    """Configuration for rendering a map/grid or track."""
    grid_spec: str
    region: Optional[Tuple[float, float, float, float]] = None  # (west, east, south, north)
    projection: str = "Q16c"  # Default: Equidistant Cylindrical (Plate Carree)
    cpt: str = "rainbow"      # Default: Classic Rainbow
    cpt_range: Optional[Tuple[float, float]] = None  # (zmin, zmax)
    cpt_reverse: bool = False
    cpt_continuous: bool = True
    mask_mode: str = "none"   # "none", "land", "ocean"
    mask_color: str = "gray90"
    show_coast: bool = True
    show_borders: bool = False
    show_grid: bool = True
    show_colorbar: bool = True
    colorbar_title: str = ""
    dpi: int = 150
    title: str = ""
    extra_args: str = ""      # Extra GMT command-line flags (e.g. -W0.5p,blue -BWSen)
    gmt_conf: str = ""        # Extra gmt.conf key=val settings (e.g. MAP_FRAME_TYPE=plain)

    projection_mode: str = "manual"  # auto recommendations or a fixed manual projection
    is_geographic: bool = True
    source_path: str = ""
    variable_name: str = ""
    variable_description: str = ""
    slice_indices: Dict[str, int] = field(default_factory=dict)
    show_frame: bool = True
    frame_sides: str = "WSen"
    x_interval: float = 0.0  # zero lets GMT choose
    y_interval: float = 0.0
    title_size: float = 14.0
    annotation_size: float = 10.0
    label_size: float = 11.0
    symmetric_cpt: bool = False
    cpt_levels: int = 16
    cpt_categorical: bool = False
    flag_values: Tuple[float, ...] = ()
    flag_meanings: Tuple[str, ...] = ()
    coast_resolution: str = "l"
    coast_pen: str = "0.4p,gray25"
    interpolation: str = "c"
    nan_color: str = "gray90"
    preview: bool = False
    makecpt_args: str = ""
    coast_args: str = ""
    colorbar_args: str = ""
    border_mode: str = "none"   # "none", "cn_l1", "cn_la", "gmt_global", "global_cn_l1", "global_cn_la"
    border_pen: str = "0.5p,gray25"
    cn_border_dir: str = ""

    def __post_init__(self):
        if self.region is not None:
            self.region = tuple(self.region)
        if self.cpt_range is not None:
            self.cpt_range = tuple(self.cpt_range)
        self.flag_values = tuple(float(x) for x in (self.flag_values or ()))
        self.flag_meanings = tuple(str(x) for x in (self.flag_meanings or ()))
        self.slice_indices = dict(self.slice_indices)
        if self.show_borders and self.border_mode == "none":
            self.border_mode = "gmt_global"
        elif self.border_mode in ("gmt_global", "global_cn_l1", "global_cn_la"):
            self.show_borders = True

    def validate(self) -> None:
        if not self.grid_spec:
            raise ValueError("Select a numeric grid or track variable.")
        if self.region:
            w, e, s, n = self.region
            if not all(math.isfinite(v) for v in self.region) or e <= w or n <= s:
                raise ValueError("Region must have finite bounds with west < east and south < north.")
            if not self.projection.startswith(("X", "x")) and (s < -90 or n > 90 or e - w > 360.001):
                raise ValueError("Geographic bounds require latitudes in [-90, 90] and longitude span <= 360.")
            if self.projection.startswith(("M", "m")) and (s <= -90 or n >= 90):
                raise ValueError("Mercator cannot include a pole. Use a polar or global projection, or narrow the latitude range.")
            if self.projection == "IntMollOcean" and (e - w < 359 or s > -89 or n < 89):
                raise ValueError("Interrupted Mollweide Ocean is a global layout. Choose a regional projection for this region.")
        if not self.projection or any(c.isspace() for c in self.projection):
            raise ValueError("Enter one GMT projection code, without spaces (for example M16c).")
        if self.cpt_range and (not all(math.isfinite(v) for v in self.cpt_range) or self.cpt_range[0] >= self.cpt_range[1]):
            raise ValueError("Color range requires finite minimum < maximum.")
        if not 36 <= self.dpi <= 2400 or not 2 <= self.cpt_levels <= 4096:
            raise ValueError("DPI must be 36–2400; color levels must be 2–4096.")
        if any(not math.isfinite(v) or v <= 0 for v in (self.title_size, self.annotation_size, self.label_size)):
            raise ValueError("Font sizes must be positive finite values.")
        if any(not math.isfinite(v) or v < 0 for v in (self.x_interval, self.y_interval)):
            raise ValueError("Tick intervals must be nonnegative finite values.")
        if self.projection_mode not in ("auto", "manual") or self.mask_mode not in ("none", "land", "ocean"):
            raise ValueError("Invalid projection policy or masking mode.")
        if self.border_mode not in ("none", "cn_l1", "cn_la", "gmt_global", "global_cn_l1", "global_cn_la"):
            raise ValueError("Invalid border mode.")
        if self.interpolation not in ("n", "l", "c", "b") or self.coast_resolution not in ("c", "l", "i", "h", "f", "a"):
            raise ValueError("Invalid interpolation or coastline resolution.")
        if not re.fullmatch(r"[WESNwesnlbrtZz0-9]*", self.frame_sides):
            raise ValueError("Frame sides use GMT letters, for example WSen or WESN.")
        parse_gmt_conf(self.gmt_conf)
        for value in (self.extra_args, self.makecpt_args, self.coast_args, self.colorbar_args):
            shlex.split(value)  # report malformed quotes instead of silently ignoring options
        for token in shlex.split(self.extra_args):
            if token.startswith(("-J", "-R", "-X", "-Y", "-p", "-C")):
                raise ValueError("Set projection, region and palette with their dedicated controls. Origin/perspective overrides cannot be used with map selection.")
