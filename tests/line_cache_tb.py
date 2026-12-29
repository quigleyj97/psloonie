"""cocotb tests for rtl/line_cache.vhdl.

Bench plays the memory behind the cache, which answers after random waits, and
keeps a copy of what every line should hold. It checks each read against that,
and `finish` checks what reached memory. So each test covers all of that, on
top of what it asserts itself.
"""

import hashlib
import random
from dataclasses import dataclass

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly
from cocotb.types import LogicArray

WRITE_ALL = 0xFFFF
ENTRIES = 2048
WAY = ENTRIES * 16  # Bytes. Addresses this far apart share an entry of the CPU's cache.
ROW = 2048  # Bytes from one row of VRAM to the next
JUNK = (0xBAD0_BAD0, 0xBAD1_BAD1, 0xBAD2_BAD2, 0xBAD3_BAD3)


class Lines(dict[int, int]):
    """Memory by line number. Lines never written hold a value of their own."""

    def __missing__(self, line: int) -> int:
        return int.from_bytes(hashlib.blake2b(line.to_bytes(4, "little"), digest_size=16).digest(), "little")


def merge(old: int, new: int, mask: int) -> int:
    """Return `old` with the bytes that `mask` selects taken from `new`."""
    for i in range(16):
        if mask >> i & 1:
            old = old & ~(0xFF << 8 * i) | new & (0xFF << 8 * i)
    return old


def masked(payload: LogicArray, mask: int) -> int:
    """Return the bytes that `mask` selects, and zeros for the others, which may be undefined."""
    return sum(int(payload[8 * i + 7 : 8 * i]) << 8 * i for i in range(16) if mask >> i & 1)


def word_of(line: int, word: int) -> int:
    return line >> 32 * word & 0xFFFF_FFFF


@dataclass
class Burst:
    """A request to the memory. Reads have an empty mask."""

    line: int
    mask: int
    payload: int
    first_word: int
    wait: int = 0  # Clocks until it ends
    lead: int = 0  # How long before the end of a read early comes, or 0 for not at all


