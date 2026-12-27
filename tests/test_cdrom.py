from pathlib import Path

import pytest
from harness import run_verilog

HERE = Path(__file__).resolve().parent


@pytest.mark.parametrize(
    "bench,others",
    (
        ("cdrom_tb", ["timebase", "dma"]),
        ("cdrom_stream_tb", ["timebase"]),
        ("cdrom_commands_tb", []),
        ("cdrom_audio_tb", []),
    ),
)
def test_cdrom(bench: str, others: list[str]) -> None:
    run_verilog(
        toplevel=bench,
        filesets=["rtl"],
        entities=["cdrom", *others],
        verilog_sources=[HERE / f"{bench}.sv"],
    )
