"""cocotb tests for rtl/blinky.vhdl."""

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, ReadOnly, RisingEdge

CYCLES_PER_TICK = int(os.environ["BLINKY_CYCLES_PER_TICK"])


async def reset(dut) -> None:
    """Hold reset over two rising edges, releasing it just after the second."""
    dut.rst.value = 1
    await ClockCycles(dut.clk, 2)
    dut.rst.value = 0


async def check_counting(dut, cycles: int) -> None:
    """Check the LEDs after each of the next `cycles` rising edges.

    Expects the design to have just come out of reset.
    """
    for n in range(1, cycles + 1):
        await RisingEdge(dut.clk)
        await ReadOnly()
        expected = (n // CYCLES_PER_TICK) % 256
        assert dut.led.value == expected, (
            f"after {n} cycles: led={dut.led.value}, expected {expected:08b}"
        )


@cocotb.test()
async def counts_up_and_wraps(dut) -> None:
    """The LEDs advance once per tick and wrap from 255 back to 0."""
    Clock(dut.clk, 40, unit="ns").start()  # 25 MHz, like the ULX3S oscillator
    await reset(dut)
    await check_counting(dut, 257 * CYCLES_PER_TICK)


@cocotb.test()
async def reset_restarts_count(dut) -> None:
    """Reset mid-count clears the LEDs, which then count up from zero again."""
    Clock(dut.clk, 40, unit="ns").start()
    await reset(dut)
    await check_counting(dut, 5 * CYCLES_PER_TICK + 3)

    await FallingEdge(dut.clk)
    await reset(dut)
    await ReadOnly()
    assert dut.led.value == 0, f"led={dut.led.value} after reset"
    await check_counting(dut, 3 * CYCLES_PER_TICK)
