"""Persistent NDJSON JSON-RPC transport for the native macOS SwiftUI frontend."""

import sys

# Protect the RPC stdout channel from stray prints inside third-party libraries.
_RPC_OUT = sys.stdout
sys.stdout = sys.stderr

import json
import os
import shutil
import signal
import threading
import traceback
from typing import Any, Dict

from .service import (
    DATASET_CACHE_LIMIT,
    HOVER_GRID_SIZE,
    PREVIEW_CACHE_LIMIT,
    SERVER_VERSION,
    GraticuleService,
    _cleanup_stale_temp_dirs,
    _plot_config_from_dict,
    _plot_config_to_dict,
    _to_json_safe,
)

__all__ = [
    "DATASET_CACHE_LIMIT",
    "HOVER_GRID_SIZE",
    "PREVIEW_CACHE_LIMIT",
    "SERVER_VERSION",
    "RPCServer",
    "_cleanup_stale_temp_dirs",
    "_plot_config_from_dict",
    "_plot_config_to_dict",
    "_to_json_safe",
    "main",
]


class RPCServer(GraticuleService):
    """Line-delimited JSON-RPC transport wrapping GraticuleService."""

    def __init__(self, out_stream=None):
        super().__init__()
        self._out = out_stream or _RPC_OUT
        self._write_lock = threading.Lock()

    def _write_response(self, payload: Dict[str, Any]) -> None:
        line = json.dumps(payload, ensure_ascii=False, allow_nan=False) + "\n"
        with self._write_lock:
            self._out.write(line)
            self._out.flush()

    def _run_and_reply(self, req_id: Any, method: str, params: Dict[str, Any]) -> None:
        try:
            result = self.dispatch(method, params)
            self._write_response({"id": req_id, "ok": True, "result": result})
        except Exception as exc:
            self._write_response({
                "id": req_id,
                "ok": False,
                "error": str(exc) or traceback.format_exc(limit=3),
            })

    def serve(self, in_stream=None) -> int:
        stream = in_stream or sys.stdin
        try:
            for raw_line in stream:
                if self._stop_event.is_set():
                    break
                line = raw_line.strip()
                if not line:
                    continue
                req_id = None
                try:
                    req = json.loads(line)
                    req_id = req.get("id")
                    method = str(req.get("method") or "")
                    params = req.get("params") or {}
                    if not isinstance(params, dict):
                        raise ValueError("RPC params must be a JSON object.")
                except Exception as exc:
                    self._write_response({"id": req_id, "ok": False, "error": f"Invalid request: {exc}"})
                    continue

                if method == "shutdown":
                    self._stop_event.set()
                    self._write_response({"id": req_id, "ok": True, "result": {"status": "shutting_down"}})
                    break

                if method in self.HEAVY_METHODS:
                    pool = self._heavy_pool
                elif method in self.FAST_METHODS:
                    pool = self._fast_pool
                else:
                    self._write_response({"id": req_id, "ok": False, "error": f"Unknown RPC method: {method}"})
                    continue

                fut = pool.submit(self._run_and_reply, req_id, method, params)
                with self._state_lock:
                    self._pending_futures.add(fut)
                fut.add_done_callback(self._discard_future)
        finally:
            self.close()
        return 0

    def _discard_future(self, fut) -> None:
        with self._state_lock:
            self._pending_futures.discard(fut)


def main() -> int:
    server = RPCServer()

    def _fast_sigterm_exit(_signum, _frame):
        try:
            shutil.rmtree(server._temp_owner.name, ignore_errors=True)
        except Exception:
            pass
        os._exit(0)

    try:
        signal.signal(signal.SIGTERM, _fast_sigterm_exit)
    except Exception:
        pass
    return server.serve()


if __name__ == "__main__":
    sys.exit(main())
