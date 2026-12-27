import pytest
from harness import run_cocotb

# Short frames and waits, to keep the simulation quick
HOST = {
    "frame_rate": 4000,
    "attach_frames": 3,
    "reset_frames": 2,
    "recovery_frames": 2,
    "request_gap_frames": 2,
    "poll_frames": 2,
}
LAYOUTS = {
    "dragonrise": {"clock_frequency": 25_000_000},
    # Three bytes, the axes last, with L2 and R2 but not Cross or Square.
    "short": {
        "clock_frequency": 12_000_000,
        "x_byte": 2,
        "y_byte": 1,
        "select_bit": 0,
        "start_bit": 1,
        "l2_bit": 2,
        "r2_bit": 3,
        "l1_bit": 4,
        "r1_bit": 5,
        "triangle_bit": 6,
        "circle_bit": 7,
        "cross_bit": -1,
        "square_bit": -1,
    },
}


@pytest.mark.parametrize("layout", LAYOUTS)
def test_usb_pad(layout: str) -> None:
    generics = {**HOST, **LAYOUTS[layout]}
    run_cocotb(
        toplevel="usb_pad",
        test_module="usb_pad_tb",
        filesets=["rtl"],
        build_name=f"usb_pad_{layout}",
        parameters=generics,
        extra_env={f"GENERIC_{name}": str(value) for name, value in generics.items()},
    )
