"""cocotb tests for the SDRAM controller, run against the model in sdram_chip.sv.

The chip model stops the simulation when a command breaks a timing rule, when a
refresh is late, or when both sides drive the data pins. The Bench below checks
every answer against a copy of the memory. So each test covers all of that, on
top of what it asserts itself.
"""

import os
import random
from collections import deque
from dataclasses import dataclass
from itertools import pairwise

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import (
    ClockCycles,
    FallingEdge,
    ReadOnly,
    RisingEdge,
    Timer,
    ValueChange,
)
from cocotb.types import LogicArray
from cocotb.utils import get_sim_time

TAP = int(os.environ["SDRAM_TAP"])
SKEW = int(os.environ["SDRAM_SKEW"])

MEM_PERIOD = 9_524  # ps, 105 MHz
CLK_PERIOD = 3 * MEM_PERIOD  # 35 MHz
SETUP = 100  # ps before a rising edge at which outputs are sampled
# reply comes from the fast clock. The controller promises that a word is there
# two fast clocks before its use. Check a little later, to leave room for skew.
SETTLED = 7 * MEM_PERIOD // 4

MODE_SET, REFRESH, PRECHARGE, ACTIVATE, WRITE, READ, NOP = 0, 1, 2, 3, 4, 5, 7
ALL_BANKS = 1 << 10

WRITE_ALL = 0xFFFF
SCAN_LINES = 81
SCAN_WORDS = 8 * SCAN_LINES
SCAN_DEADLINE = 1120  # Clocks. 32 us, about as long as one HDMI line.


def cell_address(line: int) -> int:
    """Return where the chip keeps the first 16-bit word of a line: {bank, row, column}."""

    def bits(high: int, low: int) -> int:
        return (line >> low) & ((1 << (high - low + 1)) - 1)

    bank = bits(17, 17) << 1 | bits(7, 7)
    row = bits(15, 8) << 2 | bits(16, 16) << 1 | bits(6, 6)
    return bank << 19 | row << 9 | bits(5, 0) << 3


def merge(old: int, new: int, mask: int) -> int:
    """Return `old` with the bytes that `mask` selects taken from `new`."""
    for i in range(16):
        if mask >> i & 1:
            old = old & ~(0xFF << 8 * i) | new & (0xFF << 8 * i)
    return old


@dataclass
class Command:
    time: float  # ps
    op: int
    bank: int
    address: int


@dataclass
class Read:
    line: int
    word: int
    expected: int
    early_at: int | None = None


