import base64
import json
import threading
import urllib.error
import urllib.request

from graticule.web.server import GraticuleWebServer


def _req(url, method="GET", data=None, headers=None):
    raw = json.dumps(data).encode("utf-8") if data is not None else None
    hdrs = dict(headers or {})
    if raw is not None:
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=raw, method=method, headers=hdrs)
    return urllib.request.urlopen(req, timeout=30)


def test_web_server_auth_paths_render_and_export(engine, grids, tmp_path):
    global_nc, regional_nc = grids
    server = GraticuleWebServer(
        host="127.0.0.1",
        port=0,
        root_dir=str(tmp_path),
        initial_files=[str(regional_nc)],
    )
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.port}"
    tok_hdr = {"X-Graticule-Token": server.token}
    try:
        # Unauthenticated API must be rejected
        try:
            _req(f"{base}/api/bootstrap")
            raise AssertionError("Expected 401")
        except urllib.error.HTTPError as exc:
            assert exc.code == 401

        # Authenticated bootstrap + file list
        boot = json.loads(_req(f"{base}/api/bootstrap", headers=tok_hdr).read().decode("utf-8"))
        assert boot["ok"] is True
        assert boot["result"]["gmt_version"]
        assert str(regional_nc.resolve()) in boot["result"]["initial_files"]

        # Path traversal outside root_dir must be denied
        try:
            _req(f"{base}/api/open_dataset", method="POST", data={"path": "/etc/passwd"}, headers=tok_hdr)
            raise AssertionError("Expected 403")
        except urllib.error.HTTPError as exc:
            assert exc.code == 403

        files = json.loads(_req(f"{base}/api/files", headers=tok_hdr).read().decode("utf-8"))
        assert files["ok"] is True
        assert any(e["name"] == "regional.nc" for e in files["result"]["entries"])

        ds = json.loads(
            _req(f"{base}/api/open_dataset", method="POST", data={"path": str(global_nc)}, headers=tok_hdr).read().decode("utf-8")
        )
        assert ds["ok"] is True
        assert f"netcdf {global_nc.stem} {{" in ds["result"]["cdl"]

        cfg = {
            "grid_spec": "",
            "source_path": str(global_nc),
            "variable_name": "field",
            "region": [0.0, 360.0, -90.0, 90.0],
            "projection": "W180/16c",
            "projection_mode": "manual",
            "cpt": "turbo",
            "show_coast": False,
            "dpi": 72,
            "preview": True,
        }
        rendered = json.loads(
            _req(f"{base}/api/render", method="POST", data={"config": cfg, "include_hover": True}, headers=tok_hdr).read().decode("utf-8")
        )
        assert rendered["ok"] is True, rendered.get("error")
        res = rendered["result"]
        assert res["hover_grid_size"] == 65
        assert len(base64.b64decode(res["hover_b64"])) == 65 * 65 * 2 * 4

        # Inline preview & download header
        prev_resp = _req(f"{base}{res['image_url']}", headers=tok_hdr)
        png_bytes = prev_resp.read()
        assert png_bytes[:8] == b"\x89PNG\r\n\x1a\n"

        dl_resp = _req(f"{base}{res['download_url']}", headers=tok_hdr)
        assert "attachment;" in dl_resp.headers.get("Content-Disposition", "")
        assert dl_resp.read() == png_bytes

        # Script generation
        script_res = json.loads(
            _req(f"{base}/api/generate_script", method="POST", data={"config": res["resolved_config"]}, headers=tok_hdr).read().decode("utf-8")
        )
        assert script_res["ok"] is True and "gmt begin" in script_res["result"]["script"]

        # Publication export
        exp_resp = _req(
            f"{base}/api/export",
            method="POST",
            data={"config": res["resolved_config"], "format": "png", "filename": "field.png"},
            headers=tok_hdr,
        )
        assert exp_resp.headers.get("Content-Type") == "image/png"
        assert "attachment;" in exp_resp.headers.get("Content-Disposition", "")
        assert exp_resp.read()[:8] == b"\x89PNG\r\n\x1a\n"

        # Static assets served without external dependencies
        assert b"/api/render" in _req(f"{base}/static/app.js").read()
        assert b".toolbar" in _req(f"{base}/static/styles.css").read()
    finally:
        server.close()
