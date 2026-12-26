"""pytest entry point: simulate the memory arbiter with cocotb."""

from harness import run_cocotb


def test_fabric() -> None:
    run_cocotb(
        toplevel="fabric",
        test_module="fabric_tb",
        filesets=["rtl"],
    )
