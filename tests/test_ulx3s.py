"""The ULX3S top level, with models of what is on the board around it.

The program is the BIOS, sent over the serial port or on the microSD card. It
uses each device that the top level connects, once.
"""

import random
import re
import struct
import subprocess
import zlib
from pathlib import Path

import pytest
from fat32 import Card
from harness import ROOT, build_verilator
from mips import S0, S1, SHELL, T0, T2
from test_psx import (
    BUFFER,
    CD,
    DMA_FROM_RAM,
    DMA_SLICES,
    DMA_TRIGGER,
    GP1,
    I_STAT,
    IRQ_SIO,
    READN,
    SETLOC,
    SETMODE,
    SIO_BAUD,
    SIO_CTRL,
    SIO_DATA,
    SIO_STAT,
    SPU_ADDR,
    SPU_ATTR,
    SPU_KEY_ON,
    Test,
    cd_command,
    cd_interrupt,
    cd_write,
    disc_image,
    fill,
    gpu_words,
    sio_exchange,
    sio_select,
)

HERE = Path(__file__).resolve().parent
ROM_BYTES = 8192

FIRE1, FIRE2, UP, DOWN, LEFT, RIGHT = (1 << n for n in range(6))
RED, GREEN, BLUE, WHITE = 0x0000F8, 0x00F800, 0xF80000, 0xF8F8F8


