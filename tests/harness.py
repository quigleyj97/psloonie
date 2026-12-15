"""Build and run cocotb testbenches against filesets declared in psloonie.core."""

from __future__ import annotations

from collections.abc import Mapping
from pathlib import Path

import yaml
from cocotb_tools.runner import get_runner

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "psloonie.core"
VHDL_STD = ["--std=08"]


def fileset_sources(*filesets: str) -> list[Path]:
    """Return the files of the named filesets, so the core stays the only source list."""
    declared = yaml.safe_load(CORE.read_text())["filesets"]
    # Entries are either "path" or {"path": {per-file options}}.
    return [
        ROOT / (entry if isinstance(entry, str) else next(iter(entry)))
        for name in filesets
        for entry in declared[name]["files"]
    ]


def run_cocotb(
    *,
    toplevel: str,
    test_module: str,
    filesets: list[str],
    parameters: Mapping[str, object] | None = None,
    extra_env: Mapping[str, str] | None = None,
) -> None:
    """Build `toplevel` from `filesets` with GHDL and run the cocotb tests in `test_module`."""
    build_dir = ROOT / "build" / "sim" / toplevel
    params = dict(parameters or {})

    runner = get_runner("ghdl")
    runner.build(
        sources=fileset_sources(*filesets),
        hdl_toplevel=toplevel,
        build_dir=build_dir,
        build_args=VHDL_STD,
        parameters=params,
        always=True,
    )
    runner.test(
        hdl_toplevel=toplevel,
        hdl_toplevel_lang="vhdl",
        test_module=test_module,
        # GHDL's LLVM/GCC backends leave the elaborated binary in build_dir and
        # `ghdl -r` runs from test_dir, so the two must match.
        test_dir=build_dir,
        build_dir=build_dir,
        test_args=VHDL_STD,
        parameters=params,
        extra_env=dict(extra_env or {}),
    )
