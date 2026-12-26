"""pytest entry point: simulate the SDRAM controller against a chip model with cocotb."""

from pathlib import Path

import pytest
from harness import run_cocotb_mixed

HERE = Path(__file__).resolve().parent


# Skew moves the slow clock against the fast one, in percent of a fast clock.
# Nothing may depend on which of two edges that should coincide comes first.
@pytest.mark.parametrize(("tap", "skew"), [(0, 0), (1, 0), (2, 0), (3, 0), (0, -20), (0, 20)])
def test_sdram(tap: int, skew: int) -> None:
    run_cocotb_mixed(
        toplevel="sdram_sim",
        test_module="sdram_tb",
        filesets=["rtl"],
        entity="sdram_controller",
        verilog_sources=[HERE / "sdram_sim.sv", HERE / "sdram_chip.sv"],
        build_name=f"sdram_sim_tap{tap}_skew{skew}",
        parameters={"TAP": tap},
        extra_env={"SDRAM_TAP": str(tap), "SDRAM_SKEW": str(skew)},
    )
