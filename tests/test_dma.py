from pathlib import Path

from harness import run_verilog

HERE = Path(__file__).resolve().parent


def test_dma() -> None:
    run_verilog(
        toplevel="dma_tb",
        filesets=["rtl"],
        entities=["dma"],
        verilog_sources=[HERE / "dma_tb.sv"],
    )


def test_dma_list() -> None:
    run_verilog(
        toplevel="dma_list_tb",
        filesets=["rtl"],
        entities=["dma", "cpu_bus", "line_cache"],
        verilog_sources=[HERE / "dma_list_tb.sv"],
    )
