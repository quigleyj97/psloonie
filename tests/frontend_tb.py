"""Test the frontend with its bus and line cache.

Bench models posted stores at issue, checks data and ordering each clock,
and verifies memory in finish().
"""

import random
from dataclasses import dataclass

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly
from line_cache_tb import JUNK, Lines, masked, merge, word_of

BIOS = 0x1FC0_0000
PAD = 0x1F80_0000
DEVICE = 0x1F80_1000
CODE = 0x1000
PARK = BIOS + 0x3F00  # Avoid cache conflicts with test code
WORDS = 4096  # Instruction cache entries
WAY = 4 * WORDS  # Bytes between addresses with the same index
RAM_SIZE = 0x20_0000  # Four mirrors


def place(address: int) -> int:
    """Map BIOS and mirrored RAM addresses to SDRAM."""
    return 0x38_0000 | address & 0x7_FFFF if address >> 19 == BIOS >> 19 else address & RAM_SIZE - 1


@dataclass
class Access:
    """One CPU data access. Zero lanes and rd mean idle."""

    address: int = 0
    data: int = 0
    lanes: int = 0
    rd: int = 0
    cached: int = 1
    isolated: int = 0

    @property
    def in_ram(self) -> bool:
        return self.address >> 23 == 0

    @property
    def in_pad(self) -> bool:
        return self.address >> 10 == PAD >> 10 and bool(self.cached) and not self.isolated


IDLE = Access()


def store(address: int, data: int, lanes: int = 0xF, **options: int) -> Access:
    return Access(address, data, lanes, **options)


def load(address: int, **options: int) -> Access:
    return Access(address, rd=1, **options)


@dataclass
class Burst:
    """Pending memory burst."""

    wait: int  # Clocks remaining
    lead: int  # Clocks from early to done, or 0 to disable early


