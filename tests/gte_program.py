"""A random GTE program that compares its own timing variants.

It runs the same register moves, loads, stores and commands twice: spaced out by
nops, so that nothing overlaps, and back to back from the instruction cache.
Every value read must match, so this finds timing faults and not wrong results.
"""

import random
import struct

from mips import A0, A1, A2, S0, S1, T0, V0, V1, Program

TABLE = 0x40000  # In the ROM
SPACED, TIGHT = 0x8000_1000, 0x8000_3000
SCRATCHPAD = 0x1F80_0000
WRITABLE = tuple(n for n in range(64) if n not in (29, 31))
# Registers that show up under other numbers.
ALIASES = {
    28: (9, 10, 11, 28, 29),
    9: (28, 29),
    10: (28, 29),
    11: (28, 29),
    15: (12, 13, 14, 15),
    14: (15,),
    30: (31,),
}
# What a command may read in its first clocks, and what it leaves behind.
AVERAGED = (16, 17, 18, 19, 61, 62)
RESULTS = (7, 8, 9, 10, 11, 14, 19, 22, 24, 25, 26, 27, 63)
AVERAGES = (0x2D, 0x2E)
COMMANDS = (0x01, 0x06, 0x0C, 0x10, 0x11, 0x12, 0x1C, 0x28, *AVERAGES, 0x30, 0x3D, 0x3E)

WRITE, LOAD, READ, STORE, COMMAND, NOTHING = range(6)
VALUES = 18  # Eight CPU registers with random values
COP2 = 0x4800_0000
LWC2, SWC2 = 0x32, 0x3A


def move(direction, rt, reg):
    """Direction 0 reads a GTE register and 4 writes one. 32 to 63 are the control set."""
    return COP2 | (direction | (reg >= 32) << 1) << 21 | rt << 16 | (reg & 31) << 11


def number(rng):
    return rng.getrandbits(32) if rng.random() < 0.3 else rng.randrange(-5000, 5000) & 0xFFFFFFFF


def generate(rng, count):
    """Return (operation, register or command, source) tuples that often depend on each other."""
    ops = []
    last = None  # The register just written
    while len(ops) < count:
        kind = rng.choices((WRITE, LOAD, READ, STORE, COMMAND, NOTHING), (6, 2, 4, 2, 3, 1))[0]
        near = ALIASES.get(last, (last,)) if last is not None and rng.random() < 0.6 else None
        if ops and ops[-1][0] == COMMAND and rng.random() < 0.8:
            kind, near = rng.choice((READ, READ, STORE)), RESULTS
        elif last in AVERAGED and rng.random() < 0.6:
            kind = COMMAND

        written = None
        if kind == WRITE:
            written = rng.choice(WRITABLE + AVERAGED * 2)
            ops.append((WRITE, written, rng.randrange(8)))
        elif kind == LOAD:
            written = rng.choice([n for n in WRITABLE if n < 32])
            ops.append((LOAD, written, rng.randrange(64)))
        elif kind in (READ, STORE):
            reg = rng.choice(near) if near else rng.randrange(64)
            ops.append((kind if reg < 32 else READ, reg, 0))
        elif kind == COMMAND:
            average = last in AVERAGED and rng.random() < 0.8
            command = rng.choice(AVERAGES if average else COMMANDS)
            ops.append((COMMAND, command | rng.getrandbits(14) << 6 & ~0x1800, 0))
        else:
            ops.append((NOTHING, 0, 0))
        last = written
    return ops


def sequence(p, ops, gap):
    """Emit the operations. Results go to 4 bytes per operation at s1.

    A value read is stored after one more operation, so whatever comes next fills
    its load delay slot.
    """
    waiting = None
    for i, (kind, a, b) in enumerate([*ops, (NOTHING, 0, 0)]):
        due, waiting = waiting, None
        rt = T0 + i % 2
        if kind == WRITE:
            p.emit(move(4, VALUES + b, a))
        elif kind == LOAD:
            p.imm(LWC2, S0, a, 4 * b)
        elif kind == READ:
            p.emit(move(0, rt, a))
            waiting = rt, 4 * i
        elif kind == STORE:
            p.imm(SWC2, S1, a, 4 * i)
        elif kind == COMMAND:
            p.emit(COP2 | 1 << 25 | a)
        else:
            p.nop()
        p.nop(gap)
        if due:
            p.store(due[0], due[1], S1)


def program(seed, count=500):
    rng = random.Random(seed)
    ops = generate(rng, count)
    p = Program()
    table = p.place(TABLE, struct.pack("<64I", *(number(rng) for _ in range(64))))
    p.copy(table, SCRATCHPAD, 64)  # Which answers loads without a stall
    p.li(S0, SCRATCHPAD)
    for n in range(8):
        p.li(VALUES + n, rng.getrandbits(32))

    start = [(n, number(rng)) for n in WRITABLE if n not in (15, 28)]

    def run(gap):
        for reg, value in start:
            p.li(A0, value)
            p.emit(move(4, A0, reg))
        p.nop(40)
        sequence(p, ops, gap)
        p.nop(40)

    p.li(S1, SPACED)
    run(gap=30)
    p.li(S1, TIGHT)
    top = p.repeat(V0, 3)
    run(gap=0)
    p.again(V0, top)

    p.li(V1, SPACED)
    p.li(A0, TIGHT)
    top = p.repeat(V0, count)
    p.load(A1, 0, V1)
    p.load(A2, 0, A0)
    different = p.label()
    p.bne(A1, A2, different)
    p.addiu(V1, V1, 4)
    p.addiu(A0, A0, 4)
    p.again(V0, top)
    return p.rom()
