"""Cartographic projection catalog, recommendations, and selection bounds."""

import math
import re
from typing import Any, Callable, Dict, List, Optional, Tuple

import numpy as np


# (central meridian, width, region, x origin, y origin), in cm.
INTERRUPTED_OCEAN_SECTORS = [
    (60, 9, (20, 110, 0, 90), 0, 9),
    (190, 15, (110, 260, 0, 90), 9, 9),
    (-30, 12, (-100, 20, 0, 90), 24, 9),
    (90, 12, (20, 140, -90, 0), 0, 0),
    (220, 15, (140, 290, -90, 0), 12, 0),
    (-20, 9, (-70, 20, -90, 0), 27, 0),
]

BASELINE_PROJECTIONS = [
    ("Interrupted Mollweide Global Oceans [Recommended Ocean Basin]", "IntMollOcean"),
    ("Equidistant Cylindrical (-JQ16c)", "Q16c"),
    ("Robinson Global (-JR16c)", "R16c"),
    ("Mollweide Equal-Area (-JW16c)", "W16c"),
    ("Hammer Equal-Area (-JH16c)", "H16c"),
    ("Mercator (-JM16c)", "M16c"),
    ("North Polar Stereographic (-JS0/90/15c)", "S0/90/15c"),
    ("South Polar Stereographic (-JS0/-90/15c)", "S0/-90/15c"),
    ("Cartesian Linear (-JX16c/8cd)", "X16c/8cd"),
]


