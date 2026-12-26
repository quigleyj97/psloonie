import pytest
from harness import run_cocotb

# 8 clocks a bit, and the ULX3S oscillator's 16 2/3
CLOCKS = [12_000_000, 25_000_000]
# Short frames and waits, to keep the simulation quick
HOST = {
    "frame_rate": 4000,
    "attach_frames": 3,
    "reset_frames": 2,
    "recovery_frames": 2,
    "request_gap_frames": 2,
    "poll_frames": 2,
}


def run(toplevel: str, clock: int, **generics: int) -> None:
    generics = {"clock_frequency": clock, **generics}
    run_cocotb(
        toplevel=toplevel,
        test_module=f"{toplevel}_tb",
        filesets=["rtl"],
        build_name=f"{toplevel}_{clock}",
        parameters=generics,
        extra_env={f"GENERIC_{name}": str(value) for name, value in generics.items()},
    )


@pytest.mark.parametrize("clock", CLOCKS)
def test_usb_transmitter(clock: int) -> None:
    run("usb_transmitter", clock)


@pytest.mark.parametrize("clock", CLOCKS)
def test_usb_receiver(clock: int) -> None:
    run("usb_receiver", clock)


@pytest.mark.parametrize("clock", CLOCKS)
def test_usb_host(clock: int) -> None:
    run("usb_host", clock, **HOST)
