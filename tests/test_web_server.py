import base64
import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

from graticule.web.server import GraticuleWebServer, run_serve_cli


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

        # Static assets served without external dependencies & expose full parity hooks
        helpers_js = _req(f"{base}/static/app-helpers.js").read()
        panels_js = _req(f"{base}/static/app-panels.js").read()
        main_js = _req(f"{base}/static/app.js").read()
        combined_js = helpers_js + panels_js + main_js
        assert b"/api/render" in combined_js
        assert b"/api/parse_script" in combined_js
        assert b"/api/run_script" in combined_js
        assert b"/api/install_cn_border" in combined_js
        assert b"/api/shutdown" in combined_js
        assert b"exact" in combined_js
        assert b"whatsNewModal" in combined_js
        assert b".toolbar" in _req(f"{base}/static/styles.css").read()

        # Favicon (HEAD/GET ICO, root apple-touch-icon, PNG 32/64, cache headers, ETag, Last-Modified)
        assert server.url(include_token=False).startswith("http://127.0.0.1:")
        assert server.browser_url(include_token=False).startswith("http://localhost:")
        assert server.browser_url(include_token=True).startswith("http://localhost:")
        assert "token=" in server.browser_url(include_token=True)

        icon_checks = [
            ("/favicon.ico", "image/x-icon", b"\x00\x00\x01\x00"),
            ("/apple-touch-icon.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/apple-touch-icon-precomposed.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/static/favicon-32.png", "image/png", b"\x89PNG\r\n\x1a\n"),
            ("/static/favicon-64.png", "image/png", b"\x89PNG\r\n\x1a\n"),
        ]
        for icon_path, expected_ctype, expected_sig in icon_checks:
            head_resp = _req(f"{base}{icon_path}", method="HEAD")
            assert head_resp.status == 200, icon_path
            assert head_resp.headers.get("Content-Type") == expected_ctype, icon_path
            assert "max-age=" in head_resp.headers.get("Cache-Control", ""), icon_path
            assert "no-store" not in head_resp.headers.get("Cache-Control", ""), icon_path
            assert head_resp.headers.get("ETag"), icon_path
            assert head_resp.headers.get("Last-Modified"), icon_path
            assert head_resp.read() == b"", icon_path

            get_resp = _req(f"{base}{icon_path}")
            assert get_resp.status == 200, icon_path
            assert get_resp.headers.get("Content-Type") == expected_ctype, icon_path
            assert "max-age=" in get_resp.headers.get("Cache-Control", ""), icon_path
            assert get_resp.headers.get("ETag"), icon_path
            assert get_resp.headers.get("Last-Modified"), icon_path
            body = get_resp.read()
            assert body.startswith(expected_sig), icon_path

        login_html = _req(f"{base}/").read().decode("utf-8")
        index_html = _req(f"{base}/", headers=tok_hdr).read().decode("utf-8")
        assert "favicon.svg" not in login_html
        assert "favicon.svg" not in index_html
        assert 'href="/favicon.ico?v=' in login_html
        assert 'href="/favicon.ico?v=' in index_html
        assert 'href="/apple-touch-icon.png?v=' in login_html
        assert 'href="/apple-touch-icon.png?v=' in index_html
        assert "favicon-64.png?v=" in login_html
        assert "favicon-64.png?v=" in index_html

        rel = boot["result"].get("release_notes", {})
        assert rel.get("current", {}).get("version") == boot["result"]["version"]
        highlights = rel.get("current", {}).get("highlights") or []
        assert highlights
        joined_hl = " ".join(highlights)
        assert "SHA-256" not in joined_hl
        assert "process-group" not in joined_hl
        guide = rel.get("guide") or []
        assert len(guide) == 3
        assert all(sec.get("heading") and sec.get("items") for sec in guide)

        # Node vm runtime smoke test: verifies zero missing globals & What's New first-load toggle
        import shutil
        if shutil.which("node"):
            smoke_js = r"""
const fs = require("fs");
const vm = require("vm");
const boot = { ...JSON.parse(process.argv[1]), initial_files: [] };
const filesRes = { dir: boot.root_dir, root_dir: boot.root_dir, parent: null, entries: [] };

function runLoad(initialSeen) {
  const els = new Map();
  const store = new Map();
  if (initialSeen) store.set("graticule.lastSeenVersion", initialSeen);
  function makeEl(id = "") {
    const classes = new Set(id === "whatsNewModal" || id === "errorBanner" || id === "quickGuidePane" ? ["hidden"] : []);
    return {
      id, textContent: "", innerHTML: "", value: "", checked: false, disabled: false,
      style: { setProperty() {} }, dataset: {}, children: [], scrollWidth: 0, scrollLeft: 0,
      listeners: {},
      classList: {
        add(c) { classes.add(c); },
        remove(c) { classes.delete(c); },
        contains(c) { return classes.has(c); },
        toggle(c, force) {
          const on = force === undefined ? !classes.has(c) : Boolean(force);
          if (on) classes.add(c); else classes.delete(c);
          return on;
        },
      },
      addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); },
      removeEventListener() {}, setAttribute() {},
      appendChild(child) { this.children.push(child); return child; },
      querySelector() { return makeEl(); }, querySelectorAll() { return []; },
      focus() {}, click() { for (const fn of (this.listeners.click || [])) fn(); },
    };
  }
  const getEl = (id) => { if (!els.has(id)) els.set(id, makeEl(id)); return els.get(id); };
  const ctx = {
    window: null, console, setTimeout, clearTimeout, URL, Blob, Float32Array, Uint8Array,
    addEventListener() {}, removeEventListener() {},
    atob: (s) => Buffer.from(s, "base64").toString("binary"),
    document: {
      getElementById: getEl,
      createElement: () => makeEl(),
      querySelectorAll: () => [],
      addEventListener() {},
      documentElement: makeEl("html"),
      body: makeEl("body"),
      activeElement: makeEl("body"),
    },
    localStorage: {
      getItem: (k) => store.has(k) ? store.get(k) : null,
      setItem: (k, v) => store.set(k, String(v)),
    },
    navigator: {},
    fetch: async (url) => ({
      ok: true, status: 200,
      json: async () => url.startsWith("/api/bootstrap")
        ? { ok: true, result: boot }
        : { ok: true, result: filesRes },
    }),
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  for (const f of ["graticule/web/static/app-helpers.js", "graticule/web/static/app-panels.js", "graticule/web/static/app.js"]) {
    vm.runInContext(fs.readFileSync(f, "utf8"), ctx, { filename: f });
  }
  return { getEl, store };
}

(async () => {
  const first = runLoad(null);
  await new Promise((r) => setTimeout(r, 80));
  if (!first.getEl("errorBanner").classList.contains("hidden")) {
    throw new Error("Unexpected error banner on load: " + first.getEl("errorText").textContent);
  }
  if (first.getEl("whatsNewModal").classList.contains("hidden")) {
    throw new Error("Expected whatsNewModal to be shown on first load");
  }
  if (!first.getEl("whatsNewTitle").textContent.includes(boot.version)) {
    throw new Error("Unexpected whatsNewTitle: " + first.getEl("whatsNewTitle").textContent);
  }
  if (first.getEl("quickGuideContent").children.length !== 3) {
    throw new Error("Expected 3 Quick Guide sections, got " + first.getEl("quickGuideContent").children.length);
  }
  first.getEl("quickGuideTabBtn").click();
  if (first.getEl("quickGuidePane").classList.contains("hidden") || !first.getEl("whatsNewPane").classList.contains("hidden")) {
    throw new Error("Expected Quick Guide tab click to toggle panes");
  }
  if (!first.getEl("whatsNewTitle").textContent.includes("Quick Guide")) {
    throw new Error("Unexpected Quick Guide title: " + first.getEl("whatsNewTitle").textContent);
  }
  first.getEl("whatsNewTabBtn").click();
  if (first.getEl("whatsNewPane").classList.contains("hidden") || !first.getEl("quickGuidePane").classList.contains("hidden")) {
    throw new Error("Expected What's New tab click to toggle back");
  }

  const second = runLoad(boot.version);
  await new Promise((r) => setTimeout(r, 80));
  if (!second.getEl("whatsNewModal").classList.contains("hidden")) {
    throw new Error("Expected whatsNewModal to stay hidden when version already seen");
  }
  console.log("WEBUI_SMOKE_OK");
})().catch((err) => { console.error(err); process.exit(1); });
"""
            smoke = subprocess.run(
                ["node", "-e", smoke_js, json.dumps(boot["result"])],
                capture_output=True, text=True, timeout=15,
            )
            assert smoke.returncode == 0, f"WebUI smoke test failed:\n{smoke.stderr}\n{smoke.stdout}"
            assert "WEBUI_SMOKE_OK" in smoke.stdout

        # Quick preview transcoding (JPEG & TIFF)
        jpg_resp = _req(f"{base}{res['image_url']}?download=1&format=jpg&name=field.jpg", headers=tok_hdr)
        assert jpg_resp.headers.get("Content-Type") == "image/jpeg"
        assert jpg_resp.read()[:2] == b"\xff\xd8"
        tif_resp = _req(f"{base}{res['image_url']}?download=1&format=tif&name=field.tif", headers=tok_hdr)
        assert tif_resp.headers.get("Content-Type") == "image/tiff"
        assert tif_resp.read()[:4] in (b"II*\x00", b"MM\x00*")

        # selection_region honors exact=False (outward snap) vs exact=True (raw)
        sel_snap = json.loads(
            _req(
                f"{base}/api/selection_region",
                method="POST",
                data={
                    "u0": 0.137, "v0": 0.214, "u1": 0.613, "v1": 0.786,
                    "region": [0.0, 360.0, -90.0, 90.0],
                    "projection": "Q16c",
                    "dims_cm": res["dims_cm"],
                    "exact": False,
                },
                headers=tok_hdr,
            ).read().decode("utf-8")
        )
        sel_exact = json.loads(
            _req(
                f"{base}/api/selection_region",
                method="POST",
                data={
                    "u0": 0.137, "v0": 0.214, "u1": 0.613, "v1": 0.786,
                    "region": [0.0, 360.0, -90.0, 90.0],
                    "projection": "Q16c",
                    "dims_cm": res["dims_cm"],
                    "exact": True,
                },
                headers=tok_hdr,
            ).read().decode("utf-8")
        )
        r_snap = sel_snap["result"]["region"]
        r_exact = sel_exact["result"]["region"]
        assert r_snap[0] <= r_exact[0] and r_snap[1] >= r_exact[1]
        assert r_snap[2] <= r_exact[2] and r_snap[3] >= r_exact[3]
        assert all(val == round(val) for val in r_snap)
        assert any(val != round(val) for val in r_exact)

        # Bootstrap exposes python, gs_bin, palette_stops, and slurm metadata
        assert boot["result"]["python"]
        assert "gs_bin" in boot["result"]
        assert isinstance(boot["result"]["palette_stops"], dict)
        assert len(boot["result"]["palette_stops"]) == 19
        assert "slurm_available" in boot["result"]
        assert "slurm_partition" in boot["result"]
        assert "slurm_threshold_gb" in boot["result"]

        # /api/environment GET & POST (invalid gmt_bin rejected, Slurm settings update cleanly)
        env_get = json.loads(_req(f"{base}/api/environment", headers=tok_hdr).read().decode("utf-8"))
        assert env_get["ok"] is True
        assert env_get["result"]["gmt_available"] is True
        assert env_get["result"]["python"]
        try:
            _req(
                f"{base}/api/environment",
                method="POST",
                data={"gmt_bin": "/nonexistent/graticule_missing_gmt"},
                headers=tok_hdr,
            )
            raise AssertionError("Expected 400 for invalid gmt_bin")
        except urllib.error.HTTPError as exc:
            assert exc.code == 400

        env_upd = json.loads(
            _req(
                f"{base}/api/environment",
                method="POST",
                data={"slurm_enabled": False, "slurm_partition": "custom_part", "slurm_threshold_gb": 2.5},
                headers=tok_hdr,
            ).read().decode("utf-8")
        )
        assert env_upd["ok"] is True
        assert env_upd["result"]["slurm_enabled"] is False
        assert env_upd["result"]["slurm_partition"] == "custom_part"
        assert env_upd["result"]["slurm_threshold_gb"] == 2.5
        # Reset back to defaults
        _req(
            f"{base}/api/environment",
            method="POST",
            data={"slurm_enabled": True, "slurm_partition": "", "slurm_threshold_gb": 1.0},
            headers=tok_hdr,
        )

        # Bootstrap succeeds even when GMT is unavailable
        from unittest import mock
        with mock.patch("graticule.backend.gmt_engine.GMTEngine._find_gmt", return_value=None):
            server.service._engine = None
            boot_no_gmt = json.loads(_req(f"{base}/api/bootstrap", headers=tok_hdr).read().decode("utf-8"))
            assert boot_no_gmt["ok"] is True
            assert boot_no_gmt["result"]["gmt_available"] is False
            assert boot_no_gmt["result"]["gmt_error"]

        # parse_script endpoint
        parsed_res = json.loads(
            _req(
                f"{base}/api/parse_script",
                method="POST",
                data={"script": script_res["result"]["script"], "fallback_config": res["resolved_config"]},
                headers=tok_hdr,
            ).read().decode("utf-8")
        )
        assert parsed_res["ok"] is True
        assert parsed_res["result"]["config"]["projection"] == res["resolved_config"]["projection"]

        # run_script endpoint runs in heavy pool and serves preview PNG
        run_res = json.loads(
            _req(
                f"{base}/api/run_script",
                method="POST",
                data={"script": script_res["result"]["script"], "fallback_config": res["resolved_config"]},
                headers=tok_hdr,
            ).read().decode("utf-8")
        )
        assert run_res["ok"] is True, run_res.get("error")
        assert run_res["result"]["image_url"]
        custom_png = _req(f"{base}{run_res['result']['image_url']}", headers=tok_hdr).read()
        assert custom_png[:8] == b"\x89PNG\r\n\x1a\n"
    finally:
        server.close()