class Bench:
    """Drives the controller and checks its answers.

    Coroutines that drive inputs must be called just after a falling edge of
    clk, and return just after one.
    """

    def __init__(self, dut) -> None:
        self.dut = dut
        self.memory: dict[int, int] = {}  # Expected contents of the lines used
        self.pending: deque[Read] = deque()
        self.accepts: list[int] = []  # The clock each request was accepted in
        self.replies: list[int] = []
        self.commands: list[Command] = []
        self.scanned: list[tuple[int, int]] = []  # (address, data)
        self.clock = 0

    async def start(self) -> None:
        """Start the clocks, reset, and wait for the controller to initialize the chip."""
        dut = self.dut
        for signal in (dut.req, dut.line, dut.mask, dut.payload, dut.word,
                       dut.scan_toggle, dut.scan_line, dut.scan_bank):
            signal.value = 0
        dut.reset.value = 1
        dut.mem_reset.value = 1
        await Timer(MEM_PERIOD, unit="ps")

        skew = MEM_PERIOD * SKEW // 100
        clocks = [(0, dut.mem_clk, MEM_PERIOD), (skew, dut.clk, CLK_PERIOD)]
        clocks.sort(key=lambda clock: clock[0])
        for i, (_, signal, period) in enumerate(clocks):
            if i == 1 and skew:
                await Timer(abs(skew), unit="ps")
            Clock(signal, period, unit="ps").start()

        await ClockCycles(dut.clk, 5)
        await FallingEdge(dut.clk)
        cocotb.start_soon(self._watch_commands())
        self._release_reset()
        await self.wait_initialized()
        cocotb.start_soon(self._watch_host())
        cocotb.start_soon(self._watch_scan())
        await FallingEdge(dut.clk)

    def _release_reset(self) -> None:
        self.dut.reset.value = 0
        self.dut.mem_reset.value = 0
        self.released_at = get_sim_time("ps")

    async def reset(self) -> None:
        """Reset the controller, dropping reads that are under way."""
        self.dut.reset.value = 1
        self.dut.mem_reset.value = 1
        # Reset takes effect at this edge. An answer in the clock before it still counts.
        await RisingEdge(self.dut.clk)
        self.pending.clear()
        await ClockCycles(self.dut.clk, 5, FallingEdge)
        assert self.dut.initialized.value == 0
        self.commands.clear()
        self._release_reset()

    async def wait_initialized(self) -> None:
        await RisingEdge(self.dut.initialized)
        await FallingEdge(self.dut.clk)

    # Monitors

    async def _watch_commands(self) -> None:
        """Log commands. There is always a NOP between two of them."""
        dut = self.dut
        while True:
            await ValueChange(dut.pins)
            await ReadOnly()
            op = int(dut.pins.value)
            if op != NOP:
                self.commands.append(
                    Command(get_sim_time("ps"), op, int(dut.ba.value), int(dut.a.value))
                )

    async def _watch_host(self) -> None:
        """Check the host port just before each rising edge, when its user samples it."""
        dut = self.dut
        while True:
            await RisingEdge(dut.clk)
            await Timer(CLK_PERIOD - SETTLED, unit="ps")
            settled = dut.reply.value
            await Timer(SETTLED - SETUP, unit="ps")
            self.clock += 1
            if dut.early.value == 1:
                self._check_early(settled, dut.reply.value)
            if dut.done.value == 1:
                self._check_done(settled, dut.reply.value)
            if dut.accept.value == 1:
                assert dut.req.value == 1, "accepted a request that was not made"
                self._note_accept()

    def _note_accept(self) -> None:
        dut = self.dut
        self.accepts.append(self.clock)
        line, mask = int(dut.line.value), int(dut.mask.value)
        if mask:
            # A partial write to an unknown line would leave bytes undefined.
            old = 0 if mask == WRITE_ALL else self.memory[line]
            self.memory[line] = merge(old, int(dut.payload.value), mask)
        else:
            self.pending.append(Read(line, int(dut.word.value), self.memory[line]))

    def _check_early(self, *samples: LogicArray) -> None:
        assert self.pending, "early without a read"
        read = self.pending[0]
        assert read.early_at is None, "early twice for one read"
        read.early_at = self.clock
        for word in (read.word, (read.word + 1) % 4):
            expected = read.expected >> 32 * word & 0xFFFF_FFFF
            for reply in samples:
                got = reply[32 * word + 31 : 32 * word]
                assert got == expected, f"early word {word} of line {read.line:05x}: {got}, expected {expected:032b}"

    def _check_done(self, *samples: LogicArray) -> None:
        assert self.pending, "done without a read"
        read = self.pending.popleft()
        for reply in samples:
            assert reply == read.expected, f"line {read.line:05x}: {reply}, expected {read.expected:0128b}"
        assert read.early_at is not None, "done without early"
        assert 1 <= self.clock - read.early_at <= 2, f"early {self.clock - read.early_at} clocks ahead"
        self.replies.append(int(samples[-1]))

    async def _watch_scan(self) -> None:
        dut = self.dut
        while True:
            await FallingEdge(dut.mem_clk)
            if dut.scan_we.value == 1:
                self.scanned.append((int(dut.scan_addr.value), int(dut.scan_data.value)))
            else:
                await RisingEdge(dut.scan_we)

    # Host port

    async def request(self, line: int, *, mask: int = 0, payload: int = 0, word: int = 0) -> int:
        """Make a request and hold it until it is accepted. Return how many clocks that took."""
        dut = self.dut
        dut.req.value = 1
        dut.line.value = line
        dut.mask.value = mask
        dut.payload.value = payload
        dut.word.value = word
        count = len(self.accepts)
        clocks = 0
        while len(self.accepts) == count:
            await FallingEdge(dut.clk)
            clocks += 1
            assert clocks < 200, f"request for line {line:05x} was never accepted"
        dut.req.value = 0
        return clocks

    async def write(self, line: int, payload: int, mask: int = WRITE_ALL) -> int:
        return await self.request(line, mask=mask, payload=payload)

    async def read(self, line: int, word: int = 0) -> int:
        """Start a read. Its answer is checked when it comes; use drain to wait for it."""
        return await self.request(line, word=word)

    async def idle(self, clocks: int) -> None:
        await ClockCycles(self.dut.clk, clocks, FallingEdge)

    async def drain(self) -> None:
        """Wait for all reads to be answered and for the last write to reach the chip."""
        for _ in range(100):
            if not self.pending:
                break
            await self.idle(1)
        assert not self.pending, f"{len(self.pending)} reads were never answered"
        await self.idle(30)

    # Direct access to the chip's cells

    def peek(self, line: int):
        """Return a line's eight 16-bit words from the chip, without the controller."""
        cells = self.dut.chip.cells
        start = cell_address(line)
        return [cells[start + i].value for i in range(8)]

    async def poke(self, line: int, value: int) -> None:
        cells = self.dut.chip.cells
        start = cell_address(line)
        for i in range(8):
            cells[start + i].value = value >> 16 * i & 0xFFFF
        self.memory[line] = value

    async def finish(self) -> None:
        """Drain, then compare the chip's contents to what they should be."""
        await self.drain()
        for line, value in self.memory.items():
            for i, got in enumerate(self.peek(line)):
                expected = value >> 16 * i & 0xFFFF
                assert got == expected, f"line {line:05x} word {i}: chip has {got}, expected {expected:016b}"

    # Scanout

    async def scan(self, source: int, bank: int) -> int:
        """Scan out a line, check what was written, and return how many clocks it took."""
        dut = self.dut
        self.scanned.clear()
        dut.scan_line.value = source
        dut.scan_bank.value = bank
        toggle = 1 - int(dut.scan_toggle.value)
        dut.scan_toggle.value = toggle
        clocks = 0
        while dut.scan_ack.value != toggle:
            await self.idle(1)
            clocks += 1
            assert clocks <= SCAN_DEADLINE, "scanout missed its deadline"
        await self.idle(1)  # The acknowledge comes along with the last word, not after it.
        expected = [
            (bank << 10 | 8 * n + i, self.memory[line] >> 16 * i & 0xFFFF)
            for n, line in enumerate(scan_sources(source))
            for i in range(8)
        ]
        assert self.scanned == expected
        return clocks


