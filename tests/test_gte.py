from pathlib import Path

from harness import run_cocotb, run_verilog

HERE = Path(__file__).resolve().parent


def test_gte() -> None:
    run_verilog(
        toplevel="gte_tb",
        filesets=["rtl"],
        entities=["gte"],
        verilog_sources=[HERE / "gte_tb.sv"],
    )


def test_gte_random() -> None:
    run_cocotb(
        toplevel="gte",
        test_module="gte_random_tb",
        filesets=["rtl"],
    )
