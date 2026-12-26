from pathlib import Path

from harness import run_verilog

HERE = Path(__file__).resolve().parent


def test_io() -> None:
    run_verilog(
        toplevel="io_tb",
        filesets=["rtl"],
        entities=["io"],
        verilog_sources=[HERE / "io_tb.sv"],
    )
