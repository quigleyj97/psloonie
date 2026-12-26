"""Simulate the HDMI output, from pixels and samples to the serial lanes."""

from pathlib import Path

from harness import run_verilog

HERE = Path(__file__).resolve().parent


def test_video() -> None:
    run_verilog(
        toplevel="video_tb",
        filesets=["rtl"],
        entities=["video"],
        verilog_sources=[HERE / "video_tb.sv"],
        build_name="video_wrapper_tb",  # The HDMI subcore has a video_tb too
    )
