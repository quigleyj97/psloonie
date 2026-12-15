# psloonie

VHDL for the ULX3S (Lattice ECP5). Simulated with GHDL and cocotb, and built
with FuseSoC, GHDL, yosys, nextpnr-ecp5 and ecppack.

## Prerequisites

- [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build) with its `bin/` on `PATH`
  (ghdl, yosys, nextpnr-ecp5, ecppack, openFPGALoader)
- [mise](https://mise.jdx.dev/)

```sh
mise trust && mise install   # Python 3.12 and the .venv
mise run setup               # FuseSoC, cocotb, pytest into .venv
```

## Tasks

| Task               | What it does                                        |
| ------------------ | --------------------------------------------------- |
| `mise run test`    | Run the cocotb testbenches in GHDL (pytest)         |
| `mise run build`   | Build the ULX3S bitstream with FuseSoC              |
| `mise run program` | Load the bitstream into the FPGA (lost at power-off) |
| `mise run flash`   | Write the bitstream to SPI flash                    |
| `mise run clean`   | Delete `build/`                                     |

The `ulx3s` target in [psloonie.core](psloonie.core) assumes an LFE5U-85F.
Change `--85k` there if your board has a 12F, 25F or 45F.

## Layout

- `rtl/`: synthesizable VHDL
- `targets/ulx3s/`: board toplevel and pin constraints
- `tests/`: cocotb testbenches (`*_tb.py`) and their pytest entry points (`test_*.py`)
- `scripts/ghdl_synth.py`: FuseSoC generator that synthesizes the VHDL into a
  yosys netlist, used instead of edalize's yosys step (its docstring says why)

[psloonie.core](psloonie.core) is the only list of source files: the tests read
their sources from its filesets.
