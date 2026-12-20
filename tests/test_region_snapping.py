from graticule.backend.gmt_script import region_flag
from graticule.backend.projections import (
    clean_extent_region,
    clean_float,
    snap_selection_region,
)


def test_clean_float_removes_binary_tails():
    assert clean_float(9.999999999999998, 10.0) == 10.0
    assert clean_float(10.0000001, 10.0) == 10.0
    assert clean_float(-0.0, 360.0) == 0.0
    assert clean_float(1e-13, 180.0) == 0.0
    # Meaningful precision must be preserved
    assert clean_float(120.1234, 1.0) == 120.1234


def test_clean_extent_region_snaps_pixel_registered_global_grids():
    # Pixel-registered 15-arcsec global grid (-180..180, -90..90)
    dx = 15.0 / 3600.0
    assert clean_extent_region(
        (-180.0 + dx / 2, 180.0 - dx / 2, -90.0 + dx / 2, 90.0 - dx / 2),
        is_geographic=True,
        dx=dx,
        dy=dx,
    ) == (-180.0, 180.0, -90.0, 90.0)

    # Pixel-registered 0..360 global grid
    assert clean_extent_region(
        (0.0 + dx / 2, 360.0 - dx / 2, -90.0 + dx / 2, 90.0 - dx / 2),
        is_geographic=True,
        dx=dx,
        dy=dx,
    ) == (0.0, 360.0, -90.0, 90.0)

    # Regional grid is cleaned of float noise without snapping to whole degrees
    assert clean_extent_region(
        (0.0, 10.00200000001, 0.0, 10.00129999999),
        is_geographic=True,
        dx=0.001,
        dy=0.001,
    ) == (0.0, 10.002, 0.0, 10.0013)


def test_snap_selection_region_outward_tiers_and_exact():
    # Span >= 40° uses 1° step outward
    assert snap_selection_region((100.37, 152.14, -5.81, 41.05), is_geographic=True) == (100.0, 153.0, -6.0, 42.0)

    # Span 10°..40° uses 0.5° step outward
    assert snap_selection_region((112.37, 134.14, 18.12, 39.71), is_geographic=True) == (112.0, 134.5, 18.0, 40.0)

    # Span 2°..10° uses 0.1° step outward
    assert snap_selection_region((120.23, 126.71, 22.54, 28.02), is_geographic=True) == (120.2, 126.8, 22.5, 28.1)

    # Span 0.2°..2° uses 0.01° step outward
    assert snap_selection_region((121.354, 122.092, 24.111, 24.889), is_geographic=True) == (121.35, 122.1, 24.11, 24.89)

    # Latitude clamped to [-90, 90] and global span stays <= 360
    assert snap_selection_region((-179.8, 179.9, -89.6, 89.7), is_geographic=True) == (-180.0, 180.0, -90.0, 90.0)

    # Exact mode disables snapping while still cleaning binary float tails
    exact = snap_selection_region((112.3847, 134.9182, 17.9999999999, 39.5000000001), is_geographic=True, exact=True)
    assert exact == (112.3847, 134.9182, 18.0, 39.5)

    # Cartesian uses outward 1-2-5 nice steps (span_x=100.4 -> step 5; span_y=51 -> step 5)
    w, e, s, n = snap_selection_region((10.3, 110.7, -5.2, 45.8), is_geographic=False)
    assert w <= 10.3 and e >= 110.7 and s <= -5.2 and n >= 45.8
    assert w == 10.0 and e == 115.0 and s == -10.0 and n == 50.0


def test_region_flag_formats_cleanly():
    assert region_flag((0.0, 9.999999999999998, -90.0, 90.0)) == "-R0/10/-90/90"
    assert region_flag((112.5, 134.5, 18.0, 40.0)) == "-R112.5/134.5/18/40"
