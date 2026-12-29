# psloonie

[![Tests](https://github.com/quigleyj97/psloonie/actions/workflows/tests.yml/badge.svg)](https://github.com/quigleyj97/psloonie/actions/workflows/tests.yml)
[![ULX3S synthesis](https://github.com/quigleyj97/psloonie/actions/workflows/ulx3s.yml/badge.svg)](https://github.com/quigleyj97/psloonie/actions/workflows/ulx3s.yml)

A PlayStation in VHDL for the ULX3S (Lattice ECP5). Simulated with GHDL and
cocotb, and built with FuseSoC, GHDL, yosys, nextpnr-ecp5 and ecppack.

## Prerequisites

- [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) with its `bin/` on `PATH`
  (ghdl, iverilog, verilator, yosys, nextpnr-ecp5, ecppack, openFPGALoader)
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
- `libraries` - Clone the cores that `fusesoc.conf` names, such as the CPU
- `test` - Run all tests with pytest. Set `BIOS` to an SCPH-1001 image to boot that too
- `synth-ulx3s` - Build a bitstream for the ULX3S 85F
- `load-ulx3s` - Load the bitstream into the FPGA's volatile SRAM
- `flash-ulx3s` - Write the bitstream to the ULX3S's flash storage
- `clean` - Delete build artifacts

## The ULX3S bitstream

`targets/ulx3s/ulx3s.lpf` has the pins of board v3.1.x. On v3.0.x the ESP32 has
different ones, and must be held in reset for the microSD card to work.

## Layout

- `psloonie.core`: the main FuseSoC core
- `rtl/`: synthesizable VHDL
- `subcores/*/`: Subblocks that `psloonie` depends on
- `targets/*/`: board toplevel and pin constraints
- `tests/`: testbenches (`*_tb.py` for cocotb, `*_tb.sv`) and their pytest entry points
  (`test_*.py`). `test_psx.py` runs small programs on the whole console in
  Verilator, and `test_ulx3s.py` on the board's toplevel
- `scripts/ghdl_synth.py`: FuseSoC generator that synthesizes the VHDL into a
  yosys netlist, used instead of edalize's yosys step (its docstring says why)