class Bench:
    """Drives the cache and the memory behind it.

    Coroutines must be called just after a falling edge of clk, and return just
    after one. Requests made one after the other leave no clock between them.
    """

    def __init__(self, dut, *, video: int = 0, seed: int = 0) -> None:
        self.dut = dut
        self.video = video
        self.rng = random.Random(seed)
        self.memory = Lines()
        self.expected = Lines()
        self.bursts: list[Burst] = []
        self.burst: Burst | None = None  # The one under way
        self.stalled = False  # Set to keep the memory from answering
        self.slowest = 0  # The most clocks a burst may take
        self.leads: tuple[int, ...] = (0,)  # Choices for Burst.lead
        self.early_reads = 0

    async def start(self) -> None:
        """Start the clock and reset. Returns once the cache is ready."""
        dut = self.dut
        Clock(dut.clk, 28_572, unit="ps").start()  # 35 MHz
        dut.video.value = self.video
        dut.req.value = 0
        dut.addr.value = 0
        dut.we.value = 0
        dut.wd.value = 0
        dut.reset.value = 1
        self._answer()
        for _ in range(2):
            await FallingEdge(dut.clk)
        dut.reset.value = 0
        cocotb.start_soon(self._serve())
        await self.settle()

    async def reset(self) -> None:
        """Reset for one clock. Bytes that have not reached memory are lost."""
        self.dut.reset.value = 1
        await FallingEdge(self.dut.clk)
        self.dut.reset.value = 0
        self.burst = None
        self.expected = Lines(self.memory)

    # Memory

    def _answer(self, *, taken: int = 0, done: int = 0, early: int = 0, reply: tuple[int, ...] = JUNK) -> None:
        self.dut.taken.value = taken
        self.dut.done.value = done
        self.dut.early.value = early
        self.dut.reply.value = sum(word << 32 * i for i, word in enumerate(reply))

    async def _serve(self) -> None:
        dut = self.dut
        while True:
            await FallingEdge(dut.clk)
            self._answer()
            if dut.valid.value != 1:
                assert self.burst is None or dut.reset.value == 1, "a request was dropped before its answer"
                continue
            mask = int(dut.mask.value)
            seen = Burst(
                int(dut.line.value), mask, masked(dut.payload.value, mask), int(dut.first_word.value)
            )
            if self.burst is None:
                self.burst = seen
                self.bursts.append(seen)
                if not mask:
                    seen.lead = self.rng.choice(self.leads)
                seen.wait = self.rng.randint(seen.lead, max(seen.lead, self.slowest))
            burst = self.burst
            assert (seen.line, seen.mask, seen.payload, seen.first_word) == (
                burst.line, burst.mask, burst.payload, burst.first_word
            ), "a request changed before its answer"
            if self.stalled:
                continue
            if burst.mask:
                if burst.wait == 0:
                    self._answer(taken=1)
                    self.memory[burst.line] = merge(self.memory[burst.line], burst.payload, burst.mask)
            else:
                self._answer(done=burst.wait == 0, early=0 < burst.wait == burst.lead, reply=self._arrived(burst))
            if burst.wait == 0:
                self.burst = None
            burst.wait -= 1

    def _arrived(self, burst: Burst) -> tuple[int, ...]:
        """Return a read's line as far as it is in: two words along with early, then one more per clock."""
        count = 4 if burst.wait == 0 else 2 + burst.lead - burst.wait if burst.wait <= burst.lead else 0
        there = [(burst.first_word + i) % 4 for i in range(count)]
        value = self.memory[burst.line]
        return tuple(word_of(value, i) if i in there else JUNK[i] for i in range(4))

    # Requests

    async def request(self, addr: int, we: int = 0, wd: int = 0) -> int:
        """Make a request, and return how many clocks it waited for its acknowledge."""
        dut = self.dut
        dut.req.value = 1
        dut.addr.value = addr
        dut.we.value = we
        dut.wd.value = wd
        clocks = 0
        await ReadOnly()
        while dut.ack.value != 1:
            await FallingEdge(dut.clk)
            await ReadOnly()
            clocks += 1
            assert clocks < 2 * ENTRIES, f"request for {addr:06x} was never acknowledged"
        line = addr >> 4
        if we:
            self.expected[line] = merge(self.expected[line], wd, we)
        else:
            self._check_read(addr)
        await FallingEdge(dut.clk)
        dut.req.value = 0
        dut.we.value = 0
        return clocks

    def _check_read(self, addr: int) -> None:
        dut = self.dut
        value = self.expected[addr >> 4]
        word = addr >> 2 & 3
        assert dut.rd.value == word_of(value, word), (
            f"read {int(dut.rd.value):08x} at {addr:06x}, expected {word_of(value, word):08x}"
        )
        current = int(dut.line_valid.value)
        assert current >> word & 1, "the word that was read is not marked current"
        if self.video:
            assert current == 0b1111, f"line_valid={current:04b} on the VRAM cache"
        if dut.early.value == 1:
            self.early_reads += 1
            current = 1 << word | 1 << (word + 1) % 4  # The others are still to come.
        for i in range(4):
            if current >> i & 1:
                assert dut.line_words.value[32 * i + 31 : 32 * i] == word_of(value, i), (
                    f"word {i} of line_words is stale at {addr:06x}"
                )

    async def read(self, addr: int) -> int:
        return await self.request(addr)

    async def store(self, addr: int, data: int, lanes: int = 0xF) -> int:
        """Store bytes of one word, with the word on every bank as the CPU's port has it."""
        return await self.request(addr, lanes << (addr & 0xC), sum(data << 32 * i for i in range(4)))

    async def store_line(self, addr: int, mask: int = WRITE_ALL) -> int:
        """Store random bytes into a line."""
        return await self.request(addr, mask, self.rng.getrandbits(128))

    async def read_hits(self, addr: int) -> bool:
        """Read, and return whether that took no read from the memory."""
        count = self.fetches()
        await self.read(addr)
        return self.fetches() == count

    def fetches(self) -> int:
        """Return how many lines were read from the memory so far."""
        return sum(not burst.mask for burst in self.bursts)

    async def wait(self, clocks: int) -> None:
        for _ in range(clocks):
            await FallingEdge(self.dut.clk)

    async def settle(self) -> None:
        """Wait until the cache has nothing left to do, and forget the requests it made so far."""
        for _ in range(2 * ENTRIES):
            await ReadOnly()
            idle = self.dut.idle.value == 1
            await FallingEdge(self.dut.clk)
            if idle:
                self.bursts.clear()
                return
        raise AssertionError("the cache never went idle")

    async def finish(self) -> None:
        """Settle, then compare memory to what it should hold."""
        await self.settle()
        for line, value in self.expected.items():
            got = self.memory[line]
            assert got == value, f"line {line:05x} holds {got:032x}, expected {value:032x}"


