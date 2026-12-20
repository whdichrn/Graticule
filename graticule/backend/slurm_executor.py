"""Optional Slurm compute-node offloading for large datasets (>1 GiB by default)."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import uuid
from typing import Any, Dict, Optional, Tuple

from .process_runner import ProcessRunner


DEFAULT_THRESHOLD_GB = 1.0


def _discover_slurm_tool(name: str) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    try:
        res = subprocess.run(
            ["bash", "-lc", f"command -v {name} 2>/dev/null"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode == 0:
            candidate = res.stdout.strip().splitlines()[-1].strip()
            if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return candidate
    except Exception:
        pass
    return None


def _discover_default_partition(sinfo_bin: Optional[str]) -> Optional[str]:
    if not sinfo_bin:
        return None
    try:
        res = subprocess.run(
            [sinfo_bin, "-h", "-o", "%P"],
            capture_output=True,
            text=True,
            timeout=5,
        )
        if res.returncode != 0:
            return None
        for raw in res.stdout.splitlines():
            part = raw.strip()
            if part.endswith("*"):
                return part[:-1]
    except Exception:
        pass
    return None


def _parse_threshold_gb(raw: Optional[str]) -> float:
    if raw is None or not str(raw).strip():
        return DEFAULT_THRESHOLD_GB
    try:
        return max(0.0, float(str(raw).strip()))
    except ValueError:
        return DEFAULT_THRESHOLD_GB


class SlurmExecutor:
    """Offloads render jobs for large datasets to Slurm via srun when available."""

    def __init__(
        self,
        *,
        enabled: bool = True,
        partition: Optional[str] = None,
        threshold_gb: Optional[float] = None,
        cpus: int = 2,
    ) -> None:
        self.enabled = bool(enabled)
        self.cpus = max(1, int(cpus))
        self._explicit_partition = (
            partition if partition is not None else os.environ.get("GRATICULE_SLURM_PARTITION", "")
        ).strip()
        self.threshold_gb = (
            max(0.0, float(threshold_gb))
            if threshold_gb is not None
            else _parse_threshold_gb(os.environ.get("GRATICULE_SLURM_THRESHOLD_GB"))
        )
        self._probed = False
        self._srun_bin: Optional[str] = None
        self._partition: Optional[str] = self._explicit_partition or None

    def _ensure_probed(self) -> None:
        if self._probed:
            return
        self._probed = True
        if not self.enabled:
            return
        self._srun_bin = _discover_slurm_tool("srun")
        if self._srun_bin and not self._partition:
            sinfo_bin = _discover_slurm_tool("sinfo")
            self._partition = _discover_default_partition(sinfo_bin)

    @property
    def available(self) -> bool:
        self._ensure_probed()
        return bool(self._srun_bin) and not os.environ.get("SLURM_JOB_ID")

    @property
    def partition(self) -> Optional[str]:
        self._ensure_probed()
        return self._partition

    @property
    def threshold_bytes(self) -> int:
        return int(self.threshold_gb * (1024 ** 3))

    def should_offload(self, source_path: str) -> bool:
        if not self.enabled or self.threshold_gb <= 0.0:
            return False
        if os.environ.get("SLURM_JOB_ID"):
            return False
        if not source_path or not os.path.isfile(source_path):
            return False
        try:
            size_bytes = os.path.getsize(source_path)
        except OSError:
            return False
        if size_bytes < self.threshold_bytes:
            return False
        self._ensure_probed()
        return bool(self._srun_bin)

    def _shared_job_root(self) -> Path:
        override = os.environ.get("GRATICULE_SHARED_TMP", "").strip()
        if override:
            return Path(override)
        return Path.home() / ".cache" / "graticule-jobs"

    def execute_render(
        self,
        runner: ProcessRunner,
        *,
        config_dict: Dict[str, Any],
        output_path: str,
        is_export: bool,
        include_hover: bool,
        canvas_pixels: Optional[list],
        gmt_bin: str,
        python_bin: str,
        backend_root: str,
        timeout: float = 300.0,
    ) -> Tuple[Dict[str, Any], str]:
        self._ensure_probed()
        if not self._srun_bin:
            raise RuntimeError("Slurm srun executable is not available.")

        job_dir = self._shared_job_root() / f"job_{uuid.uuid4().hex}"
        job_dir.mkdir(parents=True, exist_ok=True)
        try:
            ext = Path(output_path).suffix or ".png"
            worker_out = str(job_dir / f"output{ext}")
            spec_path = str(job_dir / "spec.json")
            result_path = str(job_dir / "result.json")

            spec = {
                "config": config_dict,
                "output_path": worker_out,
                "is_export": bool(is_export),
                "include_hover": bool(include_hover),
                "canvas_pixels": canvas_pixels,
                "gmt_bin": gmt_bin,
            }
            Path(spec_path).write_text(json.dumps(spec, ensure_ascii=False), encoding="utf-8")

            cmd = [
                self._srun_bin,
                "--ntasks=1",
                f"--cpus-per-task={self.cpus}",
                "--job-name=graticule",
                "--kill-on-bad-exit=1",
            ]
            if self._partition:
                cmd.append(f"--partition={self._partition}")
            cmd.extend([
                "env",
                f"PYTHONPATH={backend_root}",
                python_bin,
                "-B",
                "-m",
                "graticule.backend.slurm_worker",
                spec_path,
                result_path,
            ])

            env = os.environ.copy()
            srun_dir = os.path.dirname(self._srun_bin)
            if srun_dir not in env.get("PATH", "").split(os.pathsep):
                env["PATH"] = srun_dir + os.pathsep + env.get("PATH", "")

            res = runner.run(cmd, env=env, timeout=timeout)
            if res.returncode != 0:
                detail = (res.stderr or res.stdout).strip()[-4000:]
                raise RuntimeError(f"Slurm render job failed (exit {res.returncode}):\n{detail}")
            if not os.path.isfile(result_path):
                raise RuntimeError("Slurm worker completed without producing result metadata.")

            payload = json.loads(Path(result_path).read_text(encoding="utf-8"))
            if not os.path.isfile(worker_out):
                raise RuntimeError("Slurm worker completed without producing output image.")
            shutil.copyfile(worker_out, output_path)
            worker_map_json = worker_out + ".map.json"
            if os.path.isfile(worker_map_json):
                shutil.copyfile(worker_map_json, output_path + ".map.json")
            payload["image_path"] = output_path
            payload["executed_on"] = "slurm"
            return payload, output_path
        finally:
            shutil.rmtree(job_dir, ignore_errors=True)
