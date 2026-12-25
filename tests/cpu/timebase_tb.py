"""cocotb tests for rtl/cpu/timebase.vhdl."""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

# 35 MHz * 3024 / 3125 = 33.8688 MHz, and 33.8688 MHz / 768 = 44.1 kHz.
TICKS_PER_PERIOD = 3024
CLOCKS_PER_PERIOD = 3125
TICKS_PER_SAMPLE = 768


async def step(dut, *, host_wait: int = 0, reset: int = 0) -> tuple[int, int]:
    """Advance one clock and return (tick, sample_tick).

    Inputs change on the falling edge, so the outputs returned are the ones the
    rest of the core would see on the next rising edge.
    """
    await FallingEdge(dut.clk)
    dut.host_wait.value = host_wait
    dut.reset.value = reset
    await ReadOnly()
    return int(dut.tick.value), int(dut.sample_tick.value)


async def start(dut) -> None:
    """Start the clock and reset the design."""
    Clock(dut.clk, 28_572, unit="ps").start()  # 35 MHz
    dut.host_wait.value = 0
    dut.reset.value = 1
    for _ in range(2):
        await FallingEdge(dut.clk)


async def record(dut, clocks: int) -> list[tuple[int, int]]:
    """Return the outputs over the next `clocks` clocks, without any waits."""
    return [await step(dut) for _ in range(clocks)]


@cocotb.test()
async def tick_rate(dut) -> None:
    """Ticks run at 3024/3125 of the clock and never drift by a whole tick."""
    await start(dut)
    ticks = 0
    for clocks in range(1, 2 * CLOCKS_PER_PERIOD + 1):
        tick, _ = await step(dut)
        ticks += tick
        error = clocks * TICKS_PER_PERIOD - ticks * CLOCKS_PER_PERIOD
        assert 0 <= error < CLOCKS_PER_PERIOD, f"{ticks} ticks after {clocks} clocks"
    assert ticks == 2 * TICKS_PER_PERIOD


@cocotb.test()
async def sample_tick_rate(dut) -> None:
    """sample_tick marks every 768th tick, and is only high along with tick."""
    await start(dut)
    ticks = 0
    while ticks < 4 * TICKS_PER_SAMPLE:
        tick, sample_tick = await step(dut)
        ticks += tick
        expected = int(tick and ticks % TICKS_PER_SAMPLE == 0)
        assert sample_tick == expected, f"sample_tick={sample_tick} at tick {ticks}"


@cocotb.test()
async def host_wait_pauses(dut) -> None:
    """Waits suppress the outputs, then the sequence resumes where it stopped."""
    await start(dut)
    expected = await record(dut, CLOCKS_PER_PERIOD)
    await step(dut, reset=1)

    rng = random.Random(0)
    for n, outputs in enumerate(expected):
        for _ in range(rng.choice([0, 0, 1, 2, 7])):
            assert await step(dut, host_wait=1) == (0, 0), f"ticked in a wait at clock {n}"
        assert await step(dut) == outputs, f"wrong outputs at clock {n}"


@cocotb.test()
async def host_wait_delays_sample_tick(dut) -> None:
    """A wait that lands on a sample_tick delays it rather than dropping it."""
    await start(dut)
    outputs = await record(dut, CLOCKS_PER_PERIOD)
    first_sample = outputs.index((1, 1))

    await step(dut, reset=1)
    await record(dut, first_sample)
    for _ in range(100):
        assert await step(dut, host_wait=1) == (0, 0)
    assert await step(dut) == (1, 1)
    assert (await step(dut))[1] == 0


@cocotb.test()
async def reset_restarts_sequence(dut) -> None:
    """Reset restarts both dividers, even while the host is waiting."""
    await start(dut)
    expected = await record(dut, CLOCKS_PER_PERIOD)

    for host_wait in (0, 1):
        await step(dut, reset=1)
        await record(dut, 1000)  # Leaves both dividers partway through a cycle
        await step(dut, reset=1, host_wait=host_wait)
        assert await record(dut, CLOCKS_PER_PERIOD) == expected, f"host_wait={host_wait}"