def order(bench: Bench) -> list[tuple[str, int]]:
    """Return the kind and line of each request to the memory so far."""
    return [("write" if burst.mask else "read", burst.line) for burst in bench.bursts]


@cocotb.test()
@cocotb.parametrize(video=[0, 1])
async def miss_fills_line(dut, video: int) -> None:
    """A miss fetches the line once, wanted word first. Its other words then hit."""
    bench = Bench(dut, video=video)
    await bench.start()
    for word in range(4):
        addr = 0x2A5000 + 16 * word
        await bench.read(addr + 4 * word)
        (burst,) = bench.bursts
        assert (burst.line, burst.mask, burst.first_word) == (addr >> 4, 0, word)
        for other in range(4):
            assert await bench.read(addr + 4 * other) == 1, "a hit takes one clock"
        assert len(bench.bursts) == 1
        assert dut.line_valid.value == 0b1111
        await bench.settle()
    await bench.finish()


@cocotb.test()
async def early_word_ends_the_wait(dut) -> None:
    """A read is acknowledged along with early. The next one has to wait for done."""
    bench = Bench(dut)
    await bench.start()
    bench.slowest = 10
    for n, lead in enumerate((1, 2)):
        bench.leads = (lead,)
        for word in range(4):
            addr = 0x1000 * (n + 1) + 16 * word
            await bench.read(addr + 4 * word)
            assert bench.early_reads == 4 * n + word + 1, "acknowledged only when the whole line was in"
            clocks = await bench.read(addr + 4 * ((word + 3) % 4))  # The word that comes last
            assert clocks >= lead
            assert len(bench.bursts) == 1
            await bench.settle()
    # A store right behind an early word must not be undone by the rest of the line.
    for word in range(4):
        addr = 0x8000 + 16 * word
        await bench.read(addr)
        await bench.store(addr + 4 * word, 0x1234_5678)
        assert await bench.read_hits(addr + 4 * word)
    await bench.finish()


@cocotb.test()
@cocotb.parametrize(video=[0, 1])
async def stores_combine(dut, video: int) -> None:
    """Stores into one line take no waiting, and go to memory in one write once it is full."""
    bench = Bench(dut, video=video)
    await bench.start()
    for n in range(8):
        lanes = 0b1100 if n % 2 else 0b0011
        assert await bench.store(0x4560 + 2 * n & ~3, 0x1111_1111 * (n + 1), lanes) == 0
    await bench.wait(3)
    assert order(bench) == [("write", 0x456)]
    assert bench.bursts[0].mask == WRITE_ALL
    await bench.finish()


@cocotb.test()
async def partial_line_leaves_when_old(dut) -> None:
    """Part of a line waits about 16 clocks for more. Each store starts that wait again."""
    bench = Bench(dut)
    await bench.start()
    for n in range(4):
        await bench.store(0x100, 0xAB << 8 * n, 1 << n)
        await bench.wait(12)
        assert not bench.bursts, "did not wait for more stores"
    await bench.wait(8)
    assert order(bench) == [("write", 0x10)]
    assert bench.bursts[0].mask == 0x000F
    await bench.finish()


