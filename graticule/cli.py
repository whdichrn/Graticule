"""Unified CLI launcher for Graticule's HTTP server core.

Examples:
  graticule                              # Serve cwd; open GUI on macOS or serve headless elsewhere
  graticule ./dataset.nc                 # Open a local dataset in a new GUI window
  graticule ./data --web                 # Open a local folder in the browser Web UI
  graticule ssh user@host:/path/to/data  # Sync, tunnel, and open a remote dataset or directory
  graticule user@host:/path/to/file.nc   # Shorthand SSH target
  graticule ssh://user@host/path/to/data # URI SSH target
  graticule http://127.0.0.1:8765/?token=...  # Attach GUI or browser to a running server
  graticule --serve --root /data         # Foreground server only (auto-falls back if port busy)
"""

import argparse
from dataclasses import dataclass, field
import getpass
import hashlib
import json
import os
from pathlib import Path
import posixpath
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import List, Optional
from urllib.parse import parse_qs, quote, unquote, urlparse, urlunparse
import urllib.request
import uuid
import webbrowser

from .web.server import (
    GraticuleWebServer,
    SUPPORTED_EXTENSIONS,
    detect_hpc_job,
    pick_available_port,
    run_serve_cli,
)


@dataclass
class TargetSpec:
    kind: str  # "local" | "ssh" | "url"
    root_dir: str = ""
    initial_files: List[str] = field(default_factory=list)
    ssh_host: str = ""
    remote_path: str = ""
    base_url: str = ""
    token: Optional[str] = None
    web_url: str = ""


def _shell_quote(value: str) -> str:
    return "'" + value.replace("'", "'\\''") + "'"


