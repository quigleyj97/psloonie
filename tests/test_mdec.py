import math
import random
from pathlib import Path

import mdec_model
import pytest
from harness import run_verilog
from mdec_model import (
    PADDING,
    SCALE,
    encode_block,
    encode_macroblock,
    scale_words,
    table_words,
    words,
)

HERE = Path(__file__).resolve().parent

RESET = 0x80000000
ENABLE = 0x60000000

DECODE = 1 << 29
MONO_4 = DECODE | 0 << 27
MONO_8 = DECODE | 1 << 27
COLOR_24 = DECODE | 2 << 27
COLOR_15 = DECODE | 3 << 27
SIGNED = 1 << 26
BIT_15 = 1 << 25
SET_LUMA = 2 << 29
SET_QUANT = 2 << 29 | 1
SET_SCALE = 3 << 29

# The fields of the status that don't depend on how far decoding is.
FIXED_STATUS = 0x0780FFFF


class Program:
    """A list of operations in the format of mdec_tb.sv."""

    def __init__(self) -> None:
        self.ops: list[tuple[str, int]] = []

    def add(self, op, value=0):
        self.ops.append((op, value))

    def start(self, table):
        self.add("C", RESET)
        self.add("C", ENABLE)
        self.command(SET_QUANT, table_words(table))

    def command(self, word, parameters):
        self.add("W", word)
        self.add("S")
        for parameter in parameters:
            self.add("W", parameter)
        self.add("S")

    def decode(self, flags, values):
        data = words(values)
        self.command(flags | len(data), data)

    def model(self):
        """Return the status log, and the words between resets, which are all there if drained."""
        mdec = mdec_model.Mdec()
        log = []
        segments = []
        drained = True
        for op, value in self.ops:
            if op == "W":
                mdec.write(value)
                drained = False
            elif op == "C":
                mdec.control(value)
                if value & RESET:
                    segments.append((mdec.out, drained))
                    mdec.out = []
                    log.append(("R", mdec.status()))
            elif op == "D":
                drained = True
                log.append(("D", mdec.status()))
            elif op == "S":
                log.append(("S", mdec.status() & FIXED_STATUS))
        assert drained
        return log, [*segments, (mdec.out, True)]


def check(program: Program, directory: Path, **plusargs: int) -> list[list[int]]:
    """Compare the RTL with the model, and return the words after each reset."""
    program.add("D")
    (directory / "in.txt").write_text("".join(f"{op} {value:08x}\n" for op, value in program.ops))
    run_verilog(
        toplevel="mdec_tb",
        filesets=["rtl"],
        entities=["mdec"],
        verilog_sources=[HERE / "mdec_tb.sv"],
        run_dir=directory,
        plusargs=[f"+{key}={value}" for key, value in plusargs.items()],
    )
    log = []
    segments: list[list[int]] = [[]]
    for line in (directory / "out.txt").read_text().splitlines():
        kind, value = line[0], int(line[1:], 16)
        if kind == "O":
            segments[-1].append(value)
        else:
            log.append((kind, value & FIXED_STATUS if kind == "S" else value))
        if kind == "R":
            segments.append([])

    expected_log, expected = program.model()
    assert len(segments) == len(expected)
    for i, (got, (want, complete)) in enumerate(zip(segments, expected)):
        assert len(got) == len(want) if complete else len(got) <= len(want), f"after reset {i}"
        for j, (a, b) in enumerate(zip(got, want)):
            assert a == b, f"word {j} after reset {i}: rtl {a:08x} model {b:08x}"
    assert [(k, f"{v:08x}") for k, v in log] == [(k, f"{v:08x}") for k, v in expected_log]
    return segments[1:]


def random_block(rng):
    """Any data for one block: padding, scales of zero, long runs, full blocks with
    and without an end code."""
    out = [PADDING] * rng.choice((0, 0, 0, 1, 2))
    scale = 0 if rng.random() < 0.1 else rng.randrange(1, 64)
    out.append(scale << 10 | rng.randrange(1024))
    dense = rng.random() < 0.2
    k = 0
    while k < 63:
        if not dense and rng.random() < 0.15:
            return [*out, PADDING]
        run = 0 if dense else min(63, int(rng.expovariate(0.4)))
        if rng.random() < 0.03:
            run = rng.randrange(64)
        k += run + 1
        out.append(run << 10 | rng.randrange(1, 1024))
    if k == 63 and rng.random() < 0.5:
        out.append(PADDING)
    return out