class Bench:
    """Coroutines start and return just after a falling clock edge."""

    def __init__(self, dut, *, seed: int = 0) -> None:
        self.dut = dut
        self.rng = random.Random(seed)
        self.driven: dict[str, int] = {}
        self.memory = Lines()
        self.expected = Lines()  # Includes outstanding posted stores
        self.pad: dict[int, int] = {}
        self.burst: Burst | None = None
        self.stalled = False  # Block memory responses
        self.slowest = 0  # Maximum random delay in clocks
        self.leads: tuple[int, ...] = (0,)  # Possible Burst.lead values

        self.pc = BIOS
        self.access = IDLE
        self.under_way = IDLE  # Previous step's access
        self.tick = 1
        self.hold = 0
        self.dma: tuple[int, int, int] | None = None  # Address, lanes, data
        self.dma_busy = 0

        self.stepped = False
        self.idle = False  # Line cache idle last clock
        self.now = place(BIOS)  # Pending fetch address
        self.seen: list[int] = []  # Valid instruction values since fetch issue
        self.load_value: int | None = None  # Expected load result
        self.loading = False
        self.behind = 0  # Posted stores awaiting bus ack
        self.strict: Access | None = None  # Pending uncached store
        self.counts = dict.fromkeys(("steps", "fetches", "early", "devices", "dma_reads", "dma_writes"), 0)
        self.deepest = 0

    async def start(self) -> None:
        """Start the clock, reset and wait for the first step."""
        Clock(self.dut.clk, 28_572, unit="ps").start()  # 35 MHz
        self._drive(pc=0, da=0, dw=0, lanes=0, rd=0, cached=0, isolated=0, dma_ma=0, dma_we=0, dma_mw=0)
        await FallingEdge(self.dut.clk)
        await self.reset()

    async def reset(self) -> int:
        """Pulse reset for one clock and return the wait until the first step.

        Reset drops uncommitted stores.
        """
        self.loading, self.strict, self.behind = False, None, 0
        self.burst, self.dma, self.dma_busy = None, None, 0
        self._answer()
        self._drive(reset=1, tick=0, hold=0, dma_busy=0, dma_req=0)
        await FallingEdge(self.dut.clk)
        self._drive(reset=0)
        self.expected = Lines(self.memory)
        self.now = place(BIOS)
        self.seen = [self.value(self.now)]
        return await self.step(BIOS)

    # Signals

    def _drive(self, **values: int) -> None:
        """Drive only changed inputs."""
        for name, value in values.items():
            if self.driven.get(name) != value:
                self.driven[name] = value
                getattr(self.dut, name).value = value

    def _answer(self, *, taken: int = 0, done: int = 0, early: int = 0, reply: tuple[int, ...] = JUNK) -> None:
        self._drive(taken=taken, done=done, early=early, reply=sum(word << 32 * i for i, word in enumerate(reply)))

    def _serve(self) -> None:
        """Serve one memory cycle. Invalidate reply after done."""
        dut = self.dut
        self._answer()
        if dut.valid.value != 1:
            return
        mask = int(dut.mask.value)
        if self.burst is None:
            lead = 0 if mask else self.rng.choice(self.leads)
            self.burst = Burst(self.rng.randint(lead, max(lead, self.slowest)), lead)
        if self.stalled:
            return
        burst, line = self.burst, int(dut.line.value)
        last = burst.wait == 0
        if mask:
            if last:
                self.memory[line] = merge(self.memory[line], masked(dut.payload.value, mask), mask)
                self._answer(taken=1)
        else:
            # Two words at early, three a clock later, all four at done.
            count = 4 if last else min(3, 2 + burst.lead - burst.wait) if burst.wait <= burst.lead else 0
            first = int(dut.first_word.value)
            there = [(first + i) % 4 for i in range(count)]
            value = self.memory[line]
            reply = tuple(word_of(value, i) if i in there else JUNK[i] for i in range(4))
            self._answer(done=last, early=0 < burst.wait == burst.lead, reply=reply)
        burst.wait -= 1
        if last:
            self.burst = None

    async def clock(self) -> None:
        """Drive and check one clock cycle."""
        access = self.access
        self._serve()
        self._drive(
            tick=self.tick, hold=self.hold, pc=self.pc, da=access.address, dw=access.data, lanes=access.lanes,
            rd=access.rd, cached=access.cached, isolated=access.isolated,
            dma_busy=self.dma_busy, dma_req=int(self.dma is not None),
        )
        address, lanes, data = self.dma or (0, 0, 0)
        self._drive(dma_ma=address, dma_we=lanes, dma_mw=data)
        await ReadOnly()
        self._check()
        await FallingEdge(self.dut.clk)

    # Checks

    def value(self, place: int) -> int:
        return word_of(self.expected[place >> 4], place >> 2 & 3)

    def _change(self, place: int, data: int, lanes: int) -> None:
        """Apply a store. An overlapping fetch may see either value."""
        shift = place & 0xC
        line = place >> 4
        self.expected[line] = merge(self.expected[line], data << 8 * shift, lanes << shift)
        if self.now >> 2 == place >> 2:
            self.seen.append(self.value(self.now))

    def _check(self) -> None:
        dut = self.dut
        self.idle = dut.idle.value == 1
        if dut.ack.value == 1:
            self._check_ack()
        if dut.device.value == 1:
            self.counts["devices"] += 1
            assert not self.behind, "a device access went ahead of a store"
            self.load_value = ~self.under_way.address & 0xFFFF_FFFF
        self.stepped = dut.step.value == 1
        if self.stepped:
            assert self.tick and not self.hold and not self.dma_busy, "stepped while it should wait"
            self._check_step()

    def _check_ack(self) -> None:
        dut = self.dut
        place, lanes = int(dut.ma.value), int(dut.we.value)
        data = int(dut.mw.value) if lanes else 0  # Undefined before the first store
        if dut.dma_ack.value == 1:
            assert not self.behind, "DMA went ahead of a store"
            assert self.dma is not None, "an acknowledge without a DMA request"
            assert (place, lanes) == self.dma[:2]
            if lanes:
                self.counts["dma_writes"] += 1
                self._change(place, data, lanes)
            else:
                self.counts["dma_reads"] += 1
                assert dut.mr.value == self.value(place), f"DMA read a stale word at {place:06x}"
            self.dma = None
        elif dut.fetch_ack.value == 1:
            assert not self.behind, "a fetch went ahead of a store"
            assert place >> 2 == self.now >> 2, f"fetched {place:06x}, expected {self.now:06x}"
            self.counts["fetches"] += 1
            self.counts["early"] += dut.early.value == 1
        elif not lanes:
            assert not self.behind, "a load went ahead of a store"
            self.load_value = self.value(place)
        elif self.strict and dut.data_ack.value == 1:
            assert not self.behind, "an uncached store went ahead of others"
            self._change(place, data, lanes)
            self.strict = None
        else:
            self.behind -= 1
            assert self.behind >= 0, "a store reached memory twice"

    def _check_step(self) -> None:
        dut, access = self.dut, self.access
        insn = int(dut.insn.value)
        assert insn in self.seen, (
            f"ran {insn:08x} at {self.now:06x}, expected {self.seen[-1]:08x} (step {self.counts['steps']})"
        )
        if self.loading:
            got = dut.load_data.value
            assert got == self.load_value, (
                f"loaded {got} at {self.under_way.address:08x}, expected {self.load_value:032b}"
            )
        assert not self.strict, "the CPU went on past an uncached store"
        self.counts["steps"] += 1
        self.now = place(self.pc)
        self.seen = [self.value(self.now)]
        self.under_way = access
        self.loading = bool(access.rd)
        self.load_value = None
        if access.isolated:
            self.load_value = 0
        elif access.in_pad:
            index = access.address >> 2 & 0xFF
            if access.rd:
                self.load_value = self.pad[index]
            elif access.lanes:
                self.pad[index] = merge(self.pad.get(index, 0), access.data, access.lanes)
        elif access.lanes and access.in_ram:
            if access.cached:
                self.behind += 1
                self.deepest = max(self.deepest, self.behind)
                self._change(place(access.address), access.data, access.lanes)
            else:
                self.strict = access

    # CPU

    async def step(self, pc: int, access: Access = IDLE) -> int:
        """Issue a fetch and data access. Return stall cycles."""
        self.pc, self.access = pc, access
        clocks = 0
        await self.clock()
        while not self.stepped:
            clocks += 1
            assert clocks < 2 * WORDS, f"stuck before the fetch from {pc:08x}"
            await self.clock()
        return clocks

    async def run(self, pc: int, count: int = 1) -> int:
        """Run sequential instructions and return the bus fetch count."""
        await self.step(pc)
        before = self.counts["fetches"]
        for n in range(1, count):
            await self.step(pc + 4 * n)
        await self.step(PARK)  # Consume the last instruction
        return self.counts["fetches"] - before

    async def wait(self, clocks: int) -> None:
        """Vary CPU outputs while the frontend must ignore them."""
        self.hold = 1
        for _ in range(clocks):
            self.pc = CODE + 4 * self.rng.randrange(WORDS)
            self.access = store(self.rng.choice([CODE, PAD]) + 4 * self.rng.randrange(8), self.rng.getrandbits(32))
            await self.clock()
        self.hold = 0

    async def settle(self) -> None:
        """Wait for stores and refills to finish."""
        for _ in range(500):
            await self.wait(1)
            if self.idle and not self.behind and not self.strict:
                await self.wait(5)
                return
        raise AssertionError("never went idle")

    async def finish(self) -> None:
        """Drain stores and verify memory."""
        await self.step(PARK)
        await self.settle()
        for line, value in self.expected.items():
            assert self.memory[line] == value, f"line {line:05x}: {self.memory[line]:032x}, expected {value:032x}"

    # DMA

    async def transfer(self, *words: tuple[int, int, int]) -> None:
        """Hold the CPU for DMA transfers of (address, lanes, data). Zero lanes read."""
        self.dma_busy = 1
        for word in words:
            self.dma = word
            while self.dma:
                await self.clock()
        self.dma_busy = 0


