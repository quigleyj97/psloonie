from pathlib import Path

import pytest
from harness import run_verilog

HERE = Path(__file__).resolve().parent


@pytest.mark.parametrize("part", range(4))
def test_sd_disc(part: int) -> None:
    run_verilog(
        toplevel="sd_disc_tb",
        filesets=["rtl"],
        entities=["sd_disc"],
        verilog_sources=[HERE / "sd_model.sv", HERE / "sd_disc_tb.sv"],
        build_name=f"sd_disc_tb_{part}",
        plusargs=[f"+part={part}"],
    )


def test_sd_blocks() -> None:
    run_verilog(
        toplevel="sd_blocks_tb",
        filesets=["rtl"],
        entities=["sd_disc"],
        verilog_sources=[HERE / "sd_model.sv", HERE / "sd_blocks_tb.sv"],
    )