def scan_sources(source: int) -> list[int]:
    """Return the lines a scanout reads. It wraps around within a 1024-pixel row of VRAM."""
    return [0x20000 | source & 0xFF80 | (source + n) % 128 for n in range(SCAN_LINES)]


async def fill_scan_sources(bench: Bench, source: int, rng: random.Random) -> None:
    for line in scan_sources(source):
        await bench.poke(line, rng.getrandbits(128))
    await bench.idle(1)


def ops(commands: list[Command]) -> list[int]:
    """Return the commands' types, without refreshes and the precharges ahead of them."""
    return [
        c.op for c in commands
        if c.op != REFRESH and not (c.op == PRECHARGE and c.address & ALL_BANKS)
    ]


async def after_refresh(bench: Bench) -> None:
    """Wait for a refresh to pass, so that the next is over 200 clocks away and no row is open."""
    count = sum(c.op == REFRESH for c in bench.commands)
    while sum(c.op == REFRESH for c in bench.commands) == count:
        await bench.idle(1)
    await bench.idle(5)
    bench.commands.clear()


@cocotb.test()
async def power_up_sequence(dut) -> None:
    """The chip gets 200 us, a precharge, eight refreshes and its mode, in that order."""
    bench = Bench(dut)
    await bench.start()
    assert [c.op for c in bench.commands] == [PRECHARGE, *[REFRESH] * 8, MODE_SET]
    first, mode = bench.commands[0], bench.commands[-1]
    assert first.time - bench.released_at >= 200_000_000
    assert first.address & ALL_BANKS
    # Burst length 8, sequential, CAS latency 3
    assert (mode.bank, mode.address) == (0, 0b000_0_00_011_0_011)


@cocotb.test()
async def no_accept_before_initialized(dut) -> None:
    """A request made during power-up waits, and is then carried out."""
    bench = Bench(dut)
    await bench.start()
    await bench.reset()
    dut.req.value = 1
    dut.line.value = 0x00123
    dut.mask.value = WRITE_ALL
    dut.payload.value = 0x0123_4567_89AB_CDEF_FEDC_BA98_7654_3210
    await bench.wait_initialized()
    assert len(bench.accepts) <= 1
    while not bench.accepts:
        await bench.idle(1)
    dut.req.value = 0
    assert MODE_SET in [c.op for c in bench.commands]
    await bench.read(0x00123)
    await bench.finish()
    assert len(bench.replies) == 1