@cocotb.test()
async def three_lines_of_stores_wait(dut) -> None:
    """While the memory is busy, three lines are taken at full speed. The fourth has to wait."""
    bench = Bench(dut)
    await bench.start()
    bench.stalled = True
    for line in (1, 2, 3):
        assert await bench.store_line(line << 4) == 0
    fourth = cocotb.start_soon(bench.store_line(4 << 4))
    await bench.wait(50)
    assert not fourth.done()
    assert order(bench) == [("write", 1)]
    # The first is taken in the next clock. In the one after, all move up at once.
    bench.stalled = False
    await bench.wait(3)
    await ReadOnly()
    assert fourth.done(), "the queue did not move up in one clock"
    await bench.wait(20)
    assert order(bench) == [("write", line) for line in (1, 2, 3, 4)]
    await bench.finish()


@cocotb.test()
async def miss_sends_partial_line(dut) -> None:
    """A miss on the line that stores are collecting in sends it off, rather than wait for it to get old."""
    bench = Bench(dut)
    await bench.start()
    await bench.store(0x300, 0x1234_5678)
    assert await bench.read(0x304) <= 8
    assert order(bench) == [("write", 0x30), ("read", 0x30)]
    await bench.finish()


# Lines 1, 2 and 3 are on the bus, queued and in the combiner. A read of line 8
# is unrelated. The others must see the stores, so those go first.
@cocotb.test()
@cocotb.parametrize(
    line=[8, 1, 2, 3],
    mask=[WRITE_ALL, 0x0FF0],
)
async def read_miss_overtakes_writes(dut, line: int, mask: int) -> None:
    """A miss goes ahead of the waiting writes, except up to one of the same line."""
    bench = Bench(dut, video=1)  # Stores claim no entries here, so every read misses.
    await bench.start()
    bench.stalled = True
    for n in (1, 2, 3):
        await bench.store_line(n << 4, mask)
    read = cocotb.start_soon(bench.read(line << 4))
    await bench.wait(10)
    bench.stalled = False
    await read
    ahead = [1] if line == 8 else list(range(1, line + 1))
    await bench.wait(20)
    behind = [n for n in (1, 2, 3) if n not in ahead]
    assert order(bench) == [
        *(("write", n) for n in ahead), ("read", line), *(("write", n) for n in behind)
    ]
    await bench.finish()


@cocotb.test()
async def full_words_claim_entries(dut) -> None:
    """On the CPU's cache a store of a whole word is cached, and part of one only if the word was."""
    bench = Bench(dut)
    await bench.start()
    await bench.store(0x204, 0x1234_5678)
    await bench.settle()
    assert await bench.read_hits(0x204)
    assert dut.line_valid.value == 0b0010, "only the stored word is current"
    await bench.store(0x204, 0xAAAA_AAAA, 0b0110)
    await bench.settle()
    assert await bench.read_hits(0x204)
    await bench.store(0x208, 0xBBBB_BBBB, 0b0110)
    await bench.settle()
    assert not await bench.read_hits(0x208)
    # One that shares the entry takes its place.
    await bench.store(0x204 + WAY, 0x8765_4321)
    await bench.settle()
    assert await bench.read_hits(0x204 + WAY)
    assert await bench.read_hits(0x208), "the entry's other words stay"
    assert not await bench.read_hits(0x204)
    await bench.finish()


@cocotb.test()
async def drawing_keeps_textures(dut) -> None:
    """On the VRAM cache a store updates words that are cached, and never claims an entry."""
    bench = Bench(dut, video=1)
    await bench.start()
    texture = 0x200000
    same_entry = texture + 16 * ROW + 16 * 8  # Row 16 is folded onto address bit 7.
    await bench.read(texture)
    await bench.read(same_entry)
    assert not await bench.read_hits(texture), "the addresses do not share an entry"
    await bench.settle()

    await bench.store_line(same_entry)
    await bench.settle()
    assert await bench.read_hits(texture), "drawing evicted a texture"
    assert not await bench.read_hits(same_entry), "drawing claimed an entry"
    for mask in (WRITE_ALL, 0x00F0, 0x1248):
        await bench.store_line(same_entry, mask)
        await bench.settle()
        for word in range(4):
            assert await bench.read_hits(same_entry + 4 * word), "a store dropped a cached word"
    await bench.finish()