@cocotb.test()
async def miss_copies_line(dut) -> None:
    """One fetch fills the line. Subsequent hits run without stalls."""
    bench = Bench(dut)
    await bench.start()
    for word in range(4):
        line = CODE + 16 * word
        assert await bench.run(line + 4 * word) == 1
        await bench.settle()
        assert await bench.run(line, 4) == 0
    assert await bench.run(CODE + 0x400, 64) == 16
    assert await bench.run(CODE + 0x400, 64) == 0
    assert [await bench.step(CODE + 0x400 + 4 * n) for n in range(64)] == [0] * 64
    await bench.finish()


@cocotb.test()
@cocotb.parametrize(lead=[0, 1, 2, 3])
async def last_word_of_refill(dut, lead: int) -> None:
    """Check the last refill word across delays from early to done."""
    bench = Bench(dut)
    await bench.start()
    bench.leads = (lead,)
    for word in range(4):
        line = CODE + 16 * word
        assert await bench.run(line + 4 * word) == 1
        await bench.settle()
        assert await bench.run(line, 4) == 0, "a word was not copied"
    # Read during refill.
    await bench.run(CODE + 0x100, 64)
    await bench.settle()
    await bench.run(CODE + 0x100, 64)
    assert (bench.counts["early"] > 0) == (lead > 0)
    await bench.finish()


