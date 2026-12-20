import json
import os
import socket
import stat
import subprocess
import sys
import time

import numpy as np

from graticule.backend.nc_reader import NetCDFMetadataReader, format_cdl
from graticule.cli import parse_targets, write_gui_handoff
from graticule.web.server import pick_available_port


def test_parse_targets_local_ssh_and_url(tmp_path):
    nc_file = tmp_path / "sample.nc"
    nc_file.write_bytes(b"")
    subdir = tmp_path / "sub"
    subdir.mkdir()

    # Empty defaults to cwd
    empty = parse_targets([])
    assert empty.kind == "local"
    assert empty.root_dir == os.path.abspath(os.getcwd())

    # Local file & directory
    local_file = parse_targets([str(nc_file)])
    assert local_file.kind == "local"
    assert local_file.root_dir == str(tmp_path)
    assert local_file.initial_files == [str(nc_file)]

    local_dir = parse_targets([str(subdir)])
    assert local_dir.kind == "local"
    assert local_dir.root_dir == str(subdir)
    assert local_dir.initial_files == []

    # SSH forms: `ssh host:/path`, shorthand `host:/path`, `ssh://host/path`, and file target
    s1 = parse_targets(["ssh", "user@cluster:/data/models"])
    assert s1.kind == "ssh" and s1.ssh_host == "user@cluster" and s1.remote_path == "/data/models"
    assert s1.initial_files == []

    s2 = parse_targets(["cluster:~/data/grid.nc"])
    assert s2.kind == "ssh" and s2.ssh_host == "cluster" and s2.remote_path == "~/data"
    assert s2.initial_files == ["~/data/grid.nc"]

    s3 = parse_targets(["ssh://user@cluster/data/models"])
    assert s3.kind == "ssh" and s3.ssh_host == "user@cluster" and s3.remote_path == "/data/models"

    # Existing server URL
    u = parse_targets(["http://127.0.0.1:9123/?token=secret123"])
    assert u.kind == "url"
    assert u.base_url == "http://127.0.0.1:9123"
    assert u.token == "secret123"
    assert u.web_url == "http://127.0.0.1:9123/?token=secret123"


def test_pick_available_port_falls_back_when_busy():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as blocker:
        blocker.bind(("127.0.0.1", 0))
        blocker.listen(1)
        busy_port = blocker.getsockname()[1]
        assert pick_available_port("127.0.0.1", busy_port) == 0


def test_write_gui_handoff_permissions_and_schema(tmp_path):
    path = write_gui_handoff(
        base_url="http://127.0.0.1:8765",
        token="tok",
        label="cluster:/data",
        root_dir="/data",
        initial_files=["/data/a.nc"],
        is_remote=True,
        ssh_host="cluster",
    )
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
        assert mode == 0o600
        with open(path, encoding="utf-8") as stream:
            payload = json.load(stream)
        assert payload == {
            "base_url": "http://127.0.0.1:8765",
            "token": "tok",
            "label": "cluster:/data",
            "root_dir": "/data",
            "initial_files": ["/data/a.nc"],
            "is_remote": True,
            "ssh_host": "cluster",
        }
    finally:
        if os.path.exists(path):
            os.remove(path)


def test_cli_serve_flag_and_alias(tmp_path):
    for cmd_args in (
        ["--serve", "--host", "127.0.0.1", "--port", "0", "--root", str(tmp_path), "--idle-timeout", "0.6", "--json-startup"],
        ["serve", "--host", "127.0.0.1", "--port", "0", "--root", str(tmp_path), "--idle-timeout", "0.6", "--json-startup"],
    ):
        proc = subprocess.Popen(
            [sys.executable, "-B", "-m", "graticule", *cmd_args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            line = proc.stdout.readline().strip()
            assert line.startswith("GRATICULE_READY "), f"{cmd_args}: {line!r} err={proc.stderr.read()}"
            ready = json.loads(line[len("GRATICULE_READY "):])
            assert ready["port"] > 0 and ready["token"]
            t0 = time.monotonic()
            proc.wait(timeout=5)
            assert proc.returncode == 0
            assert (time.monotonic() - t0) < 5.0
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=3)


def test_format_cdl_in_nc_reader(tmp_path):
    import netCDF4

    nc_path = tmp_path / "flags.nc"
    lon = np.linspace(-180.0, 180.0, 13)
    lat = np.linspace(-90.0, 90.0, 7)
    flags = np.array([0, 10, 40], dtype=np.int16)
    data = np.tile(flags, (7, 5))[:, :13]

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
