"""pytest entry point: simulate blinky with cocotb."""

from harness import run_cocotb

# Shrink the clock divider so the LEDs advance every 8 cycles in simulation.
CLK_HZ = 8
TICK_HZ = 1


def test_blinky() -> None:
    run_cocotb(
        toplevel="blinky",
        test_module="blinky_tb",
        filesets=["rtl"],
        parameters={"CLK_HZ": CLK_HZ, "TICK_HZ": TICK_HZ},
        extra_env={"BLINKY_CYCLES_PER_TICK": str(CLK_HZ // TICK_HZ)},
    )