def _remote_path_expr(raw: str) -> str:
    trimmed = (raw or "").strip()
    if not trimmed or trimmed == "~":
        return '"$HOME"'
    if trimmed.startswith("~/"):
        rest = trimmed[2:].replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`")
        return f'"$HOME/{rest}"'
    return _shell_quote(trimmed)


def _split_remote_target(remote_path: str) -> tuple[str, Optional[str]]:
    cleaned = (remote_path or "~").strip() or "~"
    ext = posixpath.splitext(cleaned)[1].lower()
    if ext in SUPPORTED_EXTENSIONS:
        parent = posixpath.dirname(cleaned)
        if not parent:
            parent = "."
        return parent, cleaned
    return cleaned, None


def _looks_like_ssh_shorthand(token: str) -> bool:
    if "://" in token or ":" not in token:
        return False
    # Exclude Windows drive paths like C:\foo
    if len(token) >= 2 and token[1] == ":" and token[0].isalpha() and (len(token) == 2 or token[2] in ("\\", "/")):
        return False
    # Prefer existing local files/dirs containing colons
    if os.path.exists(os.path.expanduser(token)):
        return False
    host, _, path = token.partition(":")
    return bool(host and path)


def parse_targets(raw_targets: List[str], root_override: Optional[str] = None) -> TargetSpec:
    """Parse positional CLI targets into a local, SSH, or existing-URL TargetSpec."""
    targets = [t.strip() for t in raw_targets if t.strip()]
    if not targets:
        root = os.path.abspath(os.path.expanduser(root_override or os.getcwd()))
        return TargetSpec(kind="local", root_dir=root)

    # Support `graticule ssh host:/path` or `graticule ssh host`
    if targets[0] == "ssh" and len(targets) >= 2:
        raw = targets[1]
        if raw.startswith("ssh://"):
            return parse_targets([raw], root_override=root_override)
        if ":" in raw:
            host, _, path = raw.partition(":")
        else:
            host, path = raw, (root_override or "~")
        remote_root, remote_file = _split_remote_target(path)
        return TargetSpec(
            kind="ssh",
            ssh_host=host,
            remote_path=remote_root,
            initial_files=[remote_file] if remote_file else [],
        )

    if len(targets) == 1:
        single = targets[0]
        if single.startswith(("http://", "https://")):
            parsed = urlparse(single)
            q = parse_qs(parsed.query)
            token = q.get("token", [None])[0]
            base_url = urlunparse((parsed.scheme, parsed.netloc, "", "", "", ""))
            web_url = f"{base_url}/?token={token}" if token else f"{base_url}/"
            return TargetSpec(kind="url", base_url=base_url, token=token, web_url=web_url)
        if single.startswith("ssh://"):
            parsed = urlparse(single)
            host = parsed.netloc
            if parsed.port:
                host = parsed.hostname or host
            path = unquote(parsed.path or "/")
            if path.startswith("/~"):
                path = path[1:]
            remote_root, remote_file = _split_remote_target(path)
            return TargetSpec(
                kind="ssh",
                ssh_host=host,
                remote_path=remote_root,
                initial_files=[remote_file] if remote_file else [],
            )
        if _looks_like_ssh_shorthand(single):
            host, _, path = single.partition(":")
            remote_root, remote_file = _split_remote_target(path)
            return TargetSpec(
                kind="ssh",
                ssh_host=host,
                remote_path=remote_root,
                initial_files=[remote_file] if remote_file else [],
            )

    # Local file(s) and/or directory
    resolved = [os.path.abspath(os.path.expanduser(t)) for t in targets]
    files = [p for p in resolved if os.path.isfile(p)]
    dirs = [p for p in resolved if os.path.isdir(p)]
    if root_override:
        root = os.path.abspath(os.path.expanduser(root_override))
    elif len(dirs) == 1 and not files:
        root = dirs[0]
    else:
        bases = [os.path.dirname(f) for f in files] + dirs
        try:
            root = os.path.commonpath(bases) if bases else os.getcwd()
        except ValueError:
            root = os.path.dirname(files[0]) if files else os.getcwd()
    return TargetSpec(kind="local", root_dir=root, initial_files=files)


def write_gui_handoff(
    *,
    base_url: str,
    token: Optional[str],
    label: str,
    root_dir: str,
    initial_files: List[str],
    is_remote: bool,
    ssh_host: Optional[str] = None,
) -> str:
    """Write a 0600 temporary JSON handoff payload for Graticule.app."""
    payload: dict = {
        "base_url": base_url,
        "token": token,
        "label": label,
        "root_dir": root_dir,
        "initial_files": initial_files,
        "is_remote": is_remote,
    }
    if ssh_host:
        payload["ssh_host"] = ssh_host
    handoff_path = os.path.join(tempfile.gettempdir(), f"graticule_handoff_{uuid.uuid4().hex}.json")
    fd = os.open(handoff_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump(payload, stream, ensure_ascii=False)
    return handoff_path


def find_macos_app() -> Optional[str]:
    if sys.platform != "darwin":
        return None
    repo_app = Path(__file__).resolve().parent.parent / "macos" / "dist" / "Graticule.app"
    for cand in ("/Applications/Graticule.app", str(repo_app)):
        if os.path.isdir(cand):
            return cand
    return None


def open_in_gui(handoff_path: str) -> None:
    app_path = find_macos_app()
    url = f"graticule://open?handoff={quote(handoff_path, safe='')}"
    cmd = ["/usr/bin/open", "-a", app_path, url] if app_path else ["/usr/bin/open", url]
    subprocess.run(cmd, check=True)


def _choose_frontend(args: argparse.Namespace) -> str:
    if args.serve or args.json_startup:
        return "serve"
    if args.web:
        return "web"
    if args.gui:
        return "gui"
    if (
        sys.platform == "darwin"
        and not os.environ.get("SSH_CONNECTION")
        and not os.environ.get("SSH_TTY")
        and find_macos_app() is not None
    ):
        return "gui"
    return "serve"


def _find_free_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def compute_backend_hash(source_root: str) -> str:
    """Compute a deterministic SHA-256 fingerprint over graticule/ source files."""
    pkg_dir = Path(source_root) / "graticule"
    digest = hashlib.sha256()
    rel_files: List[tuple[str, Path]] = []
    for root, dirs, files in os.walk(pkg_dir):
        dirs[:] = sorted(d for d in dirs if d != "__pycache__")
        for fname in sorted(files):
            if fname.endswith(".pyc") or fname == ".DS_Store":
                continue
            full = Path(root) / fname
            rel = full.relative_to(pkg_dir).as_posix()
            rel_files.append((rel, full))
    for rel, full in sorted(rel_files, key=lambda item: item[0]):
        digest.update(rel.encode("utf-8"))
        digest.update(b"\0")
        digest.update(full.read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def _probe_remote_manifest(host: str) -> dict:
    """Read remote ~/.cache/graticule-remote/.manifest.json and verify server.py & python."""
    script = r"""
mf="$HOME/.cache/graticule-remote/.manifest.json"
srv="$HOME/.cache/graticule-remote/graticule/web/server.py"
if [ ! -f "$mf" ] || [ ! -f "$srv" ]; then
  echo "{}"
  exit 0
fi
cat "$mf"
"""
    try:
        res = subprocess.run(
            ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, "sh -s"],
            input=script,
            capture_output=True,
            text=True,
            timeout=15,
        )
        if res.returncode == 0 and res.stdout.strip():
            data = json.loads(res.stdout.strip())
            if isinstance(data, dict):
                return data
    except Exception:
        pass
    return {}


def _write_remote_manifest(host: str, sha256: str, python_bin: str) -> None:
    payload = json.dumps({"sha256": sha256, "python": python_bin})
    subprocess.run(
        [
            "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host,
            'mkdir -p "$HOME/.cache/graticule-remote" && cat > "$HOME/.cache/graticule-remote/.manifest.json"',
        ],
        input=payload,
        capture_output=True,
        text=True,
        timeout=15,
    )


def _check_remote_python(host: str, python_bin: str) -> bool:
    quoted = _shell_quote(python_bin)
    res = subprocess.run(
        [
            "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host,
            f'[ -x {quoted} ] && {quoted} -B -c "import numpy, xarray, netCDF4" >/dev/null 2>&1',
        ],
        capture_output=True,
        text=True,
        timeout=15,
    )
    return res.returncode == 0


def _sync_backend_over_ssh(host: str) -> None:
    source_root = str(Path(__file__).resolve().parent.parent)
    tar_proc = subprocess.Popen(
        ["/usr/bin/tar", "-cf", "-", "--exclude=__pycache__", "--exclude=*.pyc", "--exclude=.DS_Store", "-C", source_root, "graticule"],
        stdout=subprocess.PIPE,
        env={**os.environ, "COPYFILE_DISABLE": "1"},
    )
    ssh_proc = subprocess.Popen(
        [
            "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=12", host,
            'mkdir -p "$HOME/.cache/graticule-remote" && rm -rf "$HOME/.cache/graticule-remote/graticule" && tar -xf - -C "$HOME/.cache/graticule-remote"',
        ],
        stdin=tar_proc.stdout,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert tar_proc.stdout is not None
    tar_proc.stdout.close()
    _, err = ssh_proc.communicate(timeout=60)
    tar_proc.wait(timeout=30)
    if tar_proc.returncode != 0 or ssh_proc.returncode != 0:
        raise RuntimeError(f"Failed to sync backend to {host}: {err.strip()}")


def _detect_remote_python(host: str, remote_init: str = "") -> str:
    probe = r"""
best_any=""
seen=""
check_py() {
  py="$1"
  [ -n "$py" ] && [ -x "$py" ] || return 0
  case " $seen " in *" $py "*) return 0 ;; esac
  seen="$seen $py"
  if "$py" -B -c "import numpy, xarray, netCDF4" >/dev/null 2>&1; then
    dir="$(dirname "$py")"
    if [ -x "$dir/gmt" ]; then
      echo "$py"
      exit 0
    fi
    [ -z "$best_any" ] && best_any="$py"
  fi
}
[ -n "${CONDA_PREFIX:-}" ] && check_py "$CONDA_PREFIX/bin/python"
for py in $(sh -lc 'command -v python3 2>/dev/null; command -v python 2>/dev/null' 2>/dev/null); do
  check_py "$py"
done
if command -v conda >/dev/null 2>&1; then
  cbase="$(conda info --base 2>/dev/null || true)"
  if [ -n "$cbase" ]; then
    for py in "$cbase"/envs/*/bin/python; do
      check_py "$py"
    done
  fi
fi
for py in "$HOME"/micromamba/envs/*/bin/python "$HOME"/miniforge3/envs/*/bin/python "$HOME"/miniconda3/envs/*/bin/python "$HOME"/anaconda3/envs/*/bin/python "$HOME"/mambaforge/envs/*/bin/python; do
  check_py "$py"
done
[ -n "$best_any" ] && echo "$best_any" && exit 0
exit 42
"""
    init_cmd = (remote_init or "").strip()
    remote_shell = f"bash -lc {_shell_quote(init_cmd + ' && sh -s')}" if init_cmd else "sh -s"
    res = subprocess.run(
        ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=12", host, remote_shell],
        input=probe,
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode == 0 and res.stdout.strip():
        return res.stdout.strip().splitlines()[-1].strip()
    if res.returncode == 42:
        raise RuntimeError(
            f"No remote Python with numpy/xarray/netCDF4 found on {host}. "
            'Pass --python /path/to/python or --remote-init "module load ..." '
            "(or install numpy, xarray, netCDF4, and gmt in a conda/micromamba environment)."
        )
    raise RuntimeError(f"SSH Python probe failed on {host}: {res.stderr.strip()}")


def _wait_for_bootstrap(base_url: str, token: Optional[str], timeout_sec: float = 15.0) -> None:
    headers = {"X-Graticule-Token": token} if token else {}
    deadline = time.monotonic() + timeout_sec
    last_err = "no response"
    while time.monotonic() < deadline:
        try:
            req = urllib.request.Request(f"{base_url}/api/bootstrap", headers=headers)
            with urllib.request.urlopen(req, timeout=3):
                return
        except Exception as exc:
            last_err = str(exc)
            time.sleep(0.25)
    raise RuntimeError(f"Timed out connecting to {base_url}: {last_err}")


def _run_ssh_session(spec: TargetSpec, args: argparse.Namespace, frontend: str) -> int:
    host = spec.ssh_host
    source_root = str(Path(__file__).resolve().parent.parent)
    local_hash = compute_backend_hash(source_root)
    manifest = _probe_remote_manifest(host)

    did_sync = False
    if manifest.get("sha256") != local_hash:
        print(f"Syncing Graticule backend to {host}...", flush=True)
        _sync_backend_over_ssh(host)
        did_sync = True
    else:
        print(f"Remote backend on {host} is up to date (skipping sync).", flush=True)

    did_probe_py = False
    remote_init = (getattr(args, "remote_init", None) or "").strip()
    if args.python:
        remote_py = args.python
    elif manifest.get("python") and _check_remote_python(host, str(manifest["python"])):
        remote_py = str(manifest["python"])
    else:
        remote_py = _detect_remote_python(host, remote_init=remote_init)
        did_probe_py = True

    if did_sync or did_probe_py or manifest.get("python") != remote_py or manifest.get("sha256") != local_hash:
        _write_remote_manifest(host, local_hash, remote_py)

    remote_bin = posixpath.dirname(remote_py)
    root_expr = _remote_path_expr(spec.remote_path or "~")
    extra_flags = ""
    env_extras = ""
    if getattr(args, "gmt", None):
        extra_flags += f" --gmt {_shell_quote(args.gmt)}"
        env_extras += f" GMT_BIN={_shell_quote(args.gmt)}"
    if args.slurm_partition is not None:
        extra_flags += f" --slurm-partition {_shell_quote(args.slurm_partition)}"
    if args.slurm_threshold_gb is not None:
        extra_flags += f" --slurm-threshold-gb {float(args.slurm_threshold_gb)}"
    launch_cmd = (
        f'env PATH={_shell_quote(remote_bin)}:"$PATH" PYTHONPATH="$HOME/.cache/graticule-remote"{env_extras} '
        f"{_shell_quote(remote_py)} -B -m graticule --serve --host 127.0.0.1 --port 0 "
        f"--idle-timeout {int(args.idle_timeout or 3600)} --json-startup --root {root_expr}{extra_flags}"
    )
    inner_cmd = f"{remote_init} && {launch_cmd}" if remote_init else launch_cmd
    remote_cmd = f"bash -lc {_shell_quote(inner_cmd)}"

    srv = subprocess.Popen(
        [
            "/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=12",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
            host, remote_cmd,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    tun: Optional[subprocess.Popen[str]] = None
    remote_pid: Optional[int] = None
    stop_event = threading.Event()

    def _on_signal(_signum, _frame):
        stop_event.set()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, _on_signal)
        except Exception:
            pass

    try:
        assert srv.stdout is not None and srv.stderr is not None
        ready_line = ""
        for line in srv.stdout:
            if line.startswith("GRATICULE_READY "):
                ready_line = line.strip()
                break
        if not ready_line:
            raise RuntimeError(f"Remote backend failed to start:\n{srv.stderr.read().strip()}")
        ready = json.loads(ready_line[len("GRATICULE_READY "):])
        remote_port = int(ready["port"])
        remote_pid = int(ready["pid"])
        token = ready.get("token")
        remote_root = ready["root_dir"]

        local_port = pick_available_port("127.0.0.1", args.port) if args.port else _find_free_local_port()
        if local_port == 0:
            local_port = _find_free_local_port()

        tun = subprocess.Popen(
            [
                "/usr/bin/ssh", "-N", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                "-L", f"127.0.0.1:{local_port}:127.0.0.1:{remote_port}",
                host,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        base_url = f"http://127.0.0.1:{local_port}"
        web_url = f"http://localhost:{local_port}/?token={token}" if token else f"http://localhost:{local_port}/"
        _wait_for_bootstrap(base_url, token)

        initial_files: List[str] = []
        for raw_f in spec.initial_files:
            if raw_f.startswith("~/"):
                initial_files.append(posixpath.join(remote_root, posixpath.basename(raw_f)))
            else:
                initial_files.append(raw_f)

        print(f"Connected to {host}:{remote_root}", flush=True)
        print(f"  Local URL      : {web_url}", flush=True)
        print("  Press Ctrl+C to disconnect and stop remote server.", flush=True)

        if frontend == "gui":
            handoff = write_gui_handoff(
                base_url=base_url,
                token=token,
                label=f"{host}:{remote_root}",
                root_dir=remote_root,
                initial_files=initial_files,
                is_remote=True,
                ssh_host=host,
            )
            open_in_gui(handoff)
        elif frontend == "web":
            webbrowser.open(web_url)

        while not stop_event.is_set() and srv.poll() is None and tun.poll() is None:
            stop_event.wait(0.3)
        return 0
    finally:
        if tun is not None and tun.poll() is None:
            tun.terminate()
            try:
                tun.wait(timeout=3)
            except Exception:
                tun.kill()
        if srv.poll() is None:
            srv.terminate()
            try:
                srv.wait(timeout=3)
            except Exception:
                srv.kill()
        if remote_pid:
            subprocess.run(
                ["/usr/bin/ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", host, f"kill -TERM {remote_pid} 2>/dev/null || true"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )


def _run_local_server(spec: TargetSpec, args: argparse.Namespace, frontend: str) -> int:
    if getattr(args, "gmt", None):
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
        print("Error: --no-token is only allowed on loopback hosts (127.0.0.1, localhost, ::1).", file=sys.stderr)
        return 2

    preferred = args.port if args.port is not None else (0 if frontend == "gui" else 8765)
    port = pick_available_port(host, preferred)
    server = GraticuleWebServer(
        host=host,
        port=port,
        root_dir=spec.root_dir,
        initial_files=spec.initial_files,
        require_token=require_token,
        idle_timeout=args.idle_timeout,
    )

    def _handle_stop(_signum, _frame):
        threading.Thread(target=server._httpd.shutdown, daemon=True).start()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, _handle_stop)
        except Exception:
            pass

    base_url = f"http://{server.host}:{server.port}"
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
        if preferred > 0 and server.port != preferred:
            print(f"  Note           : port {preferred} was busy; using {server.port}")
        print(f"  Root directory : {server.root_lexical}")
        print(f"  Open URL       : {open_url}")
        if args.login_host:
            print(f"  SSH forwarding : ssh -L {server.port}:{hostname}:{server.port} {user}@{args.login_host}")
        elif in_hpc or server.host not in ("127.0.0.1", "localhost", "::1"):
            print(f"  SSH forwarding : ssh -L {server.port}:{hostname}:{server.port} {user}@{args.login_host or '<login_host>'}")
        else:
            print(f"  SSH forwarding : ssh -L {server.port}:127.0.0.1:{server.port} {user}@{hostname}")
        if server.idle_timeout > 0:
            print(f"  Idle timeout   : {int(server.idle_timeout)}s")
        print("  Press Ctrl+C to stop.")
        sys.stdout.flush()

    if frontend == "gui":
        handoff = write_gui_handoff(
            base_url=base_url,
            token=server.token,
            label=os.path.basename(server.root_lexical) or server.root_lexical,
            root_dir=server.root_lexical,
            initial_files=list(server.initial_files),
            is_remote=False,
        )
        open_in_gui(handoff)
    elif frontend == "web":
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


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="graticule",
        description="Graticule: Server-first NetCDF/GMT viewer & plotter launcher",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  graticule                              Open current directory (GUI on macOS, server elsewhere)
  graticule dataset.nc                   Open local dataset in a new GUI window
  graticule ./data --web                 Open local directory in browser Web UI
  graticule ssh user@host:/path/to/data  Connect to remote SSH host in foreground
  graticule user@host:/path/to/data      Shorthand SSH target
  graticule --serve --root /data         Start HTTP server without launching a UI
        """,
    )
    parser.add_argument("target", nargs="*", help="Local file/folder, SSH target (host:/path or ssh://...), or running server URL")
    ui = parser.add_mutually_exclusive_group()
    ui.add_argument("--gui", action="store_true", help="Open in a new macOS Graticule.app window")
    ui.add_argument("--web", action="store_true", help="Open in the default web browser")
    ui.add_argument("--serve", action="store_true", help="Run HTTP server only (no UI launch)")
    parser.add_argument("--host", default=None, help="Bind address (default: 127.0.0.1, or 0.0.0.0 in HPC jobs)")
    parser.add_argument("--port", type=int, default=None, help="Bind port (default: 8765 for --serve/--web, ephemeral for --gui)")
    parser.add_argument("--root", default=None, help="Root directory allowed for file browsing")
    parser.add_argument("--python", default=None, help="Explicit remote Python interpreter for SSH targets")
    parser.add_argument("--gmt", default=None, help="Explicit GMT executable path for local or remote server")
    parser.add_argument("--remote-init", default=None, help="Shell init command run before remote launch (e.g. 'module load gmt')")
    parser.add_argument("--no-token", action="store_true", help="Disable session token (loopback only)")
    parser.add_argument("--idle-timeout", type=float, default=0.0, help="Exit after N seconds of inactivity (0 disables)")
    parser.add_argument("--login-host", default=None, help="SSH login host shown in forwarding hints")
    parser.add_argument("--json-startup", action="store_true", help="Print GRATICULE_READY JSON line on startup")
    parser.add_argument("--slurm-partition", default=None, help="Slurm partition for large-dataset compute offloading")
    parser.add_argument("--slurm-threshold-gb", type=float, default=None, help="File-size threshold in GiB for Slurm offloading (default: 1.0, 0 disables)")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    if raw and raw[0] == "serve":
        return run_serve_cli(raw[1:])

    args = build_parser().parse_args(raw)
    frontend = _choose_frontend(args)
    spec = parse_targets(args.target, root_override=args.root)

    try:
        if spec.kind == "url":
            if frontend == "gui":
                handoff = write_gui_handoff(
                    base_url=spec.base_url,
                    token=spec.token,
                    label=urlparse(spec.base_url).netloc,
                    root_dir="",
                    initial_files=[],
                    is_remote=True,
                )
                open_in_gui(handoff)
                return 0
            if frontend == "web":
                webbrowser.open(spec.web_url)
                return 0
            print(f"Server URL: {spec.web_url}")
            return 0

        if spec.kind == "ssh":
            return _run_ssh_session(spec, args, frontend)

        return _run_local_server(spec, args, frontend)
    except Exception as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
