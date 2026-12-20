"""Standalone compute-node worker invoked by SlurmExecutor via srun."""

import json
import os
from pathlib import Path
import sys

from .gmt_engine import GMTEngine
from .service import GraticuleService


def main(argv=None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) != 2:
        print("Usage: python -m graticule.backend.slurm_worker <spec.json> <result.json>", file=sys.stderr)
        return 2

    spec_path, result_path = args
    spec = json.loads(Path(spec_path).read_text(encoding="utf-8"))
    service = GraticuleService()
    try:
        gmt_bin = spec.get("gmt_bin")
        service._engine = GMTEngine(gmt_bin=gmt_bin, enable_slurm=False)
        result = service._handle_render({
            "config": spec["config"],
            "output_path": spec["output_path"],
            "is_export": bool(spec.get("is_export", False)),
            "include_hover": bool(spec.get("include_hover", True)),
            "canvas_pixels": spec.get("canvas_pixels"),
        })
        result["executed_on"] = "slurm"
        tmp_result = result_path + ".tmp"
        Path(tmp_result).write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp_result, result_path)
        return 0
    finally:
        service.close(fast=True)


if __name__ == "__main__":
    sys.exit(main())
