"""Along-track NetCDF metadata, GMT rendering and script export."""
from dataclasses import replace
import os
from pathlib import Path
import subprocess

import numpy as np
import pytest
import xarray as xr

from graticule.backend.gmt_engine import PlotConfig
from graticule.backend.nc_reader import NetCDFMetadataReader as Reader


@pytest.fixture
def track(tmp_path):
    path = tmp_path / "packed track.nc"
    ds = xr.Dataset({
        "lon": ("time", [358., 359., 0., 1., 2.], {"units": "degrees_east"}),
        "lat": ("time", [5., 4., 3., 2., 1.], {"units": "degrees_north"}),
        "value": ("time", [1., 1.5, np.nan, 4., 6.]),
        "empty": ("time", np.full(5, np.nan)),
        "other": ("station", [1., 2., 3., 4., 5.]),
    })
    ds.to_netcdf(path, encoding={
        "value": {"dtype": "int16", "scale_factor": 0.01, "add_offset": 1., "_FillValue": 32767},
        "lon": {"dtype": "int32", "scale_factor": 1e-6, "_FillValue": 2147483647},
    })
    return Reader.open(str(path))


def test_track_metadata_and_slices(track):
    var = track.variables["value"]
    assert var.is_track and var.is_plottable and not var.is_2d_plotable
    assert (var.x_dim, var.y_dim, var.slice_dims) == ("lon", "lat", [])
    assert -3 < var.x_range[0] < -2 and 2 < var.x_range[1] < 3
    for name in ("lon", "lat", "other"):
        assert not track.variables[name].is_plottable
    with pytest.raises(ValueError, match="slice"):
        Reader.build_gmt_grid_spec(track.file_path, var, {"time": 0})


def test_track_aux_coordinates_and_antimeridian(tmp_path):
    path = tmp_path / "aux.nc"
    xr.Dataset({"z": ("obs", [1., 2., 3.])}, coords={
        "east": ("obs", [179., np.nan, -179.], {"standard_name": "longitude"}),
        "north": ("obs", [5., 80., 5.], {"standard_name": "latitude"}),
    }).to_netcdf(path)
    var = Reader.open(str(path)).variables["z"]
    assert var.is_track and (var.x_dim, var.y_dim) == ("east", "north")
    assert 178 < var.x_range[0] < 179 and 181 < var.x_range[1] < 182
    assert 4 < var.y_range[0] < 5 < var.y_range[1] < 6


def test_track_range_and_missing_values(engine, track):
    spec = Reader.build_gmt_grid_spec(track.file_path, track.variables["value"], {})
    assert spec.endswith("?lon/lat/value")
    info = engine.get_masked_grid_info(spec, (-1.5, 1.5, 0, 6), "none")
    assert (info["z_min"], info["z_max"]) == pytest.approx((1.5, 4.))
    for name, region in [("empty", None), ("value", (10, 20, 0, 6))]:
        source = Reader.build_gmt_grid_spec(track.file_path, track.variables[name], {})
        with pytest.raises(ValueError, match="No valid track"):
            engine.get_masked_grid_info(source, region, "none")


def test_track_haxby_preview_export_and_script(engine, track, tmp_path):
    assert "haxby" in engine.CPT_OPTIONS
    spec = Reader.build_gmt_grid_spec(track.file_path, track.variables["value"], {})
    cfg = PlotConfig(spec, preview=True, cpt="haxby", dpi=72, show_coast=False)
    preview = tmp_path / "preview.png"
    resolved = engine.render(cfg, str(preview))
    assert preview.stat().st_size > 100 and resolved.cpt_range == pytest.approx((1., 6.))
    export = tmp_path / "track.ps"
    engine.render(replace(cfg, preview=False), str(export))
    assert sum(line.endswith(b" Sc") for line in export.read_bytes().splitlines()) == 4
    output = tmp_path / "track.png"
    script = engine.generate_script(cfg, str(output))
    assert "gmt plot " in script and "grdimage" not in script
    parsed = engine.parse_script_to_config(script, cfg)
    assert parsed.cpt == "haxby" and parsed.extra_args == parsed.makecpt_args == ""
    env = dict(os.environ, PATH=str(Path(engine.gmt_bin).parent) + os.pathsep + os.environ["PATH"])
    subprocess.run(["bash", "-c", script], cwd=tmp_path, env=env, check=True, timeout=60)
    assert output.stat().st_size > 100


