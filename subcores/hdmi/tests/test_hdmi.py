from pathlib import Path

import pytest
from harness import run_cocotb, run_verilog

HERE = Path(__file__).resolve().parent

# 16 x 10 pixels, with positive sync
SMALL_FRAME = {
    "h_active": 8, "h_front_porch": 2, "h_sync": 3, "h_back_porch": 3,
    "v_active": 4, "v_front_porch": 2, "v_sync": 2, "v_back_porch": 2,
    "positive_sync": "true",
}
# 16 x 4 visible in 112 x 10, with just enough horizontal blanking for the Data
# Islands, and HSYNC and VSYNC changing during them
ISLAND_FRAME = {
    "h_active": 16, "h_front_porch": 6, "h_sync": 20, "h_back_porch": 70,
    "v_active": 4, "v_front_porch": 2, "v_sync": 2, "v_back_porch": 2,
    "positive_sync": "true",
}
# 62.5 pixel clocks a sample
FAST_AUDIO = {"pixel_clock_frequency": 1_000_000, "audio_sample_rate": 16_000}
# An N that isn't a multiple of 128, and a 16:9 format
OTHER_PACKETS = {
    "audio_sample_rate": 32_000, "audio_clock_n": 4576, "audio_clock_cts": 28_125,
    "video_id_code": 16, "wide_aspect": "true",
}


def run(toplevel: str, variant: str = "default", generics: dict[str, int | str] | None = None) -> None:
    generics = generics or {}
    run_cocotb(
        toplevel=toplevel,
        test_module=f"{toplevel}_tb",
        filesets=["rtl"],
        build_name=f"{toplevel}_{variant}",
        parameters=generics,
        extra_env={f"GENERIC_{name}": str(value) for name, value in generics.items()},
    )


@pytest.mark.parametrize(
    "toplevel", ["bit_counter", "tmds_encoder", "tmds_serializer", "terc4_encoder", "packet_assembler"]
)
def test_hdmi_part(toplevel: str) -> None:
    run(toplevel)


@pytest.mark.parametrize(("variant", "generics"), [("default", {}), ("small", SMALL_FRAME)])
def test_video_timing(variant: str, generics: dict[str, int | str]) -> None:
    run("video_timing", variant, generics)


@pytest.mark.parametrize(("variant", "generics"), [("default", {}), ("fast", FAST_AUDIO)])
def test_audio_sampler(variant: str, generics: dict[str, int | str]) -> None:
    run("audio_sampler", variant, generics)


@pytest.mark.parametrize(("variant", "generics"), [("default", {}), ("other", OTHER_PACKETS)])
def test_packet_scheduler(variant: str, generics: dict[str, int | str]) -> None:
    run("packet_scheduler", variant, generics)


def test_hdmi_controller() -> None:
    run("hdmi_controller", "small", {**ISLAND_FRAME, **FAST_AUDIO, "audio_clock_n": 1024})


def test_video() -> None:
    """The controller with its default generics, as synthesized."""
    run_verilog(
        toplevel="video_tb",
        filesets=["rtl"],
        entities=["hdmi_controller"],
        verilog_sources=[HERE / "video_tb.sv"],
    )
