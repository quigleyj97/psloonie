"""pytest entry point: simulate the line cache with cocotb."""

from harness import run_cocotb


def test_line_cache() -> None:
    run_cocotb(
        toplevel="line_cache",
        test_module="line_cache_tb",
        filesets=["rtl"],
    )