@cocotb.test()
async def every_address_bit(dut) -> None:
    """Lines that differ in one address bit are kept apart, each in its place in the chip."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(1)
    lines = [0, 0x3FFFF, *(1 << bit for bit in range(18)), *(0x3FFFF ^ 1 << bit for bit in range(18))]
    for line in lines:
        await bench.write(line, rng.getrandbits(128))
    for line in lines:
        await bench.read(line)
    await bench.finish()
    assert len(bench.replies) == len(lines)


@cocotb.test()
async def byte_masks(dut) -> None:
    """A write changes the bytes its mask selects and no others."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(2)
    line = 0x15A5A
    await bench.write(line, rng.getrandbits(128))
    masks = [1 << i for i in range(16)] + [WRITE_ALL ^ 1 << i for i in range(16)]
    masks += [rng.randrange(1, WRITE_ALL) for _ in range(32)]
    for mask in masks:
        await bench.write(line, rng.getrandbits(128), mask)
        await bench.read(line)
    await bench.finish()
    assert len(bench.replies) == len(masks)


@cocotb.test()
async def read_starts_at_word(dut) -> None:
    """The chip is asked for the wanted word first, and the reply is in line order anyway."""
    bench = Bench(dut)
    await bench.start()
    line, value = 0x00042, 0xFFEE_DDCC_BBAA_9988_7766_5544_3322_1100
    await bench.write(line, value)
    await bench.drain()
    for word in range(4):
        bench.commands.clear()
        await bench.read(line, word)
        await bench.drain()  # Bench checks that early brings this word and the next
        (read,) = [c for c in bench.commands if c.op == READ]
        assert read.address == (line & 0x3F) << 3 | word << 1
    assert bench.replies == [value] * 4


@cocotb.test()
async def rows_stay_open(dut) -> None:
    """A row is opened once, kept open in each bank, and closed only for another row."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(3)
    banks = [0x00000, 0x00080, 0x20000, 0x20080]
    other_row = 0x00100
    for line in [*banks, *(line + 1 for line in banks), other_row]:
        await bench.poke(line, rng.getrandbits(128))

    await after_refresh(bench)
    for line in banks:
        await bench.read(line)
    await bench.drain()
    assert sorted(ops(bench.commands)) == [ACTIVATE] * 4 + [READ] * 4
    assert {c.bank for c in bench.commands if c.op == ACTIVATE} == {0, 1, 2, 3}

    bench.commands.clear()
    for line in banks:
        await bench.read(line + 1)
    await bench.drain()
    assert ops(bench.commands) == [READ] * 4

    bench.commands.clear()
    await bench.read(other_row)
    await bench.drain()
    assert ops(bench.commands) == [PRECHARGE, ACTIVATE, READ]
    assert {c.bank for c in bench.commands} == {0}
    await bench.finish()


@cocotb.test()
async def open_row_throughput(dut) -> None:
    """In an open row, writes follow each other every 3 clocks, and reads every 4, or 5 if late."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(4)

    async def spacing(mask: int) -> set[int]:
        await after_refresh(bench)
        bench.accepts.clear()
        for line in range(20):
            await bench.request(line, mask=mask, payload=rng.getrandbits(128))
        # The first ones wait for the row.
        steady = bench.accepts[3:]
        await bench.drain()
        return {b - a for a, b in pairwise(steady)}

    assert await spacing(WRITE_ALL) == {3}
    assert await spacing(0) == {4 if TAP < 2 else 5}
    await bench.finish()


@cocotb.test()
async def refreshes_on_time(dut) -> None:
    """Refreshes keep to 7.8 us on average, idle or under load, and do not disturb data."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(5)
    lines = [rng.getrandbits(18) for _ in range(16)]
    for line in lines:
        await bench.write(line, rng.getrandbits(128))

    for loaded in (False, True):
        bench.commands.clear()
        begin = bench.clock
        while bench.clock < begin + 5000:
            if loaded:
                await bench.read(rng.choice(lines))
            else:
                await bench.idle(1)
        elapsed = (bench.clock - begin) * CLK_PERIOD
        refreshes = sum(c.op == REFRESH for c in bench.commands)
        assert refreshes >= elapsed // 7_800_000, f"{refreshes} refreshes, loaded={loaded}"
        # Refreshing far more often than needed would waste bandwidth.
        assert refreshes <= 1.25 * elapsed / 7_800_000, f"{refreshes} refreshes, loaded={loaded}"
    await bench.finish()


@cocotb.test()
async def scanout_line(dut) -> None:
    """Scanout copies 648 pixels to either bank of the line buffer, wrapping at the end of a row."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(6)
    # At the start of a row, across a DRAM row boundary, and past the end of the row
    for n, source in enumerate((0x0000, 0x1230, 0xFFFF)):
        await fill_scan_sources(bench, source, rng)
        await bench.scan(source, bank=n % 2)
        await bench.idle(20)
        assert len(bench.scanned) == SCAN_WORDS, "scanout went on after its acknowledge"
    assert not bench.replies, "scanout answered on the host port"
    await bench.finish()


