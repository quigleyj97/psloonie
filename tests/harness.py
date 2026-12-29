"""Build and run testbenches against filesets declared in psloonie.core."""

from __future__ import annotations

import fcntl
import subprocess
from collections.abc import Mapping, Sequence
from pathlib import Path

from cocotb_tools.runner import get_runner
from ghdl_synth import fileset_files

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT / "psloonie.core"
VHDL_STD = ["--std=08"]


def fileset_sources(*filesets: str) -> list[Path]:
    """Return the files of the named filesets and the cores they depend on.

    This keeps the .core files the only source lists.
    """
    return [path for _library, path in fileset_files(CORE, list(filesets))]


def run_cocotb(
    *,
    toplevel: str,
    test_module: str,
    filesets: list[str],
    extra_sources: Sequence[Path] = (),
    build_name: str | None = None,
    parameters: Mapping[str, object] | None = None,
    extra_env: Mapping[str, str] | None = None,
) -> None:
    """Build `toplevel` with GHDL and run `test_module` with cocotb.

    `extra_sources` adds simulation-only VHDL files after `filesets`.

    `build_name` defaults to `toplevel`. Tests with different `parameters` need
    different ones, so that they can run at the same time.
    """
    build_dir = ROOT / "build" / "sim" / (build_name or toplevel)
    params = dict(parameters or {})

    runner = get_runner("ghdl")
    runner.build(
        sources=[*fileset_sources(*filesets), *extra_sources],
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


def translate_vhdl(
    entity: str,
    filesets: list[str],
    build_dir: Path,
    generics: Mapping[str, object] | None = None,
) -> Path:
    """Translate `entity` from `filesets` to Verilog with GHDL, as for synthesis."""
    ghdl_args = [*VHDL_STD, f"--workdir={build_dir}", f"-P{build_dir}"]
    for library, path in fileset_files(CORE, filesets):
        subprocess.run(["ghdl", "-a", *ghdl_args, f"--work={library}", path], check=True)
    translated = build_dir / f"{entity}.v"
    values = [f"-g{name}={value}" for name, value in (generics or {}).items()]
    with translated.open("w") as out:
        subprocess.run(["ghdl", "--synth", *ghdl_args, *values, "--out=verilog", entity], stdout=out, check=True)
    return translated


def run_verilog(
    *,
    toplevel: str,
    filesets: list[str],
    entities: list[str],
    verilog_sources: list[Path],
    generics: Mapping[str, Mapping[str, object]] | None = None,
    build_name: str | None = None,
    run_dir: Path | None = None,
    plusargs: Sequence[str] = (),
    timeout: float = 120,
) -> None:
    """Run a self-checking (System)Verilog bench on VHDL `entities`, without cocotb.

    The bench must end with $finish if it passes and $fatal if it doesn't.

    `generics` gives values to the generics of an entity: {entity: {name: value}}.

    `build_name` defaults to `toplevel`.

    A bench that reads or writes files does so in `run_dir`, by default the
    current directory.
    """
    build_dir = ROOT / "build" / "sim" / (build_name or toplevel)
    build_dir.mkdir(parents=True, exist_ok=True)
    with (build_dir / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # Released when the file is closed
        translated = [
            translate_vhdl(entity, filesets, build_dir, (generics or {}).get(entity)) for entity in entities
        ]
        binary = build_dir / f"{toplevel}.vvp"
        subprocess.run(
            ["iverilog", "-g2012", "-s", toplevel, "-o", binary, *translated, *verilog_sources],
            check=True,
        )
        subprocess.run(["vvp", "-n", binary, *plusargs], cwd=run_dir, check=True, timeout=timeout)


def build_verilator(
    *,
    toplevel: str,
    filesets: list[str],
    entities: list[str],
    verilog_sources: list[Path],
    generics: Mapping[str, Mapping[str, object]] | None = None,
) -> Path:
    """Build a self-checking bench like `run_verilog` does, for what is too slow in Icarus.

    Return the executable, which takes plusargs.
    """
    build_dir = ROOT / "build" / "sim" / toplevel
    build_dir.mkdir(parents=True, exist_ok=True)
    with (build_dir / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # Released when the file is closed
        translated = [
            translate_vhdl(entity, filesets, build_dir, (generics or {}).get(entity)) for entity in entities
        ]
        subprocess.run(
            [
                "verilator", "--binary", "-j", "0", "-O3", "-Wno-fatal", "-Wno-lint",
                "--top-module", toplevel, "--Mdir", build_dir / "obj_dir", *translated, *verilog_sources,
            ],
            check=True,
        )
    return build_dir / "obj_dir" / f"V{toplevel}"


def run_cocotb_mixed(
    *,
    toplevel: str,
    test_module: str,
    filesets: list[str],
    entity: str,
    verilog_sources: list[Path],
    build_name: str,
    parameters: Mapping[str, object] | None = None,
    extra_env: Mapping[str, str] | None = None,
) -> None:
    """Run cocotb tests on a (System)Verilog `toplevel` that instantiates a VHDL `entity`.

    GHDL can't simulate Verilog, so it translates `entity` from `filesets` to
    Verilog, as it does for synthesis, and Icarus runs that with `verilog_sources`.

    Tests with different `parameters` need different `build_name`s, so that they
    can run at the same time. Runs that share one take turns.
    """
    build_dir = ROOT / "build" / "sim" / build_name
    build_dir.mkdir(parents=True, exist_ok=True)
    with (build_dir / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # Released when the file is closed
        translated = translate_vhdl(entity, filesets, build_dir)

        runner = get_runner("icarus")
        runner.build(
            sources=[translated, *verilog_sources],
            hdl_toplevel=toplevel,
            build_dir=build_dir,
            parameters=dict(parameters or {}),
            timescale=("1ns", "1ps"),
            always=True,
        )
        runner.test(
            hdl_toplevel=toplevel,
            hdl_toplevel_lang="verilog",
            test_module=test_module,
            test_dir=build_dir,
            build_dir=build_dir,
            extra_env=dict(extra_env or {}),
        )