def test_web_server_symlink_inside_root_and_traversal_blocked(grids, tmp_path):
    global_nc, _ = grids
    root = tmp_path / "models_root"
    external_dir = tmp_path / "external_share"
    root.mkdir()
    external_dir.mkdir()
    linked_file = external_dir / "linked.nc"
    linked_file.write_bytes(global_nc.read_bytes())
    os.symlink(str(external_dir), str(root / "EXT_LINK"))

    server = GraticuleWebServer(host="127.0.0.1", port=0, root_dir=str(root))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.port}"
    tok_hdr = {"X-Graticule-Token": server.token}
    try:
        # Root lists symlink directory with logical path
        listing = json.loads(_req(f"{base}/api/files", headers=tok_hdr).read().decode("utf-8"))
        assert listing["ok"] is True
        ext_entry = next(e for e in listing["result"]["entries"] if e["name"] == "EXT_LINK")
        assert ext_entry["is_dir"] is True
        assert ext_entry["path"] == str(root / "EXT_LINK")

        # Browsing symlinked directory keeps parent inside logical root
        sub = json.loads(_req(f"{base}/api/files?dir={urllib.request.quote(ext_entry['path'])}", headers=tok_hdr).read().decode("utf-8"))
        assert sub["ok"] is True
        assert sub["result"]["parent"] == str(root)
        file_entry = next(e for e in sub["result"]["entries"] if e["name"] == "linked.nc")

        # Opening dataset via symlink works and subsequent render using resolved file_path works
        ds = json.loads(
            _req(f"{base}/api/open_dataset", method="POST", data={"path": file_entry["path"]}, headers=tok_hdr).read().decode("utf-8")
        )
        assert ds["ok"] is True
        resolved_path = ds["result"]["file_path"]
        assert server.validate_path(resolved_path) == resolved_path

        # Direct access to external_dir itself (without going through symlink) is still denied
        try:
            _req(f"{base}/api/files?dir={urllib.request.quote(str(external_dir))}", headers=tok_hdr)
            raise AssertionError("Expected 403 for direct external directory")
        except urllib.error.HTTPError as exc:
            assert exc.code == 403

        # Traversal with .. out of symlink is denied
        try:
            _req(
                f"{base}/api/open_dataset",
                method="POST",
                data={"path": str(root / "EXT_LINK" / ".." / ".." / "etc" / "passwd")},
                headers=tok_hdr,
            )
            raise AssertionError("Expected 403 for traversal")
        except urllib.error.HTTPError as exc:
            assert exc.code == 403
    finally:
        server.close()


def test_web_server_cli_security_idle_and_json_startup(tmp_path):
    # Non-loopback --no-token must be refused
    rc = run_serve_cli(["--host", "0.0.0.0", "--port", "0", "--no-token", "--root", str(tmp_path)])
    assert rc == 2

    # --json-startup emits GRATICULE_READY JSON and --idle-timeout exits automatically
    env = os.environ.copy()
    env["PYTHONPATH"] = os.getcwd()
    proc = subprocess.Popen(
        [
            sys.executable, "-B", "-m", "graticule", "serve",
            "--host", "127.0.0.1",
            "--port", "0",
            "--root", str(tmp_path),
            "--idle-timeout", "0.6",
            "--json-startup",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        line = proc.stdout.readline().strip()
        assert line.startswith("GRATICULE_READY "), line
        payload = json.loads(line[len("GRATICULE_READY "):])
        assert payload["port"] > 0
        assert payload["token"]
        assert payload["pid"] == proc.pid
        t0 = time.monotonic()
        proc.wait(timeout=5)
        assert proc.returncode == 0
        assert (time.monotonic() - t0) < 5.0
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=3)
