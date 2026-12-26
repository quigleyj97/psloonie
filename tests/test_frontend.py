"""Simulate the CPU frontend with its bus and cache."""

from pathlib import Path

from harness import run_cocotb

HERE = Path(__file__).resolve().parent


def test_frontend() -> None:
    run_cocotb(
        toplevel="frontend_sim",
        test_module="frontend_tb",
        filesets=["rtl"],
        extra_sources=[HERE / "frontend_sim.vhdl"],
    )
