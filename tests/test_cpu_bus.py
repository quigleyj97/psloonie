"""pytest entry point: simulate the CPU memory port's arbiter with cocotb."""

from harness import run_cocotb


def test_cpu_bus() -> None:
    run_cocotb(
        toplevel="cpu_bus",
        test_module="cpu_bus_tb",
        filesets=["rtl"],
    )