def get_recommended_projections(
    region: Optional[Tuple[float, float, float, float]] = None,
    var_name: str = "",
    var_attrs: Optional[Dict[str, Any]] = None,
    is_track: bool = False,
) -> List[Tuple[str, str, str]]:
    """
    Dynamically recommends cartographic projections based on:
    1. Variable domain semantics (marine/oceanic/gravity vs terrestrial/atmospheric)
    2. Bounding box coordinates and geographic extent (global vs regional vs polar)
    3. Aspect ratio and elongation (East-West elongated vs North-South elongated)
    4. True data centroid centering (clon, clat) and tailored standard parallels.

    Returns list of tuples: (display_label, projection_code, category_note)
    """
    var_name_lower = (var_name or "").lower()
    attr_text = ""
    if var_attrs:
        for k in ("standard_name", "long_name", "units", "comment", "description"):
            if k in var_attrs:
                attr_text += " " + str(var_attrs[k]).lower()
    full_meta_text = f"{var_name_lower} {attr_text}"

    ocean_keywords = (
        "txx", "tyy", "tzz", "txy", "txz", "tyz", "ssh", "sst", "sla", "adt",
        "bathymetry", "bathy", "ocean", "sea", "salinity", "geoid", "gravity",
        "anom", "dov", "current", "uo", "vo", "wave", "swh", "tide",
    )
    words = set(re.findall(r"[a-z0-9]+", full_meta_text))
    is_ocean = any(k in words for k in ocean_keywords)

    if not region:
        if is_ocean:
            return [
                ("Interrupted Mollweide Global Oceans [Recommended Ocean Basins]", "IntMollOcean", "Ocean"),
                ("Mollweide Equal-Area (-JW0/16c) [Recommended Marine Equal-Area]", "W0/16c", "Global"),
                ("Robinson Global (-JR0/16c) [Recommended Atlas Compromise]", "R0/16c", "Global"),
                ("Hammer Equal-Area (-JH0/16c) [Global Equal-Area]", "H0/16c", "Global"),
                ("Equidistant Cylindrical (-JQ16c) [Plate Carree Standard]", "Q16c", "Global"),
                ("Eckert IV Equal-Area (-JKf0/16c) [Pseudocylindrical]", "Kf0/16c", "Global"),
                ("Orthographic 3D Globe (-JG0/15/16c) [Globe Perspective]", "G0/15/16c", "Global"),
                ("Mercator (-JM16c) [Conformal Navigation]", "M16c", "Global"),
                ("Cartesian Linear (-JX16c/8cd) [Data Space]", "X16c/8cd", "Linear"),
            ]
        return [
            ("Robinson Global (-JR0/16c) [Recommended World Atlas]", "R0/16c", "Global"),
            ("Eckert IV Equal-Area (-JKf0/16c) [Recommended Thematic Equal-Area]", "Kf0/16c", "Global"),
            ("Equidistant Cylindrical (-JQ16c) [Standard Plate Carree]", "Q16c", "Global"),
            ("Mollweide Equal-Area (-JW0/16c) [Thematic Equal-Area]", "W0/16c", "Global"),
            ("Hammer Equal-Area (-JH0/16c) [Global Equal-Area]", "H0/16c", "Global"),
            ("Orthographic 3D Globe (-JG0/20/16c) [Globe Perspective]", "G0/20/16c", "Global"),
            ("Interrupted Mollweide Global Oceans [Ocean Basins]", "IntMollOcean", "Ocean"),
            ("Mercator (-JM16c) [Conformal Navigation]", "M16c", "Global"),
            ("Cartesian Linear (-JX16c/8cd) [Data Space]", "X16c/8cd", "Linear"),
        ]

    w, e, s, n = region
    dlon = abs(e - w)
    s_deg = min(s, n)
    n_deg = max(s, n)
    dlat = max(0.001, n_deg - s_deg)
    clon = (w + e) / 2.0
    clat = (s_deg + n_deg) / 2.0

    p1 = max(-80.0, min(80.0, clat - dlat * 0.25))
    p2 = max(-80.0, min(80.0, clat + dlat * 0.25))
    if abs(p1 - p2) < 0.5:
        p1 = max(-80.0, clat - 1.0)
        p2 = min(80.0, clat + 1.0)

    clat_rad = math.radians(min(89.0, max(-89.0, clat)))
    effective_dlon = dlon * math.cos(clat_rad)
    aspect_ratio = effective_dlon / dlat if dlat > 0 else 1.0

    if s_deg >= 50.0 or (n_deg >= 70.0 and clat >= 60.0):
        return [
            ("North Polar Stereographic (-JS0/90/15c) [Recommended Arctic Conformal]", "S0/90/15c", "Polar"),
            ("Lambert Azimuthal Polar (-JA0/90/15c) [Recommended Arctic Equal-Area]", "A0/90/15c", "Polar"),
            ("Orthographic Arctic Globe (-JG0/90/15c) [Arctic 3D Perspective]", "G0/90/15c", "Polar"),
            (f"Lambert Conformal Conic (-JL{clon:.1f}/75/{p1:.1f}/{p2:.1f}/15c) [High-Lat Conic]", f"L{clon:.1f}/75/{p1:.1f}/{p2:.1f}/15c", "Conic"),
            ("Gnomonic Polar (-JF0/90/15c) [Great Circle Navigation]", "F0/90/15c", "Polar"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
            ("Cartesian Linear (-JX16c/10c) [Data Space]", "X16c/10c", "Linear"),
        ]

    if n_deg <= -50.0 or (s_deg <= -70.0 and clat <= -60.0):
        return [
            ("South Polar Stereographic (-JS0/-90/15c) [Recommended Antarctic Conformal]", "S0/-90/15c", "Polar"),
            ("Lambert Azimuthal Polar (-JA0/-90/15c) [Recommended Antarctic Equal-Area]", "A0/-90/15c", "Polar"),
            ("Orthographic Antarctic Globe (-JG0/-90/15c) [Antarctic 3D Perspective]", "G0/-90/15c", "Polar"),
            (f"Lambert Conformal Conic (-JL{clon:.1f}/-75/{p1:.1f}/{p2:.1f}/15c) [High-Lat Conic]", f"L{clon:.1f}/-75/{p1:.1f}/{p2:.1f}/15c", "Conic"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
            ("Cartesian Linear (-JX16c/10c) [Data Space]", "X16c/10c", "Linear"),
        ]

    if dlon >= 260.0 and dlat >= 100.0:
        if is_ocean:
            return [
                *([("Interrupted Mollweide Global Oceans [Recommended Ocean Basins]", "IntMollOcean", "Ocean")] if dlon >= 359 and s <= -89 and n >= 89 else []),
                (f"Mollweide Equal-Area (-JW{clon:.0f}/16c) [Recommended Marine Equal-Area]", f"W{clon:.0f}/16c", "Global"),
                (f"Robinson Global (-JR{clon:.0f}/16c) [Recommended Atlas Compromise]", f"R{clon:.0f}/16c", "Global"),
                (f"Hammer Equal-Area (-JH{clon:.0f}/16c) [Global Equal-Area]", f"H{clon:.0f}/16c", "Global"),
                ("Equidistant Cylindrical (-JQ16c) [Plate Carree Standard]", "Q16c", "Global"),
                (f"Eckert IV Equal-Area (-JKf{clon:.0f}/16c) [Pseudocylindrical]", f"Kf{clon:.0f}/16c", "Global"),
                (f"Orthographic 3D Globe (-JG{clon:.0f}/15/16c) [Globe Perspective]", f"G{clon:.0f}/15/16c", "Global"),
                ("Mercator (-JM16c) [Conformal Navigation]", "M16c", "Global"),
                ("Cartesian Linear (-JX16c/8cd) [Data Space]", "X16c/8cd", "Linear"),
            ]
        return [
            (f"Robinson Global (-JR{clon:.0f}/16c) [Recommended World Atlas]", f"R{clon:.0f}/16c", "Global"),
            (f"Eckert IV Equal-Area (-JKf{clon:.0f}/16c) [Recommended Equal-Area]", f"Kf{clon:.0f}/16c", "Global"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree Standard]", "Q16c", "Global"),
            (f"Mollweide Equal-Area (-JW{clon:.0f}/16c) [Equal-Area Elliptic]", f"W{clon:.0f}/16c", "Global"),
            (f"Hammer Equal-Area (-JH{clon:.0f}/16c) [Global Equal-Area]", f"H{clon:.0f}/16c", "Global"),
            (f"Orthographic 3D Globe (-JG{clon:.0f}/20/16c) [Globe Perspective]", f"G{clon:.0f}/20/16c", "Global"),
            ("Interrupted Mollweide Global Oceans [Ocean Basins]", "IntMollOcean", "Ocean"),
            ("Mercator (-JM16c) [Conformal Navigation]", "M16c", "Global"),
            ("Cartesian Linear (-JX16c/8cd) [Data Space]", "X16c/8cd", "Linear"),
        ]

    if is_track and dlat > 100:
        return [
            ("Equidistant Cylindrical [Along-track]", f"Q{clon:.2f}/16c", "Cylindrical"),
            (f"Robinson (-JR{clon:.2f}/16c)", f"R{clon:.2f}/16c", "Global"),
            (f"Mollweide (-JW{clon:.2f}/16c)", f"W{clon:.2f}/16c", "Global"),
        ]

    if abs(p1 + p2) < 0.5:
        return [
            ("Equidistant Cylindrical [Equatorial]", f"Q{clon:.2f}/16c", "Cylindrical"),
            ("Mercator [Conformal]", "M16c", "Cylindrical"),
            ("Cartesian Linear", "X16c/10c", "Linear"),
        ]

    if abs(clat) >= 42.0:
        pole_str = "90" if clat > 0 else "-90"
        return [
            (f"Lambert Conformal Conic (-JL{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c) [Recommended High-Lat Conformal]", f"L{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c", "Conic"),
            (f"Albers Equal-Area Conic (-JB{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c) [High-Lat Equal-Area]", f"B{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c", "Conic"),
            (f"Lambert Azimuthal Equal-Area (-JA{clon:.2f}/{clat:.2f}/16c) [Regional Azimuthal]", f"A{clon:.2f}/{clat:.2f}/16c", "Azimuthal"),
            (f"Polar Stereographic (-JS{clon:.2f}/{pole_str}/16c)", f"S{clon:.2f}/{pole_str}/16c", "Polar"),
            ("Mercator (-JM16c) [Regional Conformal]", "M16c", "Cylindrical"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
            ("Cartesian Linear (-JX16c/10c) [Data Space]", "X16c/10c", "Linear"),
        ]

    if aspect_ratio >= 1.4:
        return [
            (f"Lambert Conformal Conic (-JL{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c) [Recommended E-W Conformal]", f"L{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c", "Conic"),
            (f"Albers Equal-Area Conic (-JB{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c) [Recommended E-W Equal-Area]", f"B{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c", "Conic"),
            ("Mercator (-JM16c) [Regional Conformal]", "M16c", "Cylindrical"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
            ("Cartesian Linear (-JX16c/10c) [Data Space]", "X16c/10c", "Linear"),
        ]

    if aspect_ratio <= 0.75:
        return [
            (f"Transverse Mercator (-JT{clon:.2f}/16c) [Recommended N-S Conformal]", f"T{clon:.2f}/16c", "Cylindrical"),
            (f"Cassini Cylindrical (-JC{clon:.2f}/{clat:.2f}/16c) [N-S Transverse Cylindrical]", f"C{clon:.2f}/{clat:.2f}/16c", "Cylindrical"),
            ("Mercator (-JM16c) [Regional Conformal]", "M16c", "Cylindrical"),
            ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
            ("Cartesian Linear (-JX16c/12c) [Data Space]", "X16c/12c", "Linear"),
        ]

    return [
        ("Mercator (-JM16c) [Recommended Regional Conformal]", "M16c", "Cylindrical"),
        (f"Lambert Azimuthal Equal-Area (-JA{clon:.2f}/{clat:.2f}/16c) [Recommended Regional Equal-Area]", f"A{clon:.2f}/{clat:.2f}/16c", "Azimuthal"),
        (f"Orthographic Perspective (-JG{clon:.2f}/{clat:.2f}/16c) [Centered Perspective]", f"G{clon:.2f}/{clat:.2f}/16c", "Azimuthal"),
        (f"Lambert Conformal Conic (-JL{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c) [Conic Conformal]", f"L{clon:.2f}/{clat:.2f}/{p1:.2f}/{p2:.2f}/16c", "Conic"),
        ("Equidistant Cylindrical (-JQ16c) [Plate Carree]", "Q16c", "Cylindrical"),
        ("Cartesian Linear (-JX16c/10c) [Data Space]", "X16c/10c", "Linear"),
    ]


def clean_float(value: float, span: float = 0.0) -> float:
    """Trim floating-point binary noise (e.g. 9.999999999999998 -> 10.0) without losing precision."""
    if not math.isfinite(value):
        return value
    abs_span = abs(span)
    if abs(value) < max(1e-12, abs_span * 1e-9):
        return 0.0
    tol = min(1e-4, max(1e-9, abs_span * 2e-7)) if abs_span > 0 else 1e-9
    for decimals in range(7):
        cand = round(value, decimals)
        if abs(value - cand) <= tol:
            return 0.0 if cand == 0 else float(cand)
    cand = round(value, 10)
    return 0.0 if cand == 0 else float(cand)


def clean_extent_region(
    region: Tuple[float, float, float, float],
    *,
    is_geographic: bool = True,
    dx: float = 0.0,
    dy: float = 0.0,
) -> Tuple[float, float, float, float]:
    """Losslessly clean natural dataset extents and snap pixel-registered global grids to standard bounds."""
    w, e, s, n = (float(region[0]), float(region[1]), float(region[2]), float(region[3]))
    span_x = abs(e - w)
    span_y = abs(n - s)
    w = clean_float(w, span_x)
    e = clean_float(e, span_x)
    s = clean_float(s, span_y)
    n = clean_float(n, span_y)
    if is_geographic:
        snap_x = min(2.0, max(0.6 * abs(dx), 1e-5))
        snap_y = min(2.0, max(0.6 * abs(dy), 1e-5))
        if abs(w - (-180.0)) <= snap_x and abs(e - 180.0) <= snap_x:
            w, e = -180.0, 180.0
        elif abs(w - 0.0) <= snap_x and abs(e - 360.0) <= snap_x:
            w, e = 0.0, 360.0
        if abs(s - (-90.0)) <= snap_y:
            s = -90.0
        if abs(n - 90.0) <= snap_y:
            n = 90.0
    return (w, e, s, n)


def _nice_step(span: float, is_geographic: bool) -> float:
    if not math.isfinite(span) or span <= 0:
        return 1.0
    if is_geographic:
        if span >= 40.0:
            return 1.0
        if span >= 10.0:
            return 0.5
        if span >= 2.0:
            return 0.1
        if span >= 0.2:
            return 0.01
    target = span / 25.0
    exp = math.floor(math.log10(target))
    base = 10.0 ** exp
    for mult in (1.0, 2.0, 5.0, 10.0):
        step = mult * base
        if step >= target:
            return step
    return 10.0 * base


def snap_selection_region(
    region: Tuple[float, float, float, float],
    *,
    is_geographic: bool = True,
    exact: bool = False,
) -> Tuple[float, float, float, float]:
    """Snap a box-selected region outward to readable bounds unless exact=True."""
    w, e, s, n = (float(region[0]), float(region[1]), float(region[2]), float(region[3]))
    span_x = abs(e - w)
    span_y = abs(n - s)
    cleaned = (
        clean_float(w, span_x),
        clean_float(e, span_x),
        clean_float(s, span_y),
        clean_float(n, span_y),
    )
    if exact:
        return cleaned

    step_x = _nice_step(span_x, is_geographic)
    step_y = _nice_step(span_y, is_geographic)

    def _snap_out(lo: float, hi: float, step: float) -> Tuple[float, float]:
        eps = step * 1e-9
        lo_s = math.floor((lo + eps) / step) * step
        hi_s = math.ceil((hi - eps) / step) * step
        dec = max(0, -math.floor(math.log10(step)) + 1)
        span = hi - lo
        return (
            clean_float(round(lo_s, dec), span),
            clean_float(round(hi_s, dec), span),
        )

    w_out, e_out = _snap_out(w, e, step_x)
    s_out, n_out = _snap_out(s, n, step_y)
    if is_geographic:
        s_out = max(-90.0, s_out)
        n_out = min(90.0, n_out)
        if span_x <= 360.0 and (e_out - w_out) > 360.0:
            if w < 0 and e <= 180.5:
                w_out, e_out = -180.0, 180.0
            elif w >= -0.5 and e <= 360.5:
                w_out, e_out = 0.0, 360.0
            else:
                e_out = clean_float(w_out + 360.0, 360.0)
    if e_out <= w_out or n_out <= s_out:
        return cleaned
    return (w_out, e_out, s_out, n_out)


def compute_selection_region(
    inverse_project_points: Callable[..., np.ndarray],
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
    """Sample the selected normalized area, including interior, so curved edges and poles count."""
    if not region or u1 <= u0 or v1 <= v0:
        return None
    u, v = np.meshgrid(np.linspace(u0, u1, 33), np.linspace(v0, v1, 33))
    points = np.column_stack((u.ravel(), v.ravel()))
    if u0 <= 0.5 <= u1 and v0 <= 0.5 <= v1:
        points = np.vstack((points, [0.5, 0.5]))
    coords = inverse_project_points(points, region, projection, dims_cm, gmt_conf)
    coords = coords[np.isfinite(coords).all(axis=1)]
    if len(coords) < 2:
        return None
    lo, hi = coords.min(axis=0), coords.max(axis=0)
    w, e, s, n = region
    is_geo = not projection.startswith(("X", "x"))
    if is_geo:
        if hi[1] > 89.999 or lo[1] < -89.999:
            lo[0], hi[0] = w, e
        elif hi[0] - lo[0] > 180:
            # Smallest circular longitude interval preserves dateline crossings.
            values = np.sort(coords[:, 0] % 360)
            gaps = np.diff(np.r_[values, values[0] + 360])
            gap = int(np.argmax(gaps))
            if gaps[gap] > 180:
                lo[0] = values[(gap + 1) % len(values)]
                hi[0] = values[gap]
                if hi[0] < lo[0]:
                    hi[0] += 360
                shift = 360 * round(((w + e) / 2 - (lo[0] + hi[0]) / 2) / 360)
                lo[0] += shift
                hi[0] += shift
    if hi[0] - lo[0] < 1e-8 or hi[1] - lo[1] < 1e-8:
        return None
    return snap_selection_region(
        (float(lo[0]), float(hi[0]), float(lo[1]), float(hi[1])),
        is_geographic=is_geo,
        exact=exact,
    )
