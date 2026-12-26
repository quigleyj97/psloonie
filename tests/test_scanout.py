"""Simulate scanout with the SDRAM controller and a model of the chip."""

from pathlib import Path

from harness import ROOT, run_verilog

HERE = Path(__file__).resolve().parent


def test_scanout() -> None:
    run_verilog(
        toplevel="scanout_tb",
        filesets=["rtl"],
        entities=["scanout", "sdram_controller"],
        verilog_sources=[HERE / "scanout_tb.sv", ROOT / "subcores/sdram/tests/sdram_chip.sv"],
    )
