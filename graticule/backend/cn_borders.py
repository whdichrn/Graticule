"""GMT-China CN-border dataset discovery, archive installation, and download."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from typing import Any, Dict, List, Optional
import urllib.request
import zipfile


from .. import __version__

DEFAULT_CN_BORDER_DIR = os.path.expanduser("~/.gmt/china-geospatial-data")
CN_BORDER_USER_AGENT = f"Graticule/{__version__}"


def find_cn_border_file(variant: str = "l1", explicit_dir: str = "") -> Optional[str]:
    """Locate GMT-China CN-border-L1.gmt or CN-border-La.gmt across standard directories."""
    filename = "CN-border-La.gmt" if variant.lower() == "la" else "CN-border-L1.gmt"
    candidates: List[str] = []
    if explicit_dir:
        exp = os.path.expanduser(explicit_dir.strip())
        candidates.extend([exp, os.path.join(exp, "CN-border")])
    env_dir = os.environ.get("GMT_CN_BORDER_DIR", "").strip()
    if env_dir:
        exp_env = os.path.expanduser(env_dir)
        candidates.extend([exp_env, os.path.join(exp_env, "CN-border")])

    candidates.append(DEFAULT_CN_BORDER_DIR)
    if os.path.isdir(DEFAULT_CN_BORDER_DIR):
        try:
            for entry in sorted(os.listdir(DEFAULT_CN_BORDER_DIR)):
                sub = os.path.join(DEFAULT_CN_BORDER_DIR, entry)
                if os.path.isdir(sub):
                    candidates.append(sub)
        except OSError:
            pass

    for gmt_sub in ("~/.gmt/server", "~/.gmt/cache", "~/.gmt/userdir"):
        candidates.append(os.path.expanduser(gmt_sub))

    gmt_datadir = os.environ.get("GMT_DATADIR", "")
    for item in gmt_datadir.split(os.pathsep):
        if item.strip():
            candidates.append(os.path.expanduser(item.strip()))

    candidates.append(str(Path(__file__).resolve().parents[1] / "resources" / "cn-border"))

    for directory in candidates:
        probe = os.path.join(directory, filename)
        if os.path.isfile(probe) and os.access(probe, os.R_OK):
            return os.path.abspath(probe)
    return None


def cn_border_status(explicit_dir: str = "") -> Dict[str, Any]:
    l1 = find_cn_border_file("l1", explicit_dir)
    la = find_cn_border_file("la", explicit_dir)
    return {
        "installed": bool(l1 or la),
        "l1_path": l1,
        "la_path": la,
        "default_dir": DEFAULT_CN_BORDER_DIR,
    }


def install_cn_border_from_zip(zip_path: str, dest_dir: Optional[str] = None) -> Dict[str, Any]:
    """Extract CN-border .gmt files from a local GMT-China archive into ``dest_dir``."""
    archive_path = os.path.abspath(os.path.expanduser(zip_path))
    if not os.path.isfile(archive_path):
        raise FileNotFoundError(f"CN-border archive not found: {archive_path}")

    target_dir = os.path.abspath(os.path.expanduser(dest_dir or DEFAULT_CN_BORDER_DIR))
    os.makedirs(target_dir, exist_ok=True)

    extracted = 0
    with zipfile.ZipFile(archive_path, "r") as zf:
        for member in zf.infolist():
            if member.is_dir():
                continue
            base = os.path.basename(member.filename.replace("\\", "/"))
            if not base or not base.endswith(".gmt"):
                continue
            if base.startswith("CN-border") or base.startswith("ten-dash-line"):
                dest_file = os.path.join(target_dir, base)
                with zf.open(member, "r") as src, open(dest_file, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                extracted += 1

    status = cn_border_status(target_dir)
    if extracted == 0 or not status["installed"]:
        raise RuntimeError("Archive did not contain CN-border-L1.gmt or CN-border-La.gmt.")
    return status


def download_cn_border_dataset(dest_dir: Optional[str] = None) -> Dict[str, Any]:
    """Download GMT-China china-geospatial-data-UTF8.zip and extract CN-border files."""
    target_dir = os.path.abspath(os.path.expanduser(dest_dir or DEFAULT_CN_BORDER_DIR))
    os.makedirs(target_dir, exist_ok=True)

    zip_url = "https://github.com/gmt-china/china-geospatial-data/releases/latest/download/china-geospatial-data-UTF8.zip"
    headers = {"User-Agent": CN_BORDER_USER_AGENT}

    with tempfile.NamedTemporaryFile(suffix=".zip", delete=False) as tmp_zip:
        tmp_path = tmp_zip.name
    try:
        downloaded = False
        curl_bin = "/usr/bin/curl" if os.path.isfile("/usr/bin/curl") else shutil.which("curl")
        if curl_bin:
            proc = subprocess.run(
                [curl_bin, "-fsSL", "--connect-timeout", "20", "--max-time", "120", "-o", tmp_path, zip_url],
                capture_output=True,
                text=True,
            )
            downloaded = proc.returncode == 0 and os.path.isfile(tmp_path) and os.path.getsize(tmp_path) > 0

        if not downloaded:
            try:
                req = urllib.request.Request(
                    "https://api.github.com/repos/gmt-china/china-geospatial-data/releases/latest",
                    headers=headers,
                )
                with urllib.request.urlopen(req, timeout=20) as resp:
                    release = json.loads(resp.read().decode("utf-8"))
                for asset in release.get("assets", []):
                    name = str(asset.get("name", ""))
                    if name.endswith("UTF8.zip") and asset.get("browser_download_url"):
                        zip_url = str(asset["browser_download_url"])
                        break
            except Exception:
                pass

            req = urllib.request.Request(zip_url, headers=headers)
            with urllib.request.urlopen(req, timeout=60) as resp, open(tmp_path, "wb") as out_f:
                shutil.copyfileobj(resp, out_f)

        return install_cn_border_from_zip(tmp_path, target_dir)
    finally:
        try:
            os.unlink(tmp_path)
        except FileNotFoundError:
            pass
