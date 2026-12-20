"""Zero-dependency HTTP/JSON Web server for local and SSH-forwarded Graticule sessions."""

import argparse
from collections import OrderedDict
import email.utils
import getpass
import hashlib
import hmac
import io
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import sys
import tempfile
import threading
import time
from typing import Any, Dict, Iterable, List, Optional, Set, Tuple
from urllib.parse import parse_qs, quote, urlparse
import webbrowser

from ..backend.nc_reader import format_cdl
from ..backend.plot_config import PALETTE_STOPS
from ..backend.service import GraticuleService, load_release_notes


STATIC_DIR = Path(__file__).resolve().parent / "static"
SUPPORTED_EXTENSIONS = frozenset({".nc", ".nc4", ".cdf", ".grd", ".h5", ".hdf5", ".npz"})
EXPORT_CONTENT_TYPES = {
    "png": "image/png",
    "jpg": "image/jpeg",
    "tif": "image/tiff",
    "pdf": "application/pdf",
    "svg": "image/svg+xml",
    "eps": "application/postscript",
    "ps": "application/postscript",
}
COOKIE_NAME = "graticule_token"
MAX_PREVIEW_ENTRIES = 32
MAX_JSON_BODY = 2 * 1024 * 1024

_LOGIN_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Graticule — Sign In</title>
<link rel="icon" href="/favicon.ico?v=0.9.0" sizes="any">
<link rel="icon" type="image/png" sizes="32x32" href="/static/favicon-32.png?v=0.9.0">
<link rel="icon" type="image/png" sizes="64x64" href="/static/favicon-64.png?v=0.9.0">
<link rel="apple-touch-icon" sizes="180x180" href="/apple-touch-icon.png?v=0.9.0">
<style>
  :root { color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: Canvas; color: CanvasText; }
  form { width: min(380px, 90vw); padding: 24px; border: 1px solid color-mix(in srgb, CanvasText 15%, transparent); border-radius: 12px; display: grid; gap: 12px; }
  h1 { margin: 0; font-size: 20px; }
  p { margin: 0; font-size: 13px; opacity: 0.72; line-height: 1.45; }
  input { padding: 8px 10px; border-radius: 6px; border: 1px solid color-mix(in srgb, CanvasText 22%, transparent); font: inherit; background: Field; color: FieldText; }
  button { padding: 8px 12px; border-radius: 6px; border: 0; background: #0a84ff; color: #fff; font: inherit; font-weight: 500; cursor: pointer; }
  .err { color: #d70015; font-size: 12px; }
</style>
</head>
<body>
<form method="GET" action="/">
  <h1>Graticule Web</h1>
  <p>Enter the session access token printed in your terminal when running <code>graticule serve</code>.</p>
  __ERROR__
  <input type="password" name="token" placeholder="Access token" autofocus required>
  <button type="submit">Open Workspace</button>
</form>
</body>
</html>
"""


def _sanitize_filename(name: str, fallback: str = "map") -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.basename(name or "")).strip("._")
    return cleaned or fallback


def _normalize_export_format(fmt: str) -> str:
    low = (fmt or "png").strip().lower().lstrip(".")
    low = {"jpeg": "jpg", "tiff": "tif"}.get(low, low)
    if low not in EXPORT_CONTENT_TYPES:
        raise ValueError(f"Unsupported export format: {fmt}")
    return low


class _GraticuleHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class GraticuleWebServer:
    """Thread-safe local/SSH HTTP server wrapping GraticuleService."""

    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 8765,
        root_dir: Optional[str] = None,
        initial_files: Iterable[str] = (),
        token: Optional[str] = None,
        require_token: bool = True,
        idle_timeout: float = 0.0,
    ):
        self.host = host
        self.root_lexical = os.path.abspath(os.path.expanduser(root_dir or os.getcwd()))
        self.root_dir = os.path.realpath(self.root_lexical)
        self._allowed_lock = threading.Lock()
        self.allowed_files: Set[str] = set()
        self.initial_files: List[str] = []
        for raw_path in initial_files:
            lex = os.path.abspath(os.path.expanduser(raw_path))
            real = os.path.realpath(lex)
            if os.path.isfile(real):
                self.allowed_files.add(real)
                self.initial_files.append(real)
        self.require_token = bool(require_token)
        self.token: Optional[str] = (token or secrets.token_urlsafe(24)) if self.require_token else None
        self.idle_timeout = max(0.0, float(idle_timeout or 0.0))
        self._last_activity = time.monotonic()
        self._stop_watchdog = threading.Event()
        self._watchdog_thread: Optional[threading.Thread] = None
        self._serving = False
        self._closed = False

        self.service = GraticuleService()
        self._preview_lock = threading.Lock()
        self._previews: OrderedDict[str, str] = OrderedDict()

        self._httpd = self._build_httpd(host, port)
        self.port = int(self._httpd.server_address[1])
        if self.idle_timeout > 0.0:
            self._start_idle_watchdog()

    def _touch_activity(self) -> None:
        self._last_activity = time.monotonic()

    def _start_idle_watchdog(self) -> None:
        def _watch() -> None:
            interval = max(0.05, min(15.0, self.idle_timeout / 4.0))
            while not self._stop_watchdog.wait(interval):
                if (time.monotonic() - self._last_activity) >= self.idle_timeout:
                    try:
                        self._httpd.shutdown()
                    except Exception:
                        pass
                    return

        self._watchdog_thread = threading.Thread(target=_watch, name="graticule-idle-watchdog", daemon=True)
        self._watchdog_thread.start()

    def _build_httpd(self, host: str, port: int) -> ThreadingHTTPServer:
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

            def _send_bytes(
                self,
                status: int,
                body: bytes,
                content_type: str,
                extra_headers: Optional[List[Tuple[str, str]]] = None,
                cache_control: str = "no-store",
            ) -> None:
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", cache_control)
                if extra_headers:
                    for key, value in extra_headers:
                        self.send_header(key, value)
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)

            def do_HEAD(self) -> None:  # noqa: N802
                self.do_GET()

            def _serve_icon_file(self, target: Path, content_type: str) -> None:
                data = target.read_bytes()
                etag = f'"{hashlib.sha256(data).hexdigest()[:16]}"'
                last_mod = email.utils.formatdate(target.stat().st_mtime, usegmt=True)
                self._send_bytes(
                    200,
                    data,
                    content_type,
                    extra_headers=[("ETag", etag), ("Last-Modified", last_mod)],
                    cache_control="public, max-age=86400",
                )

            def _send_json(self, status: int, payload: Dict[str, Any]) -> None:
                raw = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
                self._send_bytes(status, raw, "application/json; charset=utf-8")

            def _send_error_json(self, status: int, message: str) -> None:
                self._send_json(status, {"ok": False, "error": message})

            def _read_json(self) -> Dict[str, Any]:
                length_raw = self.headers.get("Content-Length", "0")
                try:
                    length = int(length_raw)
                except ValueError:
                    raise ValueError("Invalid Content-Length header.")
                if length < 0 or length > MAX_JSON_BODY:
                    raise ValueError("Request body too large.")
                raw = self.rfile.read(length) if length > 0 else b"{}"
                data = json.loads(raw.decode("utf-8"))
                if not isinstance(data, dict):
                    raise ValueError("JSON body must be an object.")
                return data

            def _extract_token(self, query: Dict[str, List[str]]) -> Optional[str]:
                header_tok = self.headers.get("X-Graticule-Token")
                if header_tok:
                    return header_tok.strip()
                auth = self.headers.get("Authorization", "")
                if auth.lower().startswith("bearer "):
                    return auth[7:].strip()
                q_tok = query.get("token")
                if q_tok and q_tok[0]:
                    return q_tok[0]
                raw_cookie = self.headers.get("Cookie", "")
                if raw_cookie:
                    jar = cookies.SimpleCookie()
                    try:
                        jar.load(raw_cookie)
                        morsel = jar.get(COOKIE_NAME)
                        if morsel and morsel.value:
                            return morsel.value
                    except cookies.CookieError:
                        pass
                return None

            def _is_authorized(self, query: Dict[str, List[str]]) -> bool:
                if not owner.require_token or not owner.token:
                    return True
                supplied = self._extract_token(query)
                if not supplied:
                    return False
                return hmac.compare_digest(supplied, owner.token)

            def _require_auth_api(self, query: Dict[str, List[str]]) -> bool:
                if self._is_authorized(query):
                    return True
                self._send_error_json(401, "Unauthorized: missing or invalid session token.")
                return False

            def do_GET(self) -> None:  # noqa: N802
                owner._touch_activity()
                parsed = urlparse(self.path)
                path = parsed.path
                query = parse_qs(parsed.query)

                try:
                    if path == "/":
                        q_tok = query.get("token", [""])[0]
                        if owner.require_token and owner.token and q_tok:
                            if hmac.compare_digest(q_tok, owner.token):
                                cookie_hdr = f"{COOKIE_NAME}={owner.token}; HttpOnly; SameSite=Strict; Path=/"
                                self._send_bytes(
                                    302,
                                    b"",
                                    "text/plain; charset=utf-8",
                                    extra_headers=[("Location", "/"), ("Set-Cookie", cookie_hdr)],
                                )
                                return
                            html = _LOGIN_HTML.replace("__ERROR__", '<div class="err">Invalid token. Please try again.</div>')
                            self._send_bytes(401, html.encode("utf-8"), "text/html; charset=utf-8")
                            return
                        if not self._is_authorized(query):
                            html = _LOGIN_HTML.replace("__ERROR__", "")
                            self._send_bytes(200, html.encode("utf-8"), "text/html; charset=utf-8")
                            return
                        index_file = STATIC_DIR / "index.html"
                        self._send_bytes(200, index_file.read_bytes(), "text/html; charset=utf-8")
                        return

                    if path == "/favicon.ico":
                        ico_file = STATIC_DIR / "favicon.ico"
                        if ico_file.is_file():
                            self._serve_icon_file(ico_file, "image/x-icon")
                        else:
                            self._serve_icon_file(STATIC_DIR / "favicon-32.png", "image/png")
                        return

                    if path in (
                        "/apple-touch-icon.png",
                        "/apple-touch-icon-precomposed.png",
                        "/apple-touch-icon-180x180.png",
                    ):
                        touch_file = STATIC_DIR / "apple-touch-icon.png"
                        if touch_file.is_file():
                            self._serve_icon_file(touch_file, "image/png")
                        else:
                            self._send_error_json(404, "Not found.")
                        return

                    if path.startswith("/static/"):
                        name = os.path.basename(path[len("/static/"):])
                        if not name or "/" in name or ".." in name:
                            self._send_error_json(404, "Not found.")
                            return
                        target = (STATIC_DIR / name).resolve()
                        if target.parent != STATIC_DIR.resolve() or not target.is_file():
                            self._send_error_json(404, "Not found.")
                            return
                        ctype, _ = mimetypes.guess_type(target.name)
                        if name.startswith(("favicon", "apple-touch-icon")):
                            self._serve_icon_file(target, ctype or "image/png")
                        else:
                            self._send_bytes(
                                200,
                                target.read_bytes(),
                                ctype or "application/octet-stream",
                                cache_control="no-store",
                            )
                        return

                    if path == "/api/bootstrap":
                        if not self._require_auth_api(query):
                            return
                        env_status = owner.service.get_environment_status()
                        cpts = owner.service.dispatch("get_cpt_options", {})["cpts"]
                        self._send_json(200, {
                            "ok": True,
                            "result": {
                                **env_status,
                                "root_dir": owner.root_lexical,
                                "initial_files": list(owner.initial_files),
                                "cpts": cpts,
                                "palette_stops": PALETTE_STOPS,
                                "release_notes": load_release_notes(env_status["version"]),
                            },
                        })
                        return

                    if path == "/api/environment":
                        if not self._require_auth_api(query):
                            return
                        self._send_json(200, {"ok": True, "result": owner.service.get_environment_status()})
                        return

                    if path == "/api/files":
                        if not self._require_auth_api(query):
                            return
                        target_dir = query.get("dir", [owner.root_lexical])[0] or owner.root_lexical
                        result = owner.list_directory(target_dir)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path.startswith("/api/preview/"):
                        if not self._require_auth_api(query):
                            return
                        preview_id = path[len("/api/preview/"):].strip()
                        preview_path = owner.get_preview_path(preview_id)
                        if not preview_path or not os.path.isfile(preview_path):
                            self._send_error_json(404, "Preview not found or expired.")
                            return
                        src_ext = os.path.splitext(preview_path)[1].lower() or ".png"
                        req_fmt = query.get("format", [""])[0].strip().lower()
                        if req_fmt == "jpeg":
                            req_fmt = "jpg"
                        elif req_fmt == "tiff":
                            req_fmt = "tif"
                        headers: List[Tuple[str, str]] = []
                        if req_fmt in ("jpg", "tif") and src_ext != f".{req_fmt}":
                            try:
                                from PIL import Image
                            except ImportError:
                                self._send_error_json(400, "Quick JPEG/TIFF export requires Pillow on the server.")
                                return
                            buf = io.BytesIO()
                            with Image.open(preview_path) as im:
                                if req_fmt == "jpg":
                                    if im.mode in ("RGBA", "LA") or (im.mode == "P" and "transparency" in im.info):
                                        rgba = im.convert("RGBA")
                                        bg = Image.new("RGB", rgba.size, (255, 255, 255))
                                        bg.paste(rgba, mask=rgba.split()[-1])
                                        bg.save(buf, format="JPEG", quality=92)
                                    else:
                                        im.convert("RGB").save(buf, format="JPEG", quality=92)
                                    out_ext, ctype = ".jpg", "image/jpeg"
                                else:
                                    im.save(buf, format="TIFF", compression="tiff_deflate")
                                    out_ext, ctype = ".tif", "image/tiff"
                            payload = buf.getvalue()
                        else:
                            out_ext = src_ext
                            ctype, _ = mimetypes.guess_type(preview_path)
                            ctype = ctype or "image/png"
                            payload = Path(preview_path).read_bytes()
                        if query.get("download", ["0"])[0] == "1":
                            raw_name = query.get("name", [f"map{out_ext}"])[0]
                            stem = os.path.splitext(raw_name)[0]
                            dl_name = _sanitize_filename(stem, "map") + out_ext
                            headers.append(("Content-Disposition", f'attachment; filename="{dl_name}"'))
                        self._send_bytes(200, payload, ctype, extra_headers=headers)
                        return

                    self._send_error_json(404, "Unknown endpoint.")
                except PermissionError as exc:
                    self._send_error_json(403, str(exc))
                except FileNotFoundError as exc:
                    self._send_error_json(404, str(exc))
                except Exception as exc:
                    self._send_error_json(500, str(exc))

            def do_POST(self) -> None:  # noqa: N802
                owner._touch_activity()
                parsed = urlparse(self.path)
                path = parsed.path
                query = parse_qs(parsed.query)

                if not self._require_auth_api(query):
                    return

                try:
                    body = self._read_json()

                    if path == "/api/open_dataset":
                        real = owner.validate_path(str(body.get("path") or ""))
                        result = owner.service.dispatch("open_dataset", {"path": real})
                        meta = owner.service._get_dataset_meta(real)
                        result["cdl"] = format_cdl(meta)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/recommend_projections":
                        result = owner.service.dispatch("recommend_projections", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/render":
                        cfg = body.get("config")
                        if not isinstance(cfg, dict):
                            raise ValueError("Missing required parameter: config")
                        owner.validate_config_paths(cfg)
                        result = owner.run_heavy(owner.service.dispatch, "render", {
                            "config": cfg,
                            "is_export": False,
                            "include_hover": bool(body.get("include_hover", True)),
                            "canvas_pixels": body.get("canvas_pixels"),
                        })
                        image_path = result.pop("image_path")
                        pid = owner.register_preview(image_path)
                        result["preview_id"] = pid
                        result["image_url"] = f"/api/preview/{pid}"
                        vname = _sanitize_filename(str(cfg.get("variable_name") or "map"), "map")
                        result["download_url"] = f"/api/preview/{pid}?download=1&name={quote(vname + '.png')}"
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/export":
                        cfg = body.get("config")
                        if not isinstance(cfg, dict):
                            raise ValueError("Missing required parameter: config")
                        owner.validate_config_paths(cfg)
                        fmt = _normalize_export_format(str(body.get("format") or "png"))
                        raw_name = str(body.get("filename") or f"{cfg.get('variable_name') or 'map'}.{fmt}")
                        base = _sanitize_filename(os.path.splitext(raw_name)[0], "map")
                        download_name = f"{base}.{fmt}"
                        with tempfile.TemporaryDirectory(prefix="graticule_export_", dir=owner.service._temp_owner.name) as td:
                            out_path = os.path.join(td, download_name)
                            owner.run_heavy(owner.service.dispatch, "render", {
                                "config": cfg,
                                "output_path": out_path,
                                "is_export": True,
                                "include_hover": False,
                            })
                            data = Path(out_path).read_bytes()
                        self._send_bytes(
                            200,
                            data,
                            EXPORT_CONTENT_TYPES[fmt],
                            extra_headers=[("Content-Disposition", f'attachment; filename="{download_name}"')],
                        )
                        return

                    if path == "/api/scan_range":
                        owner.validate_source_and_spec(body.get("source_path"), body.get("grid_spec"))
                        result = owner.run_heavy(owner.service.dispatch, "scan_range", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/sample_value":
                        owner.validate_source_and_spec(None, body.get("grid_spec"))
                        result = owner.run_heavy(owner.service.dispatch, "sample_value", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/selection_region":
                        result = owner.service.dispatch("selection_region", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/generate_script":
                        cfg = body.get("config")
                        if isinstance(cfg, dict):
                            owner.validate_config_paths(cfg)
                        result = owner.service.dispatch("generate_script", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/parse_script":
                        fb = body.get("fallback_config")
                        if isinstance(fb, dict):
                            owner.validate_config_paths(fb)
                        result = owner.service.dispatch("parse_script", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/run_script":
                        fb = body.get("fallback_config")
                        if isinstance(fb, dict):
                            owner.validate_config_paths(fb)
                        result = owner.run_heavy(owner.service.dispatch, "run_script", body)
                        image_path = result.pop("image_path", None)
                        if image_path and os.path.isfile(image_path):
                            pid = owner.register_preview(image_path)
                            result["preview_id"] = pid
                            result["image_url"] = f"/api/preview/{pid}"
                            ext = os.path.splitext(image_path)[1].lower() or ".png"
                            result["download_url"] = f"/api/preview/{pid}?download=1&name=custom{ext}"
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/cn_border_status":
                        result = owner.service.dispatch("cn_border_status", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/install_cn_border":
                        if body.get("dest_dir"):
                            owner.validate_path(str(body["dest_dir"]))
                        if body.get("zip_path"):
                            owner.validate_path(str(body["zip_path"]))
                        result = owner.run_heavy(owner.service.dispatch, "install_cn_border", body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/environment":
                        result = owner.service.update_environment(body)
                        self._send_json(200, {"ok": True, "result": result})
                        return

                    if path == "/api/shutdown":
                        owner.service.terminate_active_jobs()
                        self._send_json(200, {"ok": True, "result": {"shutting_down": True}})
                        threading.Thread(target=owner.close, daemon=True).start()
                        return

                    self._send_error_json(404, "Unknown endpoint.")
                except PermissionError as exc:
                    self._send_error_json(403, str(exc))
                except FileNotFoundError as exc:
                    self._send_error_json(404, str(exc))
                except ValueError as exc:
                    self._send_error_json(400, str(exc))
                except Exception as exc:
                    self._send_error_json(500, str(exc))

        return _GraticuleHTTPServer((host, port), Handler)

    def run_heavy(self, fn, *args, **kwargs):
        return self.service._heavy_pool.submit(fn, *args, **kwargs).result()

    @staticmethod
    def _is_within(target: str, root: str) -> bool:
        try:
            return os.path.commonpath([target, root]) == root
        except ValueError:
            return False

    def validate_path(self, raw_path: str) -> str:
        if not raw_path:
            raise ValueError("Missing path.")
        lex = os.path.abspath(os.path.expanduser(raw_path))
        real = os.path.realpath(lex)
        with self._allowed_lock:
            if real in self.allowed_files:
                return real
        in_real_root = self._is_within(real, self.root_dir)
        in_lex_root = self._is_within(lex, self.root_lexical) or self._is_within(lex, self.root_dir)
        if not (in_real_root or in_lex_root):
            raise PermissionError("Access outside configured root directory is denied.")
        # Record symlink-resolved files opened through a valid path under --root
        # so follow-up render/scan/sample requests using meta.file_path succeed.
        if not in_real_root and os.path.isfile(real):
            with self._allowed_lock:
                self.allowed_files.add(real)
        return real

    def validate_source_and_spec(self, source_path: Optional[str], grid_spec: Optional[str]) -> None:
        if source_path:
            self.validate_path(str(source_path))
        if grid_spec:
            file_part = str(grid_spec).split("?", 1)[0]
            if file_part:
                self.validate_path(file_part)

    def validate_config_paths(self, cfg: Dict[str, Any]) -> None:
        self.validate_source_and_spec(cfg.get("source_path"), cfg.get("grid_spec"))
        if cfg.get("cn_border_dir"):
            self.validate_path(str(cfg["cn_border_dir"]))

    def list_directory(self, raw_dir: str) -> Dict[str, Any]:
        lex_dir = os.path.abspath(os.path.expanduser(raw_dir))
        real_dir = self.validate_path(lex_dir)
        if not os.path.isdir(real_dir):
            raise FileNotFoundError(f"Directory not found: {raw_dir}")
        entries: List[Dict[str, Any]] = []
        for name in sorted(os.listdir(real_dir), key=lambda s: s.lower()):
            if name.startswith("."):
                continue
            logical_full = os.path.join(lex_dir, name)
            try:
                if os.path.isdir(logical_full):
                    entries.append({"name": name, "path": logical_full, "is_dir": True, "size": 0})
                elif os.path.isfile(logical_full) and os.path.splitext(name)[1].lower() in SUPPORTED_EXTENSIONS:
                    entries.append({"name": name, "path": logical_full, "is_dir": False, "size": os.path.getsize(logical_full)})
            except OSError:
                continue
        entries.sort(key=lambda item: (not item["is_dir"], item["name"].lower()))
        parent: Optional[str] = None
        if lex_dir not in (self.root_lexical, self.root_dir):
            cand = os.path.dirname(lex_dir)
            if self._is_within(cand, self.root_lexical) or self._is_within(cand, self.root_dir):
                parent = cand
        return {"dir": lex_dir, "root_dir": self.root_lexical, "parent": parent, "entries": entries}

    def register_preview(self, image_path: str) -> str:
        pid = secrets.token_urlsafe(16)
        with self._preview_lock:
            self._previews[pid] = image_path
            self._previews.move_to_end(pid)
            while len(self._previews) > MAX_PREVIEW_ENTRIES:
                self._previews.popitem(last=False)
        return pid

    def get_preview_path(self, preview_id: str) -> Optional[str]:
        with self._preview_lock:
            return self._previews.get(preview_id)

    def url(self, include_token: bool = True) -> str:
        base = f"http://{self.host}:{self.port}/"
        if include_token and self.require_token and self.token:
            return f"{base}?token={self.token}"
        return base

    def browser_url(self, include_token: bool = True) -> str:
        if self.host == "127.0.0.1":
            base = f"http://localhost:{self.port}/"
            if include_token and self.require_token and self.token:
                return f"{base}?token={self.token}"
            return base
        return self.url(include_token=include_token)

    def serve_forever(self) -> None:
        self._serving = True
        try:
            self._httpd.serve_forever()
        finally:
            self._serving = False

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._stop_watchdog.set()
        self.service.terminate_active_jobs()
        if self._serving:
            try:
                self._httpd.shutdown()
            except Exception:
                pass
        try:
            self._httpd.server_close()
        except Exception:
            pass
        self.service.close()


def detect_hpc_job() -> bool:
    """Return True when running inside a batch-scheduler compute job."""
    return any(os.environ.get(var) for var in ("SLURM_JOB_ID", "PBS_JOBID", "LSB_JOBID"))


def pick_available_port(host: str, preferred_port: int = 8765) -> int:
    """Return preferred_port if bindable on host, otherwise 0 (ephemeral free port)."""
    if preferred_port <= 0:
        return 0
    probe_host = host or "127.0.0.1"
    family = socket.AF_INET6 if ":" in probe_host else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind((probe_host, preferred_port))
            return preferred_port
        except OSError:
            return 0


def build_serve_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="graticule --serve",
        description="Start the Graticule HTTP server",
    )
    parser.add_argument("files", nargs="*", help="Optional dataset files to open on launch")
    parser.add_argument("--host", default=None, help="Bind address (default: 127.0.0.1, or 0.0.0.0 in HPC jobs)")
    parser.add_argument("--port", type=int, default=8765, help="Bind port (default: 8765; auto-falls back if busy)")
    parser.add_argument("--root", default=None, help="Root directory allowed for file browsing (default: cwd)")
    parser.add_argument("--open", dest="open_browser", action="store_true", help="Open Web UI in default browser")
    parser.add_argument("--no-token", action="store_true", help="Disable session access token (loopback only)")
    parser.add_argument("--idle-timeout", type=float, default=0.0, help="Exit after N seconds of inactivity (0 disables)")
    parser.add_argument("--login-host", default=None, help="SSH login host shown in forwarding hints (for HPC compute nodes)")
    parser.add_argument("--json-startup", action="store_true", help="Print a machine-readable GRATICULE_READY JSON line on startup")
    parser.add_argument("--gmt", default=None, help="Explicit GMT executable path")
    parser.add_argument("--slurm-partition", default=None, help="Slurm partition for large-dataset compute offloading")
    parser.add_argument("--slurm-threshold-gb", type=float, default=None, help="File-size threshold in GiB for Slurm offloading (default: 1.0, 0 disables)")
    return parser


def run_serve_cli(argv: List[str]) -> int:
    args = build_serve_parser().parse_args(argv)
    if args.gmt:
        os.environ["GMT_BIN"] = str(args.gmt)
    if args.slurm_partition is not None:
        os.environ["GRATICULE_SLURM_PARTITION"] = str(args.slurm_partition)
    if args.slurm_threshold_gb is not None:
        os.environ["GRATICULE_SLURM_THRESHOLD_GB"] = str(args.slurm_threshold_gb)
    in_hpc = detect_hpc_job()
    host = args.host if args.host is not None else ("0.0.0.0" if in_hpc else "127.0.0.1")
    require_token = not args.no_token
    if in_hpc and host not in ("127.0.0.1", "localhost", "::1"):
        require_token = True
    if not require_token and host not in ("127.0.0.1", "localhost", "::1"):
        print(
            "Error: --no-token is only allowed on loopback hosts (127.0.0.1, localhost, ::1).",
            file=sys.stderr,
        )
        return 2

    root_dir = args.root or os.getcwd()
    port = pick_available_port(host, args.port)
    server = GraticuleWebServer(
        host=host,
        port=port,
        root_dir=root_dir,
        initial_files=args.files,
        require_token=require_token,
        idle_timeout=args.idle_timeout,
    )

    def _handle_stop(_signum, _frame):
        def _stop() -> None:
            try:
                server.service.terminate_active_jobs()
            except Exception:
                pass
            try:
                server._httpd.shutdown()
            except Exception:
                pass
        threading.Thread(target=_stop, daemon=True).start()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, _handle_stop)
        except Exception:
            pass

    url = server.url(include_token=True)
    open_url = server.browser_url(include_token=True)
    user = getpass.getuser()
    hostname = socket.gethostname()
    if args.json_startup:
        ready = {
            "host": server.host,
            "port": server.port,
            "token": server.token,
            "root_dir": server.root_lexical,
            "pid": os.getpid(),
            "url": url,
        }
        print("GRATICULE_READY " + json.dumps(ready, ensure_ascii=False), flush=True)
    else:
        print("Graticule server started.")
        if args.port > 0 and server.port != args.port:
            print(f"  Note           : port {args.port} was busy; using {server.port}")
        print(f"  Root directory : {server.root_lexical}")
        print(f"  Open URL       : {open_url}")
        if args.login_host:
            print(f"  SSH forwarding : ssh -L {server.port}:{hostname}:{server.port} {user}@{args.login_host}")
        elif in_hpc or server.host not in ("127.0.0.1", "localhost", "::1"):
            login_hint = args.login_host or "<login_host>"
            print(f"  SSH forwarding : ssh -L {server.port}:{hostname}:{server.port} {user}@{login_hint}")
        else:
            print(f"  SSH forwarding : ssh -L {server.port}:127.0.0.1:{server.port} {user}@{hostname}")
        if server.idle_timeout > 0:
            print(f"  Idle timeout   : {int(server.idle_timeout)}s")
        print("  Press Ctrl+C to stop.")
        sys.stdout.flush()

    if args.open_browser:
        try:
            webbrowser.open(open_url)
        except Exception:
            pass

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.close()
    return 0
