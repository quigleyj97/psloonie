"""cocotb testbench for the GTE, checked against gte_model after every command."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer
from gte_model import LM, OPS, SF, Gte

SEED = 1
ROUNDS = 250
LONGEST = 100  # Clocks. RTPT takes the most.

NEAR = 0x100  # Limit of the vertex coordinates in a scene
FLAG_BITS = (24, 23, 22, 18, 17, 14, 13)  # The ones the RTL sets


class Bench:
    def __init__(self, dut) -> None:
        self.dut = dut
        self.model = Gte()
        self.flags = 0

    async def start(self) -> None:
        dut = self.dut
        dut.write_enable.value = dut.issue.value = 0
        dut.sel.value = dut.dst.value = dut.wd.value = dut.command.value = 0
        dut.reset.value = 1
        cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
        for _ in range(3):
            await FallingEdge(dut.clk)
        dut.reset.value = 0
        await self.check("reset")

    async def write(self, n: int, value: int) -> None:
        self.model.write(n, value & 0xFFFFFFFF)
        self.dut.dst.value = n
        self.dut.wd.value = value & 0xFFFFFFFF
        self.dut.write_enable.value = 1
        await FallingEdge(self.dut.clk)
        self.dut.write_enable.value = 0

    async def command(self, word: int, write: tuple[int, int] | None = None) -> None:
        """Run a command, with `write` landing in the clock it is issued."""
        self.dut.command.value = word
        self.dut.issue.value = 1
        if write:
            await self.write(*write)
        else:
            await FallingEdge(self.dut.clk)
        self.dut.issue.value = 0
        self.model.command(word)
        for _ in range(LONGEST):
            if not self.dut.busy.value:
                break
            await FallingEdge(self.dut.clk)
        else:
            raise AssertionError(f"command {word:07x} did not finish")
        self.flags |= self.model.read(63)

    async def read(self, n: int) -> int:
        self.dut.sel.value = n
        await Timer(10, unit="ps")
        return int(self.dut.result.value)

    async def check(self, what: str) -> None:
        for n in range(64):
            actual, expected = await self.read(n), self.model.read(n)
            assert actual == expected, f"{what}: r{n} is {actual:08x}, expected {expected:08x}"
        await FallingEdge(self.dut.clk)


def number(rng: random.Random) -> int:
    """Two halves, or one word, of a size that is as likely small as large."""
    if rng.random() < 0.1:
        return rng.choice((0, 0xFFFFFFFF, 0x80008000, 0x7FFF7FFF, 0x80000000, 0x7FFFFFFF))
    if rng.random() < 0.5:
        return rng.getrandbits(32) - (1 << 31) >> rng.randrange(32)
    high, low = (rng.getrandbits(16) - (1 << 15) >> rng.randrange(16) for _ in range(2))
    return high << 16 | low & 0xFFFF


async def set_scene(bench: Bench, rng: random.Random) -> None:
    """Load a plausible camera, so that vertices mostly land on the screen."""
    for start in (32, 40, 48):
        for i in range(5):
            high, low = (rng.randrange(-4096, 4097) for _ in range(2))
            await bench.write(start + i, high << 16 | low & 0xFFFF)
    for i in range(3):
        xy = rng.randrange(-NEAR, NEAR) << 16 | rng.randrange(-NEAR, NEAR) & 0xFFFF
        await bench.write(2 * i, xy)
        await bench.write(2 * i + 1, rng.randrange(-NEAR, NEAR))
        await bench.write(37 + i, rng.randrange(400, 3000) if i == 2 else rng.randrange(-200, 200))
        await bench.write(45 + i, rng.randrange(0, 4096))
        await bench.write(53 + i, rng.randrange(0, 4096))
    await bench.write(56, 160 << 16)
    await bench.write(57, 120 << 16)
    await bench.write(58, rng.randrange(200, 1000))
    await bench.write(59, rng.randrange(-0x2000, 0))
    await bench.write(60, rng.randrange(0, 0x2000000))
    await bench.write(61, 0x155)
    await bench.write(62, 0x100)


@cocotb.test()
async def registers(dut) -> None:
    """Every register reads back in its own format, also at the extremes."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(SEED)
    for _ in range(12):
        for n in rng.sample(range(64), 64):
            await bench.write(n, number(rng))
            await bench.check(f"write to r{n}")
    for shift in range(32):
        for sign in (0, 0xFFFFFFFF):
            await bench.write(30, 0x80000000 >> shift ^ sign)
            assert await bench.read(31) == max(shift, 1)


