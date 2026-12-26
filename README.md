# psloonie

[![Tests](https://github.com/quigleyj97/psloonie/actions/workflows/tests.yml/badge.svg)](https://github.com/quigleyj97/psloonie/actions/workflows/tests.yml)
[![ULX3S synthesis](https://github.com/quigleyj97/psloonie/actions/workflows/ulx3s.yml/badge.svg)](https://github.com/quigleyj97/psloonie/actions/workflows/ulx3s.yml)

VHDL for the ULX3S (Lattice ECP5). Simulated with GHDL and cocotb, and built
with FuseSoC, GHDL, yosys, nextpnr-ecp5 and ecppack.

## Prerequisites

- [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) with its `bin/` on `PATH`
  (ghdl, iverilog, yosys, nextpnr-ecp5, ecppack, openFPGALoader)
- [mise](https://mise.jdx.dev/), which provides Python 3.12

```sh
mise trust && mise install   # Python 3.12 and the .venv
make setup                   # FuseSoC, cocotb, pytest into .venv
```

Optionally, you can use [`mise`](https://mise.jdx.dev/getting-started.html) to
manage your Python toolchain, but this is not required. All you need is a Python
>3.12. By default, the makefile runs `python3.12`, but you can customize this
with the `PYTHON` env var.


## Tasks


- `setup` - Install dependencies and setup a virtual environment
- `test` - Run cocotb tests with pytest
- `synth-ulx3s` - Synthesize a bitstream for the ULX3S
- `flash-ulx3s` - Load the bitstream onto the ULX3S
- `clean` - Delete build artifacts

## Layout

- `psloonie.core`: the main FuseSoC core
- `rtl/`: synthesizable VHDL
- `subcores/*/`: Subblocks that `psloonie` depends on
- `targets/*/`: board toplevel and pin constraints
- `tests/`: cocotb testbenches (`*_tb.py`) and their pytest entry points (`test_*.py`)
- `scripts/ghdl_synth.py`: FuseSoC generator that synthesizes the VHDL into a
  yosys netlist, used instead of edalize's yosys step (its docstring says why)