@pytest.fixture(scope="module")
def simulator():
    return build_verilator(
        toplevel="ulx3s_tb",
        filesets=["rtl", "console", "ulx3s_rtl"],
        entities=["ulx3s_top"],
        generics={"ulx3s_top": {"last_line": ROM_BYTES // 16 - 1}},
        verilog_sources=[
            HERE / "ecp5_model.sv",
            HERE / "sd_model.sv",
            ROOT / "subcores/sdram/tests/sdram_chip.sv",
            HERE / "ulx3s_tb.sv",
        ],
    )


def show_colors(p):
    # Away from the corner of VRAM, so that the display's position matters.
    x, y = 64, 16
    p.write(GP1, 0x0000_0000)
    p.write(GP1, 0x0300_0000)
    p.write(GP1, 0x0500_0000 | y << 10 | x)
    p.write(GP1, 0x0800_0001)
    gpu_words(p, fill(x, y, 160, 120, RED) + fill(x + 160, y, 160, 120, GREEN))
    gpu_words(p, fill(x, y + 120, 160, 120, BLUE) + fill(x + 160, y + 120, 160, 120, WHITE))


def play_left(p):
    p.to_ram(BUFFER, [0x7777_0700, 0x7777_7777, 0x7777_7777, 0x7777_7777], 0x1800)
    p.write(SPU_ADDR, 0x0400, 2)
    p.write(SPU_ATTR, 0xC020, 2)
    p.dma(4, BUFFER, 1 << 16 | 4, DMA_SLICES | DMA_FROM_RAM)
    p.write(0x1F80_1D80, 0x3FFF_3FFF)
    p.write(0x1F80_1C10, 0x0000_3FFF)
    p.write(0x1F80_1C14, 0x0400_1000)
    p.write(0x1F80_1C18, 0x0000_000F)
    p.write(SPU_KEY_ON, 1 << 1)


def read_pad(p):
    p.write(SIO_BAUD, 0x88, 2)
    p.write(I_STAT, 0)
    sio_select(p)
    for i, value in enumerate((0x01, 0x42, 0, 0, 0)):
        sio_exchange(p, value, f"pad {i}", last=i == 4)


def read_sector(p):
    cd_write(p, 1, 2, 0x1F)
    cd_command(p, SETLOC, 0x00, 0x02, 0x05)
    cd_interrupt(p, 3)
    cd_command(p, SETMODE, 0x80)
    cd_interrupt(p, 3)
    cd_command(p, READN)
    cd_interrupt(p, 3)
    cd_interrupt(p, 1)
    cd_write(p, 0, 3, 0x80)
    p.wait(CD, 0x40, 0x40, 1)
    p.dma(3, BUFFER, 1 << 16 | 512, DMA_TRIGGER)
    for i in (0, 1, 511):
        p.get(f"sector {i}", BUFFER + 4 * i)


def write_card(p, frame, data):
    """Send a write command to the memory card, and record the last reply."""
    check = frame >> 8 ^ frame & 0xFF
    for value in data:
        check ^= value
    message = bytes([0x81, ord("W"), 0, 0, frame >> 8, frame & 0xFF, *data, check, 0, 0])
    p.write(SIO_BAUD, 0x10, 2)
    p.write(I_STAT, 0)
    sio_select(p)
    p.li(S0, p.place(0x1C00, message))
    top = p.repeat(S1, len(message))
    p.load(T2, 0, S0, 1)
    p.li(T0, SIO_DATA)
    p.store(T2, 0, T0, 1)
    p.wait(SIO_STAT, 2, 2)
    p.read(SIO_DATA, 1)
    p.wait(I_STAT, IRQ_SIO, IRQ_SIO)
    p.write(SIO_CTRL, 0x1013, 2)
    p.write(I_STAT, ~IRQ_SIO & 0xFFFFFFFF)
    p.addiu(S0, S0, 1)
    p.again(S1, top)
    sio_exchange(p, 0, "card", last=True)


# With "card" the host sends nothing.
@pytest.mark.parametrize("letters", ("PSX!", "PSCD", "PSCF", "PSCS", "card"))
def test_ulx3s(simulator, tmp_path, letters):
    rng = random.Random(letters)
    sectors = [bytes([0, 0, 8, 0] * 2) + rng.randbytes(2328) for _ in range(8)]
    saves = bytearray(rng.randbytes(128 * 1024))
    saves[:128] = b"MC" + bytes(125) + bytes([ord("M") ^ ord("C")])
    save = rng.randbytes(128)
    paths = {name: tmp_path / name for name in ("rom", "disc", "card", "picture", "screen", "image")}

    p = Test()
    # From the middle of a line: the memory answers with that word first.
    p.get("rom", p.place(0x1900, struct.pack("<4I", 1, 2, 3, 0x1234_5678)) + 12)
    show_colors(p)
    play_left(p)
    read_pad(p)
    if letters != "PSX!":
        read_sector(p)
    if letters in ("PSCS", "card"):
        # The top level drives LED0 from here on.
        write_card(p, 201, save)
    # Stay at the shell's entry.
    p.write(SHELL, 0x1000_FFFF)
    p.write(SHELL + 4, 0)
    p.delay(2000)
    rom = p.rom()
    assert not any(rom[ROM_BYTES:])
    paths["rom"].write_bytes(rom[:ROM_BYTES])
    disc_image(paths["disc"], sectors)
    paths["card"].write_bytes(saves)

    if letters == "card":
        card = Card()
        card.add("MEMCARD1MCR", bytes(saves))
        card.add("BIOS    BIN", rom[:ROM_BYTES])
        card.add("DISC    BIN", paths["disc"].read_bytes())
        paths["image"].write_bytes(card.image())
        source = {"image": paths["image"], "saves": card.starts["MEMCARD1MCR"]}
    else:
        source = {"rom": paths["rom"], "crc": zlib.crc32(rom[:ROM_BYTES]), "letters": letters, "disc": paths["disc"]}

    options = {
        **source,
        **{name: paths[name] for name in ("card", "picture", "screen")},
        "keys": FIRE1 | FIRE2 | UP | LEFT if letters != "PSCF" else FIRE1 | DOWN | RIGHT,
    }
    done = subprocess.run(
        [simulator, *(f"+{name}={value}" for name, value in options.items())],
        check=False,
        capture_output=True,
        text=True,
        timeout=300,
    )
    print(done.stdout)
    assert done.returncode == 0, done.stdout + done.stderr
    words = [int(word, 16) for word in re.findall(r"^result \d+ (\w+)", done.stdout, re.M)]
    results = dict(zip(p.names, words))

    assert results["rom"] == 0x1234_5678

    # Low while pressed: Left, Down, Right, Up, Start and then Square, Cross, Circle.
    # Both FIRE buttons are Start, if there is a disc.
    low, high = {"PSX!": (0x6F, 0x9F), "PSCF": (0x9F, 0xBF)}.get(letters, (0x67, 0xFF))
    assert [results[f"pad {i}"] for i in range(5)] == [0xFF, 0x41, 0x5A, low, high]

    left, right = map(int, re.search(r"audio left=(\d+) right=(\d+)", done.stdout).groups())
    assert left > 850
    assert right == 800

    # Running, in the shell, display on, nothing late.
    leds = int(re.search(r"leds (\w+)", done.stdout)[1], 16)
    # Then the memory card and its save, or the POST code.
    assert leds == (0xE3 if letters in ("PSCS", "card") else 0xE7)
    served = int(re.search(r"served (\d+)", done.stdout)[1])
    assert (served > 0) == (letters in ("PSCD", "PSCF"))

    top = bytes([0xFF, 0, 0] * 40 + [0, 0xFF, 0] * 40)
    bottom = bytes([0, 0, 0xFF] * 40 + [0xFF] * 3 * 40)
    assert paths["screen"].read_bytes() == top * 240 + bottom * 240

    if letters != "PSX!":
        for i in (0, 1, 511):
            assert results[f"sector {i}"] == struct.unpack_from("<I", sectors[5], 8 + 4 * i)[0]
        check_packets(paths["picture"].read_bytes(), letters)
    if letters in ("PSCS", "card"):
        assert results["card"] == ord("G")
        saves[128 * 201 : 128 * 202] = save
    assert paths["card"].read_bytes() == saves


def check_packets(data, letters):
    assert len(data) == 40 * 80
    quadrants = set()
    for i in range(40):
        packet = data[80 * i : 80 * (i + 1)]
        status, flags, mode, post = packet[3], packet[7], packet[8], packet[9]
        pc, at = struct.unpack_from("<IH", packet, 10)
        # In the shell, and fast. Whether a sector is wanted varies.
        assert flags & 0xFE == (0x04 if letters == "PSCD" else 0x84)
        assert (mode, post) == (0x01, 0x07)
        assert SHELL & 0x1F_FFFF <= pc <= (SHELL & 0x1F_FFFF) + 8
        if letters in ("PSCS", "card"):
            assert status == 0x1A  # Ready, with a memory card
        for x, y, pixel in ((n % 160, n // 160, packet[16 + n - at]) for n in range(at, at + 64)):
            quadrant = (x >= 80, y >= 60)
            quadrants.add(quadrant)
            want = {(0, 0): 0xE0, (1, 0): 0x1C, (0, 1): 0x03, (1, 1): 0xFF}[quadrant]
            assert pixel == want, (x, y)
    assert len(quadrants) >= 2
