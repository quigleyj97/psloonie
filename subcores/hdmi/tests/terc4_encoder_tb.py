import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, RisingEdge
from hdmi import TERC4, VIDEO_GUARD_BAND, island_guard_band_channel_0


async def send(dut, word: int) -> int:
    """Encode a word, and return the character registered on the next clock
    edge."""
    dut.data.value = word
    await RisingEdge(dut.tmds_clock)
    await FallingEdge(dut.tmds_clock)
    return int(dut.output_signal.value)


async def start(dut):
    cocotb.start_soon(Clock(dut.tmds_clock, 2, unit="ns").start(start_high=False))
    await FallingEdge(dut.tmds_clock)


@cocotb.test()
async def verify_every_word(dut):
    """Every word, in a random order and each several times, encodes to its
    character in the spec's table."""
    await start(dut)
    words = list(range(16)) * 4
    random.Random(0).shuffle(words)
    for word in words:
        character = await send(dut, word)
        assert character == TERC4[word], f"{word:#06b}: sent {character:#012b}, expected {TERC4[word]:#012b}"


@cocotb.test()
async def verify_guard_bands(dut):
    """The guard bands the HDMI controller makes with it: the Video Leading
    Guard Band on channels 0 and 2 from `1000`, and the Data Island Guard
    Band on channel 0 from `11`, VSYNC, HSYNC."""
    await start(dut)
    assert await send(dut, 0b1000) == VIDEO_GUARD_BAND[0] == VIDEO_GUARD_BAND[2]
    for vsync in (0, 1):
        for hsync in (0, 1):
            assert await send(dut, 0b1100 | vsync << 1 | hsync) == island_guard_band_channel_0(vsync, hsync)
