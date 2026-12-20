import json
import os
from unittest import mock

from graticule.backend.process_runner import ProcessRunner
from graticule.backend.slurm_executor import SlurmExecutor
from graticule.cli import compute_backend_hash


def test_slurm_should_offload_rules(tmp_path):
    small = tmp_path / "small.nc"
    small.write_bytes(b"x" * 1024)

    big = tmp_path / "big.nc"
    with open(big, "wb") as f:
        f.truncate(2 * 1024 * 1024)  # 2 MiB sparse file

    # threshold_gb=0.001 (~1 MiB)
    executor = SlurmExecutor(enabled=True, partition="compute", threshold_gb=0.001)
    with mock.patch("graticule.backend.slurm_executor._discover_slurm_tool", return_value="/usr/bin/srun"):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("SLURM_JOB_ID", None)
            assert executor.should_offload(str(small)) is False
            assert executor.should_offload(str(big)) is True
            assert executor.should_offload(str(tmp_path / "missing.nc")) is False

        # Already inside a Slurm allocation -> do not recursively offload
        with mock.patch.dict(os.environ, {"SLURM_JOB_ID": "12345"}, clear=False):
            assert executor.should_offload(str(big)) is False

    # Disabled or threshold_gb == 0 -> never offload
    disabled = SlurmExecutor(enabled=False, threshold_gb=0.001)
    assert disabled.should_offload(str(big)) is False

    zero_thresh = SlurmExecutor(enabled=True, threshold_gb=0.0)
    assert zero_thresh.should_offload(str(big)) is False

    # Missing srun -> never offload
    no_srun = SlurmExecutor(enabled=True, threshold_gb=0.001)
    with mock.patch("graticule.backend.slurm_executor._discover_slurm_tool", return_value=None):
        assert no_srun.should_offload(str(big)) is False
        assert no_srun.available is False


def test_slurm_execute_render_cleans_job_dir(tmp_path):
    shared_root = tmp_path / "shared_jobs"
    output_path = tmp_path / "out.png"
    executor = SlurmExecutor(enabled=True, partition="compute", threshold_gb=0.001, cpus=2)
    captured = {}

    def _fake_run(cmd, env=None, timeout=300.0):
        captured["cmd"] = list(cmd)
        # Write worker output and result metadata at paths passed to slurm_worker
        spec_path = cmd[-2]
        result_path = cmd[-1]
        spec = json.loads(open(spec_path, encoding="utf-8").read())
        worker_out = spec["output_path"]
        with open(worker_out, "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\nFAKE")
        with open(worker_out + ".map.json", "w", encoding="utf-8") as f:
            f.write("{}")
        with open(result_path, "w", encoding="utf-8") as f:
            json.dump({"image_path": worker_out, "resolved_config": spec["config"]}, f)
        return mock.Mock(returncode=0, stdout="", stderr="")

    runner = mock.Mock(spec=ProcessRunner)
    runner.run.side_effect = _fake_run

    with mock.patch("graticule.backend.slurm_executor._discover_slurm_tool", return_value="/usr/bin/srun"):
        with mock.patch.dict(os.environ, {"GRATICULE_SHARED_TMP": str(shared_root)}, clear=False):
            payload, out = executor.execute_render(
                runner,
                config_dict={"source_path": "demo.nc"},
                output_path=str(output_path),
                is_export=False,
                include_hover=False,
                canvas_pixels=None,
                gmt_bin="gmt",
                python_bin="/usr/bin/python3",
                backend_root=str(tmp_path),
            )

    assert out == str(output_path)
    assert payload["executed_on"] == "slurm"
    assert payload["image_path"] == str(output_path)
    assert "--partition=compute" in captured["cmd"]
    assert output_path.read_bytes().startswith(b"\x89PNG\r\n\x1a\n")
    assert (tmp_path / "out.png.map.json").is_file()
    # Job directory cleaned up after completion
    assert list(shared_root.iterdir()) == []


def test_compute_backend_hash_determinism_and_sensitivity(tmp_path):
    pkg = tmp_path / "graticule"
    sub = pkg / "backend"
    sub.mkdir(parents=True)
    (pkg / "__init__.py").write_text("# init\n", encoding="utf-8")
    (sub / "mod.py").write_text("VALUE = 1\n", encoding="utf-8")

    h1 = compute_backend_hash(str(tmp_path))
    h2 = compute_backend_hash(str(tmp_path))
    assert h1 == h2 and len(h1) == 64

    # Ignored files (__pycache__, .pyc, .DS_Store) must not alter hash
    pycache = pkg / "__pycache__"
    pycache.mkdir()
    (pycache / "mod.cpython-311.pyc").write_bytes(b"bytecode")
    (pkg / ".DS_Store").write_bytes(b"meta")
    (pkg / "stray.pyc").write_bytes(b"pyc")
    assert compute_backend_hash(str(tmp_path)) == h1

    # Editing source changes hash
    (sub / "mod.py").write_text("VALUE = 2\n", encoding="utf-8")
    h3 = compute_backend_hash(str(tmp_path))
    assert h3 != h1
