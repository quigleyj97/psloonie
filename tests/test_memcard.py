from pathlib import Path

import pytest
from harness import run_verilog

HERE = Path(__file__).resolve().parent


@pytest.mark.parametrize("part", range(5))
def test_memcard(part: int) -> None:
    run_verilog(
        toplevel="memcard_tb",
        filesets=["rtl"],
        entities=["memcard", "io", "sd_disc"],
        verilog_sources=[HERE / "sd_model.sv", HERE / "memcard_tb.sv"],
        build_name=f"memcard_tb_{part}",
        plusargs=[f"+part={part}"],
    )