@cocotb.test()
async def copies_only_current_words(dut) -> None:
    """A partial line cache hit fills only the valid word."""
    bench = Bench(dut)
    await bench.start()
    other_line = CODE + 0x8000  # Same line cache index
    for word in range(4):
        await bench.run(other_line + 16 * word)
        await bench.step(PARK, store(CODE + 20 * word, 0x1234_5678))
        await bench.settle()
        assert await bench.run(CODE + 20 * word) == 1
        await bench.settle()
        assert await bench.run(CODE + 16 * word, 4) == 1, "the other three come with one more fetch"
    await bench.finish()


@cocotb.test()
async def addresses(dut) -> None:
    """Tags distinguish RAM from BIOS and respect 2 MiB RAM mirrors."""
    bench = Bench(dut)
    await bench.start()
    alike = [CODE, *(CODE ^ 1 << bit for bit in range(14, 21)), BIOS + CODE, BIOS + CODE + 0x4000]
    for address in alike + alike:  # Same index, different tags
        assert await bench.run(address) == 1, f"{address:08x} hit the entry of another address"
        await bench.settle()
    for mirror in range(1, 4):
        assert await bench.run(BIOS + CODE) == 1
        await bench.settle()
        assert await bench.run(CODE + mirror * RAM_SIZE) == 1
        await bench.settle()
        assert await bench.run(CODE, 4) == 0, "RAM's copies are the same memory"
        await bench.step(PARK, store(CODE + mirror * RAM_SIZE, mirror))
        await bench.settle()
        assert await bench.run(CODE, 4) == 1, "a store to a copy of RAM must be seen"
    await bench.finish()


@cocotb.test()
async def stores_evict_only_their_word(dut) -> None:
    """Only the stored word needs a refetch, even for byte stores."""
    bench = Bench(dut)
    await bench.start()

    async def dma_store(address: int) -> None:
        await bench.transfer((address, 0xF, 0x1111_1111))

    async def cpu_store(address: int) -> None:
        await bench.step(PARK, store(address, 0x2222_2222))

    async def uncached_store(address: int) -> None:
        await bench.step(PARK, store(address, 0x3333_3333, cached=0))

    async def byte_store(address: int) -> None:
        await bench.step(PARK, store(address, 0x4444_4444, lanes=0b0100))

    async def isolated_store(address: int) -> None:
        await bench.step(PARK, store(address, 0x5555_5555, isolated=1))

    for change in (dma_store, cpu_store, uncached_store, byte_store):
        await bench.run(CODE, 64)
        await bench.settle()
        for bit in range(14, 21):
            await change(CODE + 0x10 ^ 1 << bit)
        await change(CODE + 0x100 + WAY)
        await bench.settle()
        assert await bench.run(CODE, 64) == 0, f"{change.__name__} to other addresses evicted something"
        await change(CODE + 0x24)
        await bench.settle()
        assert await bench.run(CODE, 64) == 1, change.__name__
        await bench.settle()
    # Isolated stores evict by index and bypass RAM.
    await isolated_store(CODE + 0x24 + WAY)
    await bench.settle()
    assert await bench.run(CODE, 64) == 1
    await bench.finish()


@cocotb.test()
async def runs_code_just_stored(dut) -> None:
    """Fetches after a store must see the new instruction."""
    bench = Bench(dut)
    await bench.start()
    target = CODE + 0x48
    for cached, steps_between, clocks_between, in_line in [
        (cached, steps, clocks, in_line)
        for cached in (1, 0) for steps in range(4) for clocks in range(4) for in_line in (0, 1)
    ]:
        await bench.run(CODE, 64)
        await bench.settle()
        # Vary whether the preceding fetch targets the same line.
        await bench.run(CODE + 0x44 if in_line else CODE)
        await bench.step(CODE, store(target, bench.rng.getrandbits(32), cached=cached))
        await bench.wait(clocks_between)
        for n in range(steps_between):
            await bench.step(CODE + 4 * n)
        await bench.step(target)
        await bench.step(target + 4)
        await bench.step(target)
        await bench.step(PARK)
    # Only an in-flight fetch may see the pre-DMA value.
    for _ in range(4):
        await bench.step(target)
        await bench.transfer((target, 0xF, bench.rng.getrandbits(32)))
        await bench.step(target)
        await bench.step(PARK)
    await bench.finish()


