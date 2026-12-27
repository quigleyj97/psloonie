from pathlib import Path

from harness import run_cocotb, run_verilog

HERE = Path(__file__).resolve().parent


def test_gpu() -> None:
    run_verilog(
        toplevel="gpu_tb",
        filesets=["rtl"],
        entities=["gpu"],
        verilog_sources=[HERE / "gpu_tb.sv"],
    )


def test_gpu_texture() -> None:
    run_verilog(
        toplevel="gpu_texture_tb",
        filesets=["rtl"],
        entities=["gpu"],
        verilog_sources=[HERE / "gpu_texture_tb.sv"],
    )


def test_gpu_throughput() -> None:
    run_verilog(
        toplevel="gpu_throughput_tb",
        filesets=["rtl"],
        entities=["queues", "gpu"],
        verilog_sources=[HERE / "gpu_throughput_tb.sv"],
    )


def test_gpu_commands() -> None:
    run_cocotb(
        toplevel="gpu",
        test_module="gpu_commands_tb",
        filesets=["rtl"],
    )