@cocotb.test()
async def scanout_under_load(dut) -> None:
    """Scanout meets its deadline when every host request is a read that opens a row.

    Host requests must still get their turn.
    """
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(7)
    # Rows of the banks that scanout reads from, but not the rows it reads.
    for line in [0x30000 | row << 8 | half for row in range(4) for half in (0x00, 0x80)]:
        await bench.poke(line, rng.getrandbits(128))
    sources = [0x0000, 0x0480, 0x0833, 0x0CFF]
    for source in sources:
        await fill_scan_sources(bench, source, rng)

    waits = []
    running = True
    half = 0  # Address bit 7, which picks between the two banks

    async def host() -> None:
        n = 0
        while running:
            # In the bank being scanned, and a different row each time
            waits.append(await bench.read(0x30000 | n % 4 << 8 | half))
            n += 1

    traffic = cocotb.start_soon(host())
    scans = []
    for n, source in enumerate(sources):
        half = source & 0x80
        scans.append(await bench.scan(source, bank=n % 2))
    running = False
    await traffic
    dut._log.info("scanout took at most %d clocks of %d", max(scans), SCAN_DEADLINE)
    dut._log.info("%d host reads waited at most %d clocks", len(waits), max(waits))
    # Scanout gets three bursts to each one of the host's.
    share = len(sources) * SCAN_LINES / 3
    assert 0.9 * share <= len(waits) <= 1.15 * share, f"{len(waits)} host reads, expected about {share:.0f}"
    # At most three bursts of scanout and a refresh go first, each opening a row.
    assert max(waits) <= 40, f"a host read waited {max(waits)} clocks"
    await bench.finish()


@cocotb.test()
async def random_traffic(dut) -> None:
    """Random reads and writes, with random pauses, while scanout runs."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(8)
    # Few rows in every bank, so that row hits, misses and conflicts all happen
    lines = [
        bank << 17 | half << 7 | row << 8 | column
        for bank in (0, 1) for half in (0, 1) for row in (0x40, 0x41, 0x42) for column in range(4)
    ]
    for line in lines:
        await bench.poke(line, rng.getrandbits(128))
    sources = [0x0000, 0x0855]
    for source in sources:
        await fill_scan_sources(bench, source, rng)

    running = True

    async def scanout() -> None:
        n = 0
        while running:
            await bench.scan(sources[n % 2], bank=n % 2)
            await bench.idle(rng.randrange(1, 400))
            n += 1

    scanner = cocotb.start_soon(scanout())
    for _ in range(3000):
        mask = rng.choice([0, 0, WRITE_ALL, rng.randrange(1, WRITE_ALL)])
        await bench.request(
            rng.choice(lines), mask=mask, payload=rng.getrandbits(128), word=rng.randrange(4)
        )
        if rng.random() < 0.3:
            await bench.idle(rng.randrange(1, 12))
    running = False
    await scanner
    await bench.finish()
    assert len(bench.replies) > 1000


@cocotb.test()
async def reset_drops_reads(dut) -> None:
    """Reset abandons reads under way, sets the chip up again, and then works as before."""
    bench = Bench(dut)
    await bench.start()
    rng = random.Random(9)
    lines = [0x00000, 0x00080, 0x20000]  # Leaves rows open in three banks
    for line in lines:
        await bench.write(line, rng.getrandbits(128))
    await bench.drain()

    # At the accept, with the command on its way, and with the burst on the pins
    for clocks in (0, 2, 5):
        await bench.read(lines[0])
        await bench.idle(clocks)
        assert bench.pending, "the read was answered before the reset"
        await bench.reset()
        await bench.wait_initialized()  # Bench fails on an answer to a dropped read
        assert [c.op for c in bench.commands] == [PRECHARGE, *[REFRESH] * 8, MODE_SET]
        for line in lines:
            await bench.read(line)
        await bench.drain()
    await bench.finish()
    assert len(bench.replies) == 9