def test_hover_track_finds_only_nearby_valid_observations(track):
    from graticule.backend.sampling import ValueSampler
    sampler = ValueSampler()
    spec = Reader.build_gmt_grid_spec(track.file_path, track.variables["value"], {})
    assert sampler.sample(spec, -1, 4, True, (.1, .1)) == 1.5
    assert sampler.sample(spec, 0, 3, True, (.1, .1)) is None
    assert sampler.sample(spec, 120, 3, True, (.1, .1)) is None


def test_hover_grid_reads_selected_slice_and_bounded_tile(grids, tmp_path):
    from graticule.backend.sampling import ValueSampler
    sampler = ValueSampler()
    assert sampler.sample(str(grids[1]) + "?temp[1,2]", 100, 20, True, ()) == 585
    assert sampler.sample(str(grids[1]) + "?temp[0,0]", 100, 20, True, ()) == 0
    path = tmp_path / "tile.nc"
    values = np.arange(400 * 360, dtype=float).reshape(400, 360)
    values[0, 0] = np.nan
    xr.Dataset({"z": (("lat", "lon"), values)},
               coords={"lat": np.linspace(80, -80, 400), "lon": np.arange(360)}).to_netcdf(path)
    spec = str(path) + "?z"
    assert sampler.sample(spec, 0, 80, True, ()) is None
    assert sampler.tile[2].shape == (256, 256)
    assert sampler.sample(spec, -1, -80, True, ()) == values[-1, -1]
    assert sampler.sample(spec, 10, 90, True, ()) is None


def test_grouped_tracks_keep_local_axes_and_names(engine, tmp_path):
    from graticule.backend.sampling import ValueSampler

    path = tmp_path / "grouped passes.nc"
    xr.Dataset({"height": ("time", [99.])}).to_netcdf(path)
    for group, value in [("a", 2.), ("a/b", 12.)]:
        xr.Dataset({
            "height": ("time", [value, np.nan, value + 2]),
            "other": ("time_secondary", [5., 6.]),
        }, coords={
            "lon_primary": ("time", [170., np.nan, 172.], {"units": "degrees_east"}),
            "lat_primary": ("time", [-4., np.nan, -2.], {"units": "degrees_north"}),
            "lon_secondary": ("time_secondary", [10., 12.], {"units": "degrees_east"}),
            "lat_secondary": ("time_secondary", [40., 42.], {"units": "degrees_north"}),
        }).to_netcdf(path, mode="a", group=group, encoding={
            "height": {"dtype": "int16", "scale_factor": 0.01, "_FillValue": 32767}
        })

    meta = Reader.open(str(path))
    assert not meta.variables["height"].is_track
    assert meta.dimensions == {"time": 1, "a/time": 3, "a/time_secondary": 2, "a/b/time": 3, "a/b/time_secondary": 2}
    assert meta.variables["a/b/other"].x_dim == "a/b/lon_secondary"
    assert meta.variables["a/b/other"].y_dim == "a/b/lat_secondary"
    sampler = ValueSampler()
    for group, value in [("a", 2.), ("a/b", 12.)]:
        var = meta.variables[group + "/height"]
        assert var.is_track and var.dimensions == [group + "/time"]
        spec = Reader.build_gmt_grid_spec(str(path), var, {})
        assert spec.endswith(f"?{group}/lon_primary,{group}/lat_primary,{group}/height")
        assert sampler.sample(spec, 170., -4., True, (.1, .1)) == value
        cfg = PlotConfig(spec, show_coast=False, dpi=72)
        output = tmp_path / f"group{value}.png"
        resolved = engine.render(cfg, str(output))
        assert output.stat().st_size > 100
        assert resolved.cpt_range == pytest.approx((value, value + 2))
        script = engine.generate_script(cfg)
        assert spec in script
        assert engine.parse_script_to_config(script, cfg).grid_spec == spec