@cocotb.test()
async def screen_limits(dut) -> None:
    """X and Y clamp just past -1024 and 1023, each with its own flag."""
    bench = Bench(dut)
    await bench.start()
    # A vertex at the origin lands on the screen offset.
    await bench.write(39, 0x1000)
    for value, clamped, over in ((1023, 1023, 0), (1024, 1023, 1), (-1024, -1024, 0), (-1025, -1024, 1)):
        for offset, shift, flag in ((56, 0, 14), (57, 16, 13)):
            await bench.write(56, 0)
            await bench.write(57, 0)
            await bench.write(offset, value << 16)
            await bench.command(OPS["RTPS"] | SF)
            await bench.check(f"offset {value} in r{offset}")
            assert await bench.read(14) == (clamped & 0xFFFF) << shift
            assert await bench.read(63) == (1 << 31 | 1 << flag) * over


@cocotb.test()
async def flag_limits(dut) -> None:
    """SZ3 and the far color difference are flagged just past their limits."""
    bench = Bench(dut)
    await bench.start()
    for z, over in ((0, 0), (-1, 1), (0xFFFF, 0), (0x10000, 1)):
        await bench.write(39, z)
        await bench.command(OPS["RTPS"] | SF)
        await bench.check(f"Z {z}")
        assert await bench.read(63) >> 18 & 1 == over
    # With IR at zero the difference is the far color. IR0 hides it from MAC.
    for n in (8, 9, 10, 11):
        await bench.write(n, 0)
    for i in range(3):
        for color, over in ((0x7FFF, 0), (0x8000, 1), (-0x8000, 0), (-0x8001, 1)):
            await bench.write(53 + i, color)
            await bench.command(OPS["INTPL"] | SF)
            await bench.check(f"far color {i} at {color}")
            assert await bench.read(63) >> 24 - i & 1 == over
        await bench.write(53 + i, 0)


@cocotb.test()
async def division(dut) -> None:
    """The quotient, seen in MAC0, on both sides of the overflow."""
    bench = Bench(dut)
    await bench.start()
    await bench.write(59, 1)
    for h, z, quotient in (
        (1, 1, 0x10000), (2, 1, 0x1FFFF), (0, 0, 0x1FFFF), (0, 1, 0), (0xFFFF, 0x8000, 0x1FFFE),
        (0xFFFE, 0x7FFF, 0x1FFFF), (0x8000, 0xFFFF, 0x8001), (1, 0xFFFF, 1), (2, 3, 0xAAAB),
    ):  # fmt: skip
        await bench.write(58, h)
        await bench.write(39, z)
        await bench.command(OPS["RTPS"] | SF)
        await bench.check(f"{h:x}/{z:x}")
        assert await bench.read(24) == quotient
        assert bool(await bench.read(63) & 1 << 17) == (h >= 2 * z)


@cocotb.test()
async def write_with_issue(dut) -> None:
    """A write in the clock a command is issued counts for that command."""
    bench = Bench(dut)
    await bench.start()
    for n, value, op in ((9, 5, "SQR"), (8, 0x1000, "GPF"), (19, 77, "AVSZ3"), (0, 9, "RTPS"), (15, 3 << 16, "NCLIP")):
        await set_scene(bench, random.Random(SEED))
        await bench.command(OPS[op] | SF, write=(n, value))
        await bench.check(f"{op} issued with a write to r{n}")
    # Issuing clears FLAG, even as it is written.
    await bench.command(OPS["NCLIP"], write=(63, 0xFFFFFFFF))
    await bench.check("FLAG written at issue")


@cocotb.test()
async def unknown_commands(dut) -> None:
    """Commands that are not implemented clear FLAG and change nothing else."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(SEED)
    for n in range(64):
        await bench.write(n, number(rng))
    for op in set(range(64)) - set(OPS.values()):
        await bench.write(63, 0xFFFFFFFF)
        await bench.command(rng.getrandbits(19) << 6 | op)
        await bench.check(f"command {op:02x}")


@cocotb.test()
async def commands(dut) -> None:
    """Random commands, on plausible scenes and on arbitrary register values."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(SEED)
    for i in range(ROUNDS):
        if i % 2:
            await set_scene(bench, rng)
        else:
            for n in range(63):
                await bench.write(n, number(rng))
        for name in rng.sample(sorted(OPS), len(OPS)):
            # Bits 6 to 9, 11, 12 and 20 to 24 mean nothing.
            word = rng.getrandbits(19) << 6 | OPS[name]
            word ^= rng.choice((0, SF, LM))
            await bench.command(word)
            await bench.check(f"round {i}: {name} {word:07x}")
            await bench.write(rng.choice((8, 9, 10, 11)), number(rng) & 0x1FFF)
    for bit in FLAG_BITS:
        assert bench.flags >> bit & 1, f"no command set FLAG.{bit}"
