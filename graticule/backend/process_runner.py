"""Managed subprocess runner with process-group cancellation support."""

import os
import signal
import subprocess
import threading
import time
from typing import Dict, Optional, Sequence, Set


class ProcessCancelledError(RuntimeError):
    """Raised when a running subprocess is aborted by shutdown/cancellation."""


def _kill_group(proc: subprocess.Popen, grace_sec: float = 0.5) -> None:
    """Send SIGTERM then SIGKILL to a subprocess's entire process group."""
    if proc.poll() is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
    except OSError:
        try:
            proc.terminate()
        except OSError:
            pass
        return

    try:
        os.killpg(pgid, signal.SIGTERM)
    except OSError:
        pass

    deadline = time.monotonic() + grace_sec
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return
        time.sleep(0.05)

    if proc.poll() is None:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass


class ProcessRunner:
    """Tracks active subprocess groups so shutdown can terminate them immediately."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._active: Set[subprocess.Popen] = set()
        self._aborted = False

    def reset(self) -> None:
        with self._lock:
            self._aborted = False

    def is_aborted(self) -> bool:
        with self._lock:
            return self._aborted

    def active_count(self) -> int:
        with self._lock:
            return len(self._active)

    def run(
        self,
        cmd: Sequence[str],
        *,
        input: Optional[str] = None,
        cwd: Optional[str] = None,
        env: Optional[Dict[str, str]] = None,
        timeout: float = 180.0,
        check: bool = False,
    ) -> subprocess.CompletedProcess:
        with self._lock:
            if self._aborted:
                raise ProcessCancelledError("Operation cancelled because backend is shutting down.")

        proc = subprocess.Popen(
            list(cmd),
            stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=cwd,
            env=env,
            text=True,
            start_new_session=True,
        )

        with self._lock:
            if self._aborted:
                _kill_group(proc)
                raise ProcessCancelledError("Operation cancelled because backend is shutting down.")
            self._active.add(proc)

        try:
            stdout, stderr = proc.communicate(input=input, timeout=timeout)
        except subprocess.TimeoutExpired:
            _kill_group(proc)
            try:
                proc.communicate(timeout=2.0)
            except Exception:
                pass
            raise
        finally:
            with self._lock:
                self._active.discard(proc)

        if self.is_aborted():
            raise ProcessCancelledError("Operation cancelled because backend is shutting down.")

        result = subprocess.CompletedProcess(
            args=list(cmd),
            returncode=proc.returncode,
            stdout=stdout,
            stderr=stderr,
        )
        if check and result.returncode != 0:
            raise subprocess.CalledProcessError(
                result.returncode,
                result.args,
                output=result.stdout,
                stderr=result.stderr,
            )
        return result

    def terminate_all(self, grace_sec: float = 0.5) -> int:
        """Abort and kill all active subprocess groups. Returns count signaled."""
        with self._lock:
            self._aborted = True
            procs = list(self._active)
        if not procs:
            return 0
        threads = [
            threading.Thread(target=_kill_group, args=(p, grace_sec), daemon=True)
            for p in procs
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join(timeout=grace_sec + 1.0)
        return len(procs)
