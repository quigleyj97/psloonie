"""Test the USB gamepad's button mapping, with a gamepad that is enumerated and
sends reports in the layout that the generics describe."""

import os
import random
from types import SimpleNamespace

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge
from usb_device import NEUTRAL_REPORT, Bus, Gamepad


def generic(name: str, default: int) -> int:
    return int(os.environ.get(f"GENERIC_{name}", default))


FRAME = generic("clock_frequency", 25_000_000) // generic("frame_rate", 1000)

# The pad's buttons by their bit
SELECT, START, UP, RIGHT, DOWN, LEFT, L2, R2 = (1 << bit for bit in (0, 3, 4, 5, 6, 7, 8, 9))
L1, R1, TRIANGLE, CIRCLE, CROSS, SQUARE = (1 << bit for bit in range(10, 16))

# Where each one is in a report, for those that the gamepad has
LAYOUT = {
    button: bit
    for button, bit in {
        SELECT: generic("select_bit", 52),
        START: generic("start_bit", 53),
        L2: generic("l2_bit", -1),
        R2: generic("r2_bit", -1),
        L1: generic("l1_bit", 48),
        R1: generic("r1_bit", 49),
        TRIANGLE: generic("triangle_bit", 44),
        CIRCLE: generic("circle_bit", 45),
        CROSS: generic("cross_bit", 46),
        SQUARE: generic("square_bit", 47),
    }.items()
    if bit >= 0
}
X_BYTE = generic("x_byte", 3)
Y_BYTE = generic("y_byte", 4)
LENGTH = max(X_BYTE, Y_BYTE, *(bit // 8 for bit in LAYOUT.values())) + 1
DRAGONRISE = generic("select_bit", 52) == 52


def make_report(buttons: int = 0, x: int = 0x7F, y: int = 0x7F, length: int = 8) -> bytes:
    """Return a report with noise in the bits that no button uses."""
    data = random.getrandbits(64)
    for button, bit in LAYOUT.items():
        data = data & ~(1 << bit) | bool(buttons & button) << bit
    report = bytearray(data.to_bytes(8, "little"))
    report[X_BYTE] = x
    report[Y_BYTE] = y
    return bytes(report[:length])


async def wait_for(dut, condition, frames: int, what: str) -> None:
    for _ in range(frames * FRAME):
        if condition():
            return
        await FallingEdge(dut.clk)
    assert condition(), f"timed out waiting for {what}"


async def plug_in(dut, device: Gamepad) -> None:
    device.attached = True
    await wait_for(dut, lambda: int(dut.connected.value) == 1, 200, "enumeration")
    assert int(dut.pressed.value) == 0


async def setup(dut) -> tuple[Bus, Gamepad]:
    Clock(dut.clk, 40, unit="ns").start()
    dut.reset.value = 1
    dut.dp_in.value = 0
    dut.dn_in.value = 0
    device = Gamepad()
    pins = {name: getattr(dut, name) for name in ("dp_in", "dn_in", "dp_out", "dn_out", "output_enable")}
    bus = Bus(SimpleNamespace(clock=dut.clk, **pins), device)
    await ClockCycles(dut.clk, 4)
    dut.reset.value = 0
    await FallingEdge(dut.clk)
    assert int(dut.pressed.value) == 0
    await plug_in(dut, device)
    return bus, device


async def send(dut, device: Gamepad, report: bytes) -> int:
    """Have the gamepad send one report, and return the buttons once it lands."""
    count = len(device.delivered) + 1
    device.reports.append(report)
    await wait_for(dut, lambda: len(device.delivered) == count, 20, "the report")
    await ClockCycles(dut.clk, FRAME // 2)
    return int(dut.pressed.value)


@cocotb.test()
async def test_mapping(dut) -> None:
    """Each button and direction reaches its bit, and nothing else does."""
    bus, device = await setup(dut)
    everything = sum(LAYOUT)
    cases = [(make_report(button), button) for button in LAYOUT]
    cases += [
        (make_report(everything), everything),
        (make_report(), 0),
        (make_report(x=0x00), LEFT),
        (make_report(x=0x3F, y=0xC0), LEFT | DOWN),
        (make_report(x=0x40, y=0xBF), 0),
        (make_report(x=0xBF, y=0x40), 0),
        (make_report(x=0xC0, y=0x3F), RIGHT | UP),
        (make_report(everything, x=0xFF, y=0xFF), everything | RIGHT | DOWN),
    ]
    for report, expected in cases:
        got = await send(dut, device, report)
        assert got == expected, f"report {report.hex()}: pressed {got:016b}, expected {expected:016b}"

    # A report is ignored if it is too short to hold every button.
    button = next(iter(LAYOUT))
    assert await send(dut, device, make_report(button, length=LENGTH)) == button
    assert await send(dut, device, make_report(x=0x00, length=LENGTH - 1)) == button
    assert device.violations == [], device.violations
    assert bus.contentions == 0


@cocotb.test(skip=not DRAGONRISE)
async def test_dragonrise(dut) -> None:
    """The default layout is right for reports as the DragonRise gamepad sends them."""
    _, device = await setup(dut)
    for report, expected in (
        (NEUTRAL_REPORT.hex(), 0),
        ("017f7f7f7f4f0000", CROSS),  # B
        ("017f7f7f7f2f0000", CIRCLE),  # A
        ("017f7f7f7f8f0000", SQUARE),  # Y
        ("017f7f7f7f1f0000", TRIANGLE),  # X
        ("017f7f7f7f0f0300", L1 | R1),  # L and R
        ("017f7f00ff0f3000", SELECT | START | LEFT | DOWN),
    ):
        assert await send(dut, device, bytes.fromhex(report)) == expected, report


@cocotb.test()
async def test_unplugged(dut) -> None:
    """Unplugging the gamepad or a reset releases every button."""
    _, device = await setup(dut)
    button = next(iter(LAYOUT))
    assert await send(dut, device, make_report(button, x=0x00)) == button | LEFT
    device.attached = False
    await wait_for(dut, lambda: int(dut.connected.value) == 0, 2, "the drop")
    await ClockCycles(dut.clk, 2)
    assert int(dut.pressed.value) == 0

    await plug_in(dut, device)
    assert await send(dut, device, make_report(button)) == button
    dut.reset.value = 1
    await ClockCycles(dut.clk, 2)
    assert int(dut.pressed.value) == 0