@cocotb.test()
async def four_stores_wait(dut) -> None:
    """Four stores can issue back to back. A full queue stalls the CPU."""
    bench = Bench(dut)
    await bench.start()
    await bench.run(CODE, 64)
    await bench.settle()
    await bench.step(CODE)
    clocks = [await bench.step(CODE + 4 + 4 * n, store(0x2000 + 4 * n, n)) for n in range(4)]
    assert clocks == [0] * 4
    await bench.settle()

    bench.stalled = True
    for n in range(7):  # Three lines in the line cache, four stores in the frontend
        assert await bench.step(CODE + 4 * n, store(0x3000 + 16 * n, n)) == 0 or n > 3
    bench.pc, bench.access = CODE + 0x40, IDLE
    for _ in range(20):
        await bench.clock()
        assert not bench.stepped, "went on with four stores under way"
    assert bench.behind == bench.deepest == 4
    bench.stalled = False
    assert await bench.step(CODE + 0x40) < 5
    await bench.finish()


@cocotb.test()
async def uncached_stores_wait(dut) -> None:
    """The CPU waits for the uncached store and all earlier stores."""
    bench = Bench(dut)
    await bench.start()
    await bench.run(CODE, 64)
    await bench.settle()
    bench.stalled = True
    for n in range(5):
        await bench.step(CODE + 4 * n, store(0x3000 + 16 * n, n))
    await bench.step(CODE + 0x20, store(0x3100, 0x1234_5678, cached=0))
    bench.pc, bench.access = CODE + 0x24, IDLE
    for _ in range(20):
        await bench.clock()
        assert not bench.stepped
    bench.stalled = False
    await bench.step(CODE + 0x24)
    assert bench.expected[0x310] & 0xFFFF_FFFF == 0x1234_5678
    await bench.finish()


@cocotb.test()
async def scratchpad(dut) -> None:
    """Scratchpad byte writes and reads use no bus cycles or stalls."""
    bench = Bench(dut)
    await bench.start()
    await bench.run(CODE, 1)
    await bench.settle()
    await bench.step(CODE)
    before = bench.counts | {"steps": 0}
    words = range(256)
    waits = [await bench.step(CODE, store(PAD + 4 * n, bench.rng.getrandbits(32))) for n in words]
    for n in words:
        lanes = bench.rng.randrange(16)
        waits.append(await bench.step(CODE, store(PAD + 4 * n, bench.rng.getrandbits(32), lanes)))
    # Isolated stores leave the scratchpad unchanged.
    waits.append(await bench.step(CODE, store(PAD, 0x1111_1111, isolated=1)))
    waits += [await bench.step(CODE, load(PAD + 4 * n)) for n in words]
    waits.append(await bench.step(CODE))
    assert waits == [0] * len(waits)
    assert bench.counts | {"steps": 0} == before
    for access in (store(PAD + 4, 0x2222_2222, cached=0), load(PAD + 4, cached=0), store(PAD + 0x400, 3), load(PAD + 4)):
        await bench.step(CODE, access)
    await bench.step(CODE)
    assert bench.counts["devices"] == before["devices"] + 3
    await bench.finish()


@cocotb.test()
async def results_wait_for_the_cpu(dut) -> None:
    """Instructions and load results survive CPU stalls."""
    bench = Bench(dut)
    await bench.start()
    bench.slowest = 3
    await bench.step(CODE, store(PAD, 0x1234_5678))
    accesses = [load(PAD), load(0x2000), load(DEVICE), load(0x2000, isolated=1), store(0x2004, 5), IDLE]
    for access in accesses:
        for pc in (CODE, CODE + 0x20, CODE + 0x1000):
            await bench.step(pc, access)
            await bench.wait(20)
            await bench.step(pc + 4, access)
            bench.tick, bench.access = 0, store(PAD, 0)
            for _ in range(20):
                await bench.clock()
            bench.tick = 1
            await bench.step(pc + 8, access)
            await bench.transfer((0x6000, 0xF, 1), (0x6000, 0, 0))
    await bench.step(CODE)
    await bench.finish()


