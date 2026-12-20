import sys
import threading
import time
import urllib.request
import json

import pytest

from graticule.backend.process_runner import ProcessCancelledError, ProcessRunner
from graticule.web.server import GraticuleWebServer


def test_process_runner_terminate_all_kills_group():
    runner = ProcessRunner()
    errors = []

    def _run_sleep():
        try:
            runner.run([sys.executable, "-B", "-c", "import time; time.sleep(30)"], timeout=30)
        except Exception as exc:  # noqa: BLE001
            errors.append(exc)

    t = threading.Thread(target=_run_sleep, daemon=True)
    t.start()

    # Wait until subprocess is registered as active
    deadline = time.monotonic() + 3.0
    while runner.active_count() == 0 and time.monotonic() < deadline:
        time.sleep(0.02)
    assert runner.active_count() == 1

    t0 = time.monotonic()
    signaled = runner.terminate_all(grace_sec=0.2)
    assert signaled == 1

    t.join(timeout=2.0)
    elapsed = time.monotonic() - t0
    assert not t.is_alive()
    assert elapsed < 2.0
    assert len(errors) == 1
    assert isinstance(errors[0], ProcessCancelledError)

    # Subsequent run while aborted must fail immediately
    with pytest.raises(ProcessCancelledError):
        runner.run([sys.executable, "-B", "-c", "print('nope')"])

    # After reset, runner works again
    runner.reset()
    res = runner.run([sys.executable, "-B", "-c", "print('ok')"])
    assert res.returncode == 0
    assert res.stdout.strip() == "ok"


def test_web_server_shutdown_endpoint(tmp_path):
    server = GraticuleWebServer(host="127.0.0.1", port=0, root_dir=str(tmp_path))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.port}"
    req = urllib.request.Request(
        f"{base}/api/shutdown",
        data=b"{}",
        method="POST",
        headers={
            "X-Graticule-Token": server.token,
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        payload = json.loads(resp.read().decode("utf-8"))
        assert payload["ok"] is True
        assert payload["result"]["shutting_down"] is True

    thread.join(timeout=3.0)
    assert not thread.is_alive()