def random_blocks(rng, count):
    return [value for _ in range(count) for value in random_block(rng)]


def picture(rng):
    a, b, c = (rng.random() * 6 for _ in range(3))
    return [
        (
            int(128 + 120 * math.sin(x / 3 + y / 5 + a)),
            int(128 + 100 * math.cos(x / 4 + b)),
            int(128 + 90 * math.sin(y / 3 + c)),
        )
        for y in range(16)
        for x in range(16)
    ]


def random_macroblocks(rng, count, qy, quv):
    out = []
    for _ in range(count):
        if rng.random() < 0.5:
            out += encode_macroblock(picture(rng), qy, quv, rng.randrange(1, 4))
        else:
            out += random_blocks(rng, 6)
    return out


@pytest.mark.parametrize(
    "seed, stall_in, stall_out",
    (
        (1, 30, 40),
        (2, 0, 90),  # Everything backs up to the input
        (3, 90, 0),
        (4, 0, 0),
    ),
)
def test_mdec_matches_model(tmp_path: Path, seed: int, stall_in: int, stall_out: int) -> None:
    rng = random.Random(seed)
    program = Program()
    flat = [8] * 64
    qy = [rng.randrange(1, 256) for _ in range(64)]
    quv = [rng.randrange(1, 256) for _ in range(64)]
    qy[5] = 0
    program.start(qy + quv)

    program.decode(COLOR_24, random_macroblocks(rng, 5, flat, flat))
    program.decode(COLOR_15 | SIGNED | BIT_15, random_macroblocks(rng, 4, flat, flat))
    program.decode(COLOR_15, random_macroblocks(rng, 3, flat, flat))
    program.decode(MONO_8, random_blocks(rng, 6))
    program.decode(MONO_4 | SIGNED, random_blocks(rng, 5))
    program.command(0x1e001234, [])
    program.add("D")
    program.decode(MONO_8, [])
    program.command(SET_SCALE, [rng.getrandbits(32) for _ in range(32)])
    program.decode(COLOR_24 | SIGNED, random_macroblocks(rng, 3, flat, flat))
    # Data that ends inside a macroblock.
    program.decode(COLOR_24, random_blocks(rng, 8))
    program.command(SET_LUMA, table_words(quv))
    program.decode(MONO_8, random_blocks(rng, 3))
    program.add("D")
    # A reset keeps the tables.
    program.add("C", RESET | ENABLE)
    program.decode(COLOR_24, random_macroblocks(rng, 1, flat, flat))
    program.command(SET_SCALE, scale_words(SCALE))
    program.decode(COLOR_15, random_macroblocks(rng, 2, flat, flat))
    *_, last = check(program, tmp_path, seed=seed, stall_in=stall_in, stall_out=stall_out)
    assert len(last) == 192 + 2 * 128


def test_mdec_reset_at_any_time(tmp_path: Path) -> None:
    rng = random.Random(5)
    program = Program()
    flat = [8] * 64
    program.start(flat + flat)
    for _ in range(60):
        flags = rng.choice((COLOR_24, COLOR_15, MONO_8, MONO_4))
        data = words(random_macroblocks(rng, 2, flat, flat))
        program.add("W", flags | len(data))
        for word in data[: rng.choice((1, 20, len(data) - 1, len(data)))]:
            program.add("W", word)
        program.add("N", rng.randrange(1500))
        program.add("C", RESET)
        program.add("C", ENABLE)
        program.decode(rng.choice((COLOR_24, COLOR_15, MONO_8, MONO_4)), random_macroblocks(rng, 1, flat, flat))
        if rng.random() < 0.5:
            program.add("D")
    check(program, tmp_path, stall_in=0, stall_out=20)