@cocotb.test()
@cocotb.parametrize(video=[0, 1])
async def rows_16_apart(dut, video: int) -> None:
    """Rows of VRAM 16 apart share an entry, unless video spreads them out."""
    bench = Bench(dut, video=video)
    await bench.start()
    addresses = [0x200000 + 16 * ROW * n for n in range(16)]
    for addr in addresses:
        await bench.read(addr)
    hits = [await bench.read_hits(addr) for addr in addresses]
    assert hits == [bool(video)] * 16
    await bench.finish()


@cocotb.test()
async def store_behind_store(dut) -> None:
    """A store sees an entry that the store right before it claimed or took away."""
    bench = Bench(dut)
    await bench.start()
    one, other = 0x100, 0x100 + WAY
    await bench.read(one)
    # Claim the entry for other, then change part of that word.
    await bench.store(other, 0x1122_3344)
    await bench.store(other, 0x5566_5566, 0b0011)
    assert await bench.read_hits(other)
    # Take it away from other, then store into other: one's word must survive that.
    await bench.store(one, 0x99AA_BBCC)
    await bench.store(other, 0xDDEE_DDEE, 0b1100)
    assert await bench.read_hits(one)
    await bench.read(other)
    await bench.finish()


@cocotb.test()
async def reset_empties_cache(dut) -> None:
    """Reset drops waiting stores and all entries. Requests wait until the tags are clear."""
    bench = Bench(dut)
    await bench.start()
    addresses = [0, 0x7FF0, 0x3F1230]  # The first and last entry, and one in between
    for addr in addresses:
        await bench.read(addr)
        assert await bench.read_hits(addr)
    await bench.settle()
    bench.stalled = True
    for line in (0x51, 0x52, 0x53):
        await bench.store_line(line << 4, 0x7FFF)
    await bench.wait(3)
    assert order(bench) == [("write", 0x51)]

    await bench.reset()
    bench.stalled = False
    bench.bursts.clear()
    for addr in addresses:  # A read that still hits would return what was there before.
        bench.memory[addr >> 4] = bench.expected[addr >> 4] = bench.rng.getrandbits(128)
    assert await bench.read(addresses[0]) >= ENTRIES
    for addr in addresses[1:]:
        await bench.read(addr)
    assert order(bench) == [("read", addr >> 4) for addr in addresses]

    await bench.settle()
    await bench.reset()
    assert await bench.store(0x5550, 0x1234_5678) >= ENTRIES - 1
    assert await bench.read_hits(0x5550)
    await bench.finish()


@cocotb.test()
@cocotb.parametrize(video=[0, 1])
async def random_traffic(dut, video: int) -> None:
    """Random reads and stores to few lines, most of which compete for the same entries."""
    bench = Bench(dut, video=video, seed=1)
    await bench.start()
    rng = bench.rng
    bench.leads = (0, 1, 2)
    # Bits of the tag, and of the index with those that video folds into it
    bits = 0x208070 if not video else 0x058290
    reads = hits = 0
    for n in range(12_000):
        bench.slowest = 0 if n // 1000 % 3 == 0 else 12
        addr = rng.getrandbits(22) & (bits | 0xC)
        kind = rng.random()
        if kind < 0.5:
            reads += 1
            hits += await bench.read_hits(addr)
        elif kind < 0.8:
            await bench.store(addr, rng.getrandbits(32), rng.choice([0xF, rng.randrange(1, 16)]))
        else:
            await bench.store_line(addr, rng.choice([WRITE_ALL, rng.randrange(1, WRITE_ALL)]))
        if rng.random() < 0.2:
            await bench.wait(rng.randrange(1, 25))
    dut._log.info("%d reads, %d hits, %d ended by early", reads, hits, bench.early_reads)
    assert bench.early_reads > 300
    assert 0.1 * reads < hits < 0.9 * reads
    await bench.finish()
