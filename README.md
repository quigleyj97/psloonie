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

## Setup

After running setup, you can generate a bitstream and program it to your board
with the board connected over USB:

```sh
make synth-ulx3s
make flash-ulx3s
```

This then makes the board ready for use. 

### Formatting

You'll also need to format a micro SD
card and image it with the BIOS, a memcard save, and an optional disc image to
boot. The prepare_card script can help with this. First, you'll need to format
the card for FAT32:

#### macOS

First, find the SD card with `diskutil list`. This will show all mounted volumes
on your device, and are numbered.

Then, image it for FAT32. This erases everything on the disk previously, so back
up any data on it like memory card saves. Replace `diskN` with your disk number
from above.

```sh
diskutil partitionDisk diskN MBR FAT32 PSX 0
```

#### Linux

First, find the card with `lsblk`. SD cards will usually have IDs like
`/dev/sd1`. You'll then want to unmount it:

```sh
sudo umount /dev/sd1
```

You'll then need to write an MBR and format it for FAT32:

```sh
printf 'label: dos\nstart=2048, type=c\n' | sudo sfdisk --wipe always /dev/sd1
sudo mkfs.vfat -F 32 -n PSX /dev/sd1
```

This erases everything on the disk, so back up any saved data.

### Imaging

After that, copy over the BIOS, disk image, and memory card.

```sh
cp SCPH1001.BIN /Volumes/PSX/BIOS.BIN # BIOS
cp saves.mcr    /Volumes/PSX/MEMCARD1.MCR # Memory card
cp GAME.BIN     /Volumes/PSX/DISC.BIN # Disc image
```

If you don't have a memory card image, you can generate a blank one with
`./scripts/blank_memcard.py`.

Note that the board expects the SD card to be fully defragmented. Changing files
later could introduce fragmentation, so you should re-format the SD card before
changing out the disk, BIOS, or memory card image.

You can then unmount the SD card and insert it on the ULX3S; after which the
board should boot. The first two onboard LEDs (LED0 and LED1) will show
diagnostic info if the board fails to boot:

| LED1, LED0 | Meaning |
| --- | --- |
| off, off | SDRAM fault |
| off, on | The card has no FAT32 partition |
| on, off | There is no valid `BIOS.BIN` |
| on, on | A file is fragmented |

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