def test_mdec_full_block_needs_no_end_code(tmp_path: Path) -> None:
    full = [1 << 10 | 0x20, *[5] * 63]
    long_run = [1 << 10 | 0x20, 62 << 10 | 5]
    flat = [1 << 10 | 0x3c0, PADDING]

    program = Program()
    for blocks in (
        [full, flat, long_run, flat, full, full],
        [[*full, PADDING], flat, [*long_run, PADDING], flat, [*full, PADDING], [*full, PADDING]],
    ):
        program.start([8] * 128)
        program.decode(MONO_8, [value for block in blocks for value in block])
        program.add("D")
    bare, ended = check(program, tmp_path)
    assert len(bare) == 6 * 16
    assert bare == ended
    # A DC of -64 with a factor of 8 is 512 below the middle, over 8.
    assert bare[16:32] == bare[48:64] == [0x40404040] * 16


def test_mdec_decodes_pictures(tmp_path: Path) -> None:
    """Compare with the original pictures, not the model."""
    rng = random.Random(6)
    fine = [4] * 64

    def smooth():
        # The four Y blocks and the two axes all differ. Color changes slowly,
        # as it has half the resolution.
        a, b = rng.random(), rng.random()
        return [
            (40 + 9 * x + 2 * y, 200 - 3 * x - int(6 * y * a), 60 + int(4 * x * b) + 7 * y)
            for y in range(16)
            for x in range(16)
        ]

    def close(got, want, tolerance):
        assert len(got) == len(want)
        for i, (a, b) in enumerate(zip(got, want)):
            assert abs(a - b) <= tolerance, f"value {i}: {a}, not {b}"

    colors = [smooth() for _ in range(3)]
    wanted = [value for pixels in colors for pixel in pixels for value in pixel]
    data = [value for pixels in colors for value in encode_macroblock(pixels, fine, fine, 1)]
    grey = [90 + 14 * x - 5 * y for y in range(8) for x in range(8)]

    mono = encode_block([y - 128 for y in grey], fine, 1)

    program = Program()
    for flags, values in (
        (COLOR_24, data),
        (COLOR_24 | SIGNED, data),
        (COLOR_15 | BIT_15, data),
        (MONO_8, mono),
        (MONO_4, mono),
    ):
        program.start(fine + fine)
        program.decode(flags, values)
        program.add("D")
    color_24, color_24_signed, color_15, mono_8, mono_4 = (
        b"".join(word.to_bytes(4, "little") for word in segment) for segment in check(program, tmp_path)
    )

    close(color_24, wanted, 9)
    close([(x + 128) & 0xFF for x in color_24_signed], wanted, 9)
    pixels = [int.from_bytes(color_15[i : i + 2], "little") for i in range(0, len(color_15), 2)]
    assert all(pixel >> 15 for pixel in pixels)
    close([(pixel >> shift & 31) * 8 + 4 for pixel in pixels for shift in (0, 5, 10)], wanted, 13)
    close(mono_8, grey, 2)
    close([(byte >> shift & 15) * 16 + 8 for byte in mono_4 for shift in (0, 4)], grey, 10)


@pytest.mark.parametrize("flags, block", ((COLOR_24, 32), (COLOR_15, 64)))
def test_mdec_dma(tmp_path: Path, flags: int, block: int) -> None:
    """Two columns of 16x240 pixels, with the usual block size and the FIFOs' size."""
    rng = random.Random(flags + block)
    rows, columns = 15, 2
    table = [rng.randrange(1, 64) for _ in range(128)]
    data = words(random_macroblocks(rng, rows * columns, table[:64], table[64:]), block)
    commands = [SET_QUANT, *table_words(table), SET_SCALE, *scale_words(SCALE), flags | len(data)]

    mdec = mdec_model.Mdec()
    for word in commands + data:
        mdec.write(word)

    ram = [0] * 0x800 + [len(commands), *commands]
    ram += [0] * (0x1000 - len(ram)) + data
    (tmp_path / "ram.hex").write_text("".join(f"{word:08x}\n" for word in ram))
    run_verilog(
        toplevel="mdec_dma_tb",
        filesets=["rtl"],
        entities=["mdec", "dma"],
        verilog_sources=[HERE / "mdec_dma_tb.sv"],
        run_dir=tmp_path,
        plusargs=[
            f"+in={len(data)}",
            f"+slice={len(mdec.out) // columns}",
            f"+slices={columns}",
            f"+block={block}",
        ],
    )
    out = [int(line, 16) for line in (tmp_path / "out.txt").read_text().split()]
    assert out == mdec.out
