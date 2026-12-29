#!/usr/bin/env python3
"""FuseSoC generator: synthesize VHDL into a yosys JSON netlist.

The `ulx3s` target uses edalize's generic flow (nextpnr -> ecppack) and takes
its netlist from this generator rather than from edalize's yosys step, because:

- edalize's yosys step only reads Verilog, and runs its script through yosys'
  ``tcl`` command. OSS CAD Suite yosys is built without Tcl.
- The yosys GHDL plugin (``yosys -m ghdl``) in current OSS CAD Suite builds
  aborts on any design with a flip-flop (netlists.adb assertion).

So this runs ``ghdl --synth --out=verilog`` on the named filesets of the calling
core, then ``yosys synth_<arch>`` on the result, and writes a core that holds
the JSON netlist.

Filesets may depend on other cores, whose .core files must be next to the
calling core's, anywhere under its ``subcores/`` directory, or at the top of a
library that FuseSoC cloned into ``fusesoc_libraries/``.

Generator parameters:
    core:     core file, relative to the calling core's root (e.g. psloonie.core)
    filesets: filesets to synthesize, in dependency order
    top:      top-level entity
    arch:     yosys synth_<arch> target (default "ecp5")
    std:      VHDL standard passed to GHDL (default "08")
    generics: optional mapping of top-level generic -> value
    unshared: optional list of entities whose multipliers each get their own DSP
              block (ecp5 only). Otherwise yosys may use one for several states,
              with muxes in front of it.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import yaml


def find_core(root: Path, name: str) -> Path:
    """Return the .core file of `root`, its subcores or its libraries that declares `name`."""
    for pattern in ("*.core", "subcores/**/*.core", "fusesoc_libraries/*/*.core"):
        for path in root.glob(pattern):
            if yaml.safe_load(path.read_text())["name"] == name:
                return path
    raise LookupError(
        f"no .core file in {root}, its subcores or its fusesoc_libraries is named {name!r} "
        "(`make libraries` clones the libraries)"
    )


def fileset_files(
    core_file: Path,
    filesets: list[str],
    root: Path | None = None,
    included: set[str] | None = None,
) -> list[tuple[str, Path]]:
    """Return (library, path) for the filesets' files, dependencies first.

    Dependencies are looked up from `root`, by default the directory of `core_file`.
    """
    root = core_file.parent if root is None else root
    included = set() if included is None else included
    core = yaml.safe_load(core_file.read_text())
    files: list[tuple[str, Path]] = []
    for name in filesets:
        fileset = core["filesets"][name]
        for dependency in fileset.get("depend", []):
            if dependency in included:
                continue
            included.add(dependency)
            dependency_file = find_core(root, dependency)
            dependency_filesets = yaml.safe_load(dependency_file.read_text())["targets"]["default"]["filesets"]
            files.extend(fileset_files(dependency_file, dependency_filesets, root, included))
        library = fileset.get("logical_name", "work")
        for entry in fileset["files"]:
            # Entries are either "path" or {"path": {per-file options}}.
            path = entry if isinstance(entry, str) else next(iter(entry))
            files.append((library, core_file.parent / path))
    return files


def unshare_multipliers(entity: str) -> list[str]:
    """Return yosys commands that map the entity's multipliers to DSP blocks.

    synth_ecp5 cannot be told not to share multipliers, but does not see these.
    The mapping files and their settings are the ones it uses itself.
    """
    module = f"{entity}_Brtl"  # GHDL's name for the architecture rtl
    return [
        # Without this tidying the operands are too wide, and take several times
        # the DSP blocks.
        f"proc {module}",
        f"opt {module}",
        f"wreduce {module}",
        f"opt_clean {module}",
        # Fail if the module is not there, or has nothing to map.
        f"select -assert-min 1 {module}/t:$mul",
        (
            "techmap -map +/mul2dsp.v -D DSP_A_MAXWIDTH=18 -D DSP_B_MAXWIDTH=18 "
            f"-D DSP_A_MINWIDTH=2 -D DSP_B_MINWIDTH=2 -D DSP_NAME=$__MUL18X18 {module}"
        ),
        f"chtype -set $mul {module}/t:$__soft_mul",
        f"techmap -map +/lattice/dsp_map_18x18.v {module}",
    ]


def main() -> None:
    config = yaml.safe_load(Path(sys.argv[1]).read_text())
    files_root = Path(config["files_root"])
    params = config["parameters"]

    top: str = params["top"]
    arch: str = params.get("arch", "ecp5")
    std = str(params.get("std", "08"))
    generics = [f"-g{k}={v}" for k, v in params.get("generics", {}).items()]
    unshared: list[str] = params.get("unshared", [])
    if unshared and arch != "ecp5":
        raise ValueError(f"unshared does not support {arch}")
    sources = fileset_files(files_root / params["core"], params["filesets"])

    verilog = Path(f"{top}.v")
    netlist = Path(f"{top}.json")
    for library, path in sources:
        subprocess.run(["ghdl", "-a", f"--std={std}", f"--work={library}", str(path)], check=True)
    with verilog.open("w") as out:
        subprocess.run(
            # Assertions become $fatal, which yosys cannot read.
            ["ghdl", "--synth", f"--std={std}", "--no-formal", "--out=verilog", *generics, top],
            stdout=out,
            check=True,
        )
    commands = [f"read_verilog {verilog}"]
    if unshared:
        commands.append(f"hierarchy -top {top}")
        for entity in unshared:
            commands.extend(unshare_multipliers(entity))
    commands.append(f"synth_{arch} -top {top} -json {netlist}")
    subprocess.run(["yosys", "-q", "-l", "yosys.log", "-p", "; ".join(commands)], check=True)

    generated = {
        "name": config["vlnv"],
        "filesets": {"netlist": {"files": [str(netlist)], "file_type": "jsonNetlist"}},
        "targets": {"default": {"filesets": ["netlist"]}},
    }
    core_name = config["vlnv"].split(":")[2] or top
    Path(f"{core_name}.core").write_text("CAPI=2:\n" + yaml.safe_dump(generated, sort_keys=False))


if __name__ == "__main__":
    main()
