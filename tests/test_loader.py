"""Simulate the host's side of the board: the BIOS loader and the disc link."""

from pathlib import Path

from harness import ROOT, run_verilog

HERE = Path(__file__).resolve().parent


def test_loader() -> None:
    run_verilog(
        toplevel="loader_tb",
        filesets=["rtl"],
        entities=["uart_rx", "loader", "sdram_controller"],
        generics={"loader": {"last_line": 1}},
        verilog_sources=[HERE / "loader_tb.sv", ROOT / "subcores/sdram/tests/sdram_chip.sv"],
    )


def test_disc_link() -> None:
    run_verilog(
        toplevel="disc_link_tb",
        filesets=["rtl"],
        entities=["disc_link"],
        generics={"disc_link": {"patience": 100000}},
        verilog_sources=[HERE / "disc_link_tb.sv"],
    )
