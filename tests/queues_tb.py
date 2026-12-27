import random
from collections import deque

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

CAPACITY = 255
ROOM = 32


class Bench:
    def __init__(self, dut) -> None:
        self.dut = dut
        self.words: deque[int] = deque()
        self.rng = random.Random(1)

    async def start(self) -> None:
        self.dut.push.value = self.dut.pop.value = self.dut.value.value = 0
        Clock(self.dut.clk, 10, unit="ns").start()
        await self.reset()

    async def reset(self) -> None:
        await FallingEdge(self.dut.clk)
        self.dut.reset.value = 1
        await FallingEdge(self.dut.clk)
        self.dut.reset.value = 0
        self.words.clear()
        self.check()

    async def step(self, push: bool, pop: bool) -> None:
        value = self.rng.getrandbits(32)
        self.dut.push.value = int(push)
        self.dut.pop.value = int(pop)
        self.dut.value.value = value
        await FallingEdge(self.dut.clk)
        # Both look at how full the queue was before this clock.
        accepted = push and len(self.words) < CAPACITY
        if pop and self.words:
            self.words.popleft()
        if accepted:
            self.words.append(value)
        self.check()

    def check(self) -> None:
        count = len(self.words)
        assert self.dut.valid.value == (count > 0), f"valid with {count} words"
        assert self.dut.ready.value == (count < CAPACITY), f"ready with {count} words"
        assert self.dut.room.value == (count <= CAPACITY - ROOM), f"room with {count} words"
        if count:
            assert int(self.dut.head.value) == self.words[0], f"head with {count} words"


@cocotb.test()
async def fill_and_empty(dut) -> None:
    """Every level on the way up and down, and past both ends."""
    bench = Bench(dut)
    await bench.start()
    for _ in range(3):  # The pointers wrap at another place each time.
        for _ in range(CAPACITY + 3):
            await bench.step(push=True, pop=False)
        assert len(bench.words) == CAPACITY
        await bench.step(push=True, pop=True)  # Full: only the pop counts.
        assert len(bench.words) == CAPACITY - 1
        for _ in range(CAPACITY + 3):
            await bench.step(push=False, pop=True)
        assert not bench.words


@cocotb.test()
async def flow_through(dut) -> None:
    """A word can follow another each clock, however few are in the queue."""
    bench = Bench(dut)
    await bench.start()
    await bench.step(push=True, pop=True)  # Empty: only the push counts.
    assert len(bench.words) == 1
    for level in range(1, 4):
        for _ in range(300):
            await bench.step(push=True, pop=True)
        assert len(bench.words) == level
        await bench.step(push=True, pop=False)


@cocotb.test()
async def traffic(dut) -> None:
    """Random pushes and pops that drift between empty and full, with resets."""
    bench = Bench(dut)
    await bench.start()
    levels = set()
    for _ in range(60):
        pushing, popping = bench.rng.choice(((0.9, 0.2), (0.2, 0.9), (0.5, 0.5), (1.0, 0.5)))
        for _ in range(250):
            await bench.step(bench.rng.random() < pushing, bench.rng.random() < popping)
            levels.add(len(bench.words))
        if bench.rng.random() < 0.1:
            dut.push.value = dut.pop.value = 0
            await bench.reset()
    assert {0, CAPACITY} <= levels