@cocotb.test()
async def reset_empties_cache(dut) -> None:
    """Reset drops pending stores and stalls the CPU until all tags clear."""
    bench = Bench(dut)
    await bench.start()
    places = [0, WAY - 16, CODE]  # First, last and interior lines
    for address in places:
        await bench.run(address, 4)
        assert await bench.run(address, 4) <= 1  # The first word is copied last.
        await bench.settle()
        assert await bench.run(address, 4) == 0
    bench.stalled = True
    for n in range(6):
        await bench.step(CODE, store(0x3000 + 16 * n, n))
    assert bench.behind

    # Change memory to expose stale hits after reset.
    for address in places:
        bench.memory[address >> 4] = bench.rng.getrandbits(128)
    bench.stalled = False
    assert await bench.reset() >= WORDS
    for address in places:
        assert await bench.run(address, 4) == 1
        await bench.settle()
    # Reset during a miss.
    bench.leads, bench.slowest = (2,), 10
    for clocks in range(16):
        await bench.step(0x9000 + 16 * clocks)
        await bench.wait(clocks)
        if clocks % 5 == 0:
            await bench.reset()
    await bench.finish()


@cocotb.test()
@cocotb.parametrize(seed=[1, 2])
async def random_program(dut, seed: int) -> None:
    """Force cache conflicts while the CPU and DMA rewrite code."""
    bench = Bench(dut, seed=seed)
    await bench.start()
    rng = bench.rng
    for n in range(4):
        await bench.step(PARK, store(PAD + 4 * n, rng.getrandbits(32)))

    def anywhere() -> int:
        """Sample five RAM blocks, BIOS, scratchpad or a device."""
        kind, word = rng.randrange(24), 4 * rng.randrange(32)
        if kind < 3:
            return (DEVICE, BIOS, PAD)[kind] + word % (16 if kind != 1 else 128)
        return WAY * rng.randrange(5) + rng.choice([0, 0, 0, RAM_SIZE]) + word

    def next_access(pc: int) -> Access:
        kind = rng.randint(1, 2) if bench.counts["steps"] // 500 % 3 == 0 else rng.randrange(6)
        data, cached = rng.getrandbits(32), int(rng.randrange(16) != 0)
        if kind == 0:
            return load(anywhere(), cached=cached, isolated=int(rng.randrange(16) == 0))
        if kind == 1:  # Overwrite the next fetch line
            return store(pc & ~0xF | 4 * rng.randrange(4), data, cached=cached)
        if kind == 2:
            return store(anywhere(), data, rng.randrange(1, 16), cached=cached)
        if kind == 3:
            return store(anywhere(), data, cached=cached, isolated=int(rng.randrange(4) == 0))
        return IDLE

    last_store = rewritten = 0
    pc, access = 0, IDLE
    bench.leads = (0, 1, 2, 3)
    while bench.counts["steps"] < 12_000:
        steps = bench.counts["steps"]
        bench.slowest = 0 if steps // 1000 % 3 == 0 else 12
        bench.tick = int(rng.randrange(1 + steps // 2000 % 3) == 0)
        if bench.dma_busy:
            if not bench.dma:
                if rng.randrange(4) == 0:
                    bench.dma_busy = 0
                elif rng.randrange(3):
                    lanes = 0 if rng.randrange(4) == 0 else 0xF
                    bench.dma = (WAY * rng.randrange(5) + 4 * rng.randrange(32), lanes, rng.getrandbits(32))
        elif rng.randrange(8 if steps // 1000 % 2 else 64) == 0:
            bench.dma_busy = 1
        bench.pc, bench.access = pc, access
        await bench.clock()
        if not bench.stepped:
            continue
        if access.lanes and access.in_ram and not access.isolated:
            last_store = access.address
        kind = rng.randrange(8)
        if kind == 0 or (pc + 4) & 0x3F80:
            pc = anywhere() & ~3
        elif kind == 1:
            pc = last_store
            rewritten += 1
        elif kind == 2:
            pc = pc & ~0xF | 4 * rng.randrange(4)
        else:
            pc += 4
        if pc >> 12 == DEVICE >> 12 or pc >> 10 == PAD >> 10:
            pc = last_store
        access = next_access(pc)
    dut._log.info("%s, %d jumps to the last store", bench.counts, rewritten)
    assert bench.deepest == 4
    assert min(bench.counts.values()) > 100, f"too little of something: {bench.counts}"
    assert rewritten > 1000
    bench.tick = 1
    while bench.dma:
        await bench.clock()
    bench.dma_busy = 0
    await bench.finish()
