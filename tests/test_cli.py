from pathlib import Path
import subprocess
import sys

import numpy as np
import pytest

from graticule.cli import (
    build_parser,
    format_cdl,
    parse_range_string,
    parse_region_string,
    parse_slice_string,
    preprocess_args,
)
from graticule.backend.nc_reader import NetCDFMetadataReader


def test_negative_ranges_and_module_args_are_accepted():
    args = build_parser().parse_args(
        preprocess_args(["a.nc", "-T", "-50/50", "-R", "-180/180/-80/80", "--extra-args", "-BWSen -t20", "-Z"])
    )
    assert args.range == "-50/50" and args.extra_args == "-BWSen -t20"
    assert args.continuous is True


@pytest.mark.parametrize(
    "fn,value",
    [
        (parse_region_string, "1/0/0/1"),
        (parse_range_string, "1/1"),
        (parse_range_string, "nan/3"),
        (parse_slice_string, "time"),
        (parse_slice_string, "time=1,time=2"),
    ],
)
def test_invalid_inputs(fn, value):
    with pytest.raises(ValueError):
        fn(value)


def test_cli_batch_and_script_execute(engine, grids, tmp_path):
    output = tmp_path / "batch"
    cmd = [sys.executable, "-B", "-m", "graticule.cli", *[str(g) for g in grids], "-o", str(output), "--no-coast", "--dpi", "72"]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    assert res.returncode == 0, res.stderr
    assert len(list(output.glob("*.png"))) == 2
    path = tmp_path / "plot.sh"
    res = subprocess.run(
        [sys.executable, "-B", "-m", "graticule.cli", str(grids[0]), "-s", "-o", str(path), "--no-coast"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert res.returncode == 0, res.stderr
    assert "begin" in path.read_text() and ".sh " not in path.read_text()
    res = subprocess.run(
        [sys.executable, "-B", "-m", "graticule.cli", str(grids[1]), "-o", str(tmp_path / "bad.png"), "--slice", "time=99"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert res.returncode == 1 and "Traceback" not in res.stderr and "outside" in res.stderr


def test_cli_cdl_categorical_and_serve_help(engine, tmp_path):
    import netCDF4

    nc_path = tmp_path / "flags.nc"
    lon = np.linspace(-180.0, 180.0, 37)
    lat = np.linspace(-90.0, 90.0, 19)
    flags = np.array([0, 10, 40], dtype=np.int16)
    data = np.tile(flags, (19, 13))[:, :37]

    with netCDF4.Dataset(nc_path, "w", format="NETCDF4") as ds:
        ds.title = "Flag Sample"
        ds.createDimension("lon", lon.size)
        ds.createDimension("lat", lat.size)
        vx = ds.createVariable("lon", "f8", ("lon",))
        vx[:] = lon
        vx.units = "degrees_east"
        vy = ds.createVariable("lat", "f8", ("lat",))
        vy[:] = lat
        vy.units = "degrees_north"
        vv = ds.createVariable("tid", "i2", ("lat", "lon"))
        vv[:] = data
        vv.units = "1"
        vv.flag_values = flags
        vv.flag_meanings = "Land Singlebeam Predicted"

    meta = NetCDFMetadataReader.open(str(nc_path))
    cdl = format_cdl(meta)
    assert "netcdf flags {" in cdl
    assert "tid:flag_meanings" in cdl
    assert ':title = "Flag Sample" ;' in cdl

    res_cdl = subprocess.run(
        [sys.executable, "-B", "-m", "graticule.cli", str(nc_path), "--cdl"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert res_cdl.returncode == 0, res_cdl.stderr
    assert "netcdf flags {" in res_cdl.stdout

    out_png = tmp_path / "tid.png"
    res_cat = subprocess.run(
        [
            sys.executable, "-B", "-m", "graticule.cli",
            str(nc_path), "-v", "tid", "--categorical", "--border-mode", "gmt_global",
            "--no-coast", "--dpi", "72", "-o", str(out_png),
        ],
        capture_output=True,
        text=True,
        timeout=45,
    )
    assert res_cat.returncode == 0, res_cat.stderr
    assert out_png.is_file() and out_png.stat().st_size > 1000

    res_serve = subprocess.run(
        [sys.executable, "-B", "-m", "graticule.cli", "serve", "--help"],
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert res_serve.returncode == 0
    assert "--root" in res_serve.stdout and "--port" in res_serve.stdout
