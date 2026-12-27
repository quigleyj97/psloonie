"""pytest entry point: simulate the CPU timebase with cocotb."""

from harness import run_cocotb


def test_timebase() -> None:
    run_cocotb(
        toplevel="timebase",
        test_module="timebase_tb",
        filesets=["rtl"],
    )
