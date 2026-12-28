"""Whole-console tests: small ROM programs that use every device through the bus.

They record what they read, and the memory at the end shows what the devices wrote.
The devices have tests of their own, so these are about how they connect.
"""

import os
import random
import struct
import subprocess
from pathlib import Path

import gte_program
import mdec_model
import pytest
from harness import ROOT, build_verilator
from mips import (
    CU2,
    EPC,
    K0,
    K1,
    POST,
    RA,
    S0,
    STATUS,
    T0,
    T1,
    T2,
    T3,
    V0,
    ZERO,
    Program,
)

HERE = Path(__file__).resolve().parent
BIOS = Path(os.getenv("BIOS", ROOT.parent / "ps.rs/bios/SCPH1001.BIN"))

RESULTS = 0x8001_0000
BUFFER = 0x8002_0000
VRAM, SOUND_RAM = 0x20_0000, 0x30_0000

I_STAT, I_MASK = 0x1F80_1070, 0x1F80_1074
GP0, GP1 = 0x1F80_1810, 0x1F80_1814
MDEC_DATA, MDEC_CONTROL = 0x1F80_1820, 0x1F80_1824
DPCR = 0x1F80_10F0
LINE_COUNT, LINE_MODE = 0x1F80_1110, 0x1F80_1114
CD = 0x1F80_1800
SIO_DATA, SIO_STAT, SIO_CTRL, SIO_BAUD = 0x1F80_1040, 0x1F80_1044, 0x1F80_104A, 0x1F80_104E
SPU_KEY_ON, SPU_ENDX = 0x1F80_1D88, 0x1F80_1D9C
SPU_IRQ_ADDR, SPU_ADDR, SPU_FIFO, SPU_ATTR, SPU_STATX = (0x1F80_1DA0 + n for n in (4, 6, 8, 0xA, 0xE))

IRQ_GPU, IRQ_CD, IRQ_DMA, IRQ_SIO, IRQ_SPU = (1 << n for n in (1, 2, 3, 7, 9))

DMA_RUN = 1 << 24
DMA_FROM_RAM, DMA_SLICES, DMA_LIST, DMA_TRIGGER = 1, 1 << 9, 1 << 10, 1 << 28


class Test(Program):
    __test__ = False

    def __init__(self):
        super().__init__()
        self.names = []

    def record(self, name, register=T2):
        self.li(T0, RESULTS + 4 * len(self.names))
        self.store(register, 0, T0)
        self.names.append(name)

    def get(self, name, address, size=4):
        self.read(address, size)
        self.record(name)

    def to_ram(self, address, words, offset):
        """Copy words to RAM, by way of `offset` in the ROM."""
        self.copy(self.place(offset, struct.pack(f"<{len(words)}I", *words)), address, len(words))

    def start_dma(self, channel, address, blocks, control):
        base = 0x1F80_1080 + 16 * channel
        self.write(DPCR, 0x0888_8888)
        self.write(base, address & 0xFF_FFFF)
        self.write(base + 4, blocks)
        self.write(base + 8, control | DMA_RUN)

    def end_dma(self, channel):
        self.wait(0x1F80_1088 + 16 * channel, DMA_RUN, 0)

    def dma(self, *args):
        self.start_dma(*args)
        self.end_dma(args[0])

    def start_lines(self):
        """Count scan lines from here, with the console's own clock."""
        self.write(LINE_MODE, 0x100, 2)

    def get_lines(self, name):
        self.get(name, LINE_COUNT, 2)


class Result:
    def __init__(self, program, memory, output):
        self.memory = memory
        self.output = output
        self.values = dict(zip(program.names, self.words(RESULTS, len(program.names))))

    def words(self, address, count):
        return list(struct.unpack_from(f"<{count}I", self.memory, address & 0x3F_FFFF))

    def halves(self, address, count):
        return list(struct.unpack_from(f"<{count}H", self.memory, address & 0x3F_FFFF))

    def pixels(self, x, y, count):
        return self.halves(VRAM + 2 * (1024 * y + x), count)

    def loudest(self):
        line = next(line for line in self.output.splitlines() if line.startswith("audio"))
        return tuple(int(field.split("=")[1]) for field in line.split()[1:])


@pytest.fixture(scope="module")
def simulator():
    return build_verilator(
        toplevel="psx_tb",
        filesets=["rtl", "console"],
        entities=["psx"],
        verilog_sources=[HERE / "psx_tb.sv"],
    )


@pytest.fixture
def run_rom(simulator, tmp_path):
    def run(rom, **options):
        path = tmp_path / "rom.bin"
        path.write_bytes(rom)
        # Without a seed, Verilator picks another one every time.
        plusargs = ["+verilator+seed+1", f"+rom={path}", *(f"+{key}={value}" for key, value in options.items())]
        done = subprocess.run([simulator, *plusargs], check=False, capture_output=True, text=True, timeout=300)
        print(done.stdout)
        assert done.returncode == 0, done.stdout + done.stderr
        return done.stdout

    return run


@pytest.fixture(params=({}, {"latency": 23}), ids=("sdram", "random"))
def run(request, run_rom, tmp_path):
    """Run a program with the timing of the real memory, and with any timing."""

    def run_program(program, **options):
        dump = tmp_path / "memory.bin"
        output = run_rom(program.rom(), dump=dump, **request.param, **options)
        return Result(program, dump.read_bytes(), output)

    return run_program


def test_memory_map(run):
    p = Test()
    rom = p.place(0x10000, bytes(range(16)))
    p.get("rom word", rom + 4)
    p.get("rom byte", rom + 9, 1)
    p.write(rom + 4, 0)
    p.get("rom after a write", rom + 4)

    p.write(BUFFER, 0x11223344)
    p.write(BUFFER + 1, 0x55, 1)
    p.write(BUFFER + 2, 0x6677, 2)
    p.get("ram", BUFFER)
    p.get("ram mirror", BUFFER + 0x20_0000)
    p.get("uncached ram mirror", BUFFER + 0x2060_0000)

    p.write(BUFFER + 0x10, 1)
    p.write(0x1F80_0010, 2)
    p.get("scratchpad", 0x1F80_0010)

    p.get("expansion 1", 0x1F00_0000)
    p.get("nothing", 0x1FA0_0000)
    p.write(0xFFFE_0130, 0x0001_E988)
    p.get("bcc", 0xFFFE_0130)
    p.write(0x1F80_1010, 0x0013_243F)
    p.get("bios delay", 0x1F80_1010)
    p.write(POST, 0x0F, 1)

    result = run(p)
    assert result.values == {
        "rom word": 0x07060504,
        "rom byte": 9,
        "rom after a write": 0x07060504,
        "ram": 0x66775544,
        "ram mirror": 0x66775544,
        "uncached ram mirror": 0x66775544,
        "scratchpad": 2,
        "expansion 1": 0xFFFFFFFF,
        "nothing": 0xFFFFFFFF,
        "bcc": 0x0001E988,
        "bios delay": 0x0013243F,
    }
    assert result.words(BUFFER, 5) == [0x66775544, 0, 0, 0, 1]
    assert result.words(0x10, 1) == [0]
    assert "POST 0f" in result.output


def test_interrupt(run):
    p = Test()
    with p.handler():
        p.li(K0, I_STAT)
        p.load(K1, 0, K0)
        p.store(ZERO, 0, K0)
        p.addiu(S0, S0, 1)
        p.mfc0(K0, EPC)
        p.emit(K0 << 21 | 8, 0x4200_0010)  # jr k0, with rfe in its delay slot
    p.li(S0, 0)
    p.write(I_MASK, IRQ_GPU)
    p.li(T0, CU2 | 0x401)
    p.mtc0(T0, STATUS)
    p.record("before", S0)
    p.write(GP0, 0x1F00_0000)
    top = p.label()
    p.beq(S0, ZERO, top)
    p.delay(100)
    p.record("count", S0)
    p.record("cause", K1)
    p.get("after", I_STAT)
    result = run(p)
    assert result.values == {"before": 0, "count": 1, "cause": IRQ_GPU, "after": 0}


def test_code_changes(run):
    """Uncached stores and DMA replace code that is in the instruction cache."""

    def load_immediate(value):
        return 0x2400_0000 | V0 << 16 | value

    def call(name):
        p.li(T0, BUFFER)
        p.emit(T0 << 21 | RA << 11 | 9, 0)  # jalr
        p.record(name, V0)

    p = Test()
    p.to_ram(BUFFER, [load_immediate(1), RA << 21 | 8, 0, 0], 0x10000)
    call("first")
    call("cached")
    p.write(BUFFER + 0x2000_0000, load_immediate(2))
    call("store")
    p.write(GP1, 0x0400_0003)
    gpu_words(p, [0xA000_0000, 0, 1 << 16 | 2, load_immediate(3)])
    gpu_words(p, [0xC000_0000, 0, 1 << 16 | 2])
    p.dma(2, BUFFER, 1 << 16 | 1, DMA_SLICES)
    call("dma")
    assert run(p).values == {"first": 1, "cached": 1, "store": 2, "dma": 3}


GPU_COMMAND_READY, GPU_ANSWER, GPU_BLOCK_READY = 1 << 26, 1 << 27, 1 << 28
GPU_IRQ, GPU_DMA_REQUEST = 1 << 24, 1 << 25
GPU_IDLE = GPU_COMMAND_READY | GPU_BLOCK_READY


def fill(x, y, width, height, color):
    return [0x0200_0000 | color, y << 16 | x, height << 16 | width]


SLOW_FILL = fill(0, 256, 1023, 255, 0)


def gpu_words(p, words):
    for word in words:
        p.write(GP0, word)


def test_gpu(run):
    pixels = [0x1234, 0x5678, 0x0BCD, 0x1111, 0x2222, 0x3333, 0x4444, 0x5555]
    p = Test()
    p.write(GP1, 0x0000_0000)
    p.write(GP1, 0x0300_0000)
    p.write(GP1, 0x0500_4040)
    p.write(GP1, 0x0800_0001)
    gpu_words(p, fill(0x100, 0x20, 32, 4, 0x0000F8))
    gpu_words(p, [0xA000_0000, 5 << 16 | 3, 2 << 16 | 4])
    gpu_words(p, [low | high << 16 for low, high in zip(pixels[::2], pixels[1::2])])
    gpu_words(p, [0xC000_0000, 5 << 16 | 3, 2 << 16 | 4])
    p.wait(GP1, GPU_ANSWER, GPU_ANSWER)
    for i in range(4):
        p.get(f"answer {i}", GP0)
    # Without polling, the read waits for the commands before it.
    gpu_words(p, [*SLOW_FILL, 0xC000_0000, 5 << 16 | 3, 1 << 16 | 2])
    p.get("late answer", GP0)
    p.write(GP1, 0x1000_0007)
    p.get("version", GP0)
    result = run(p)
    assert list(result.values.values()) == [
        0x56781234,
        0x11110BCD,
        0x33332222,
        0x55554444,
        0x56781234,
        2,
    ]
    assert result.pixels(3, 5, 4) + result.pixels(3, 6, 4) == pixels
    assert result.pixels(0x100, 0x23, 32) == [0x1F] * 32
    assert result.pixels(0x100, 0x24, 1) == [0]
    assert "display=04040 mode=01 blank=0" in result.output


def test_gpu_status(run):
    p = Test()
    p.write(GP1, 0x0400_0002)
    p.write(I_STAT, 0)
    gpu_words(p, [0x1F00_0000, *SLOW_FILL, *SLOW_FILL])
    p.get("busy", GP1)
    # The GPU takes the nops one by one, and is ready for the next each time.
    top = p.repeat(S0, 200)
    p.write(GP0, 0)
    p.again(S0, top)
    p.li(T0, GP1)
    p.li(T1, GPU_IDLE | GPU_DMA_REQUEST)
    top = p.label()
    p.load(T2, 0, T0)
    p.op_and(T3, T2, T1)
    p.beq(T3, ZERO, top)
    p.record("first ready")
    p.wait(GP1, GPU_IDLE, GPU_IDLE)
    p.get("idle", GP1)
    p.get("interrupt", I_STAT)
    p.write(GP1, 0x0200_0000)
    p.get("acknowledged", GP1)
    values = run(p).values
    # Commands wait in the queue. That hides that the GPU is ready, but no more.
    flags = GPU_IDLE | GPU_DMA_REQUEST | GPU_IRQ
    assert values["busy"] & flags == GPU_IRQ
    assert values["first ready"] & flags == flags
    assert values["idle"] & flags == flags
    assert values["interrupt"] & IRQ_GPU
    assert values["acknowledged"] & flags == flags & ~GPU_IRQ


def test_gpu_dma(run):
    p = Test()
    # Three list entries, not in the order of their addresses.
    entries = [BUFFER + 0x100, BUFFER, BUFFER + 0x80]
    for i, entry in enumerate(entries):
        link = entries[i + 1] & 0xFF_FFFF if i < 2 else 0xFF_FFFF
        p.to_ram(entry, [3 << 24 | link, *fill(0x40 * i, 8, 16, 2, 0xF8 << 8 * i)], 0x10000 + 0x100 * i)
    p.write(I_STAT, 0)
    p.write(0x1F80_10F4, 0x0084_0000)
    p.write(GP1, 0x0400_0002)
    p.dma(2, entries[0], 0, DMA_LIST | DMA_FROM_RAM)
    p.get("interrupt", I_STAT)
    p.wait(GP1, GPU_IDLE, GPU_IDLE)

    # Back to RAM.
    p.write(GP1, 0x0400_0003)
    gpu_words(p, [0xC000_0000, 8 << 16, 1 << 16 | 160])
    p.dma(2, BUFFER + 0x1000, 5 << 16 | 16, DMA_SLICES)
    result = run(p)
    want = [0x001F] * 16 + [0] * 48 + [0x03E0] * 16 + [0] * 48 + [0x7C00] * 16 + [0] * 16
    assert result.pixels(0, 9, 160) == want
    assert result.halves(BUFFER + 0x1000, 160) == want
    assert result.values["interrupt"] & IRQ_DMA


def test_cpu_and_dma_share_gpu_queue(run):
    """The CPU and a DMA wait for the same place in a full queue. Neither may lose a word."""
    blue = 0x7C00
    commands = [word for i in range(200) for word in fill(16 * (i % 64), 16 + i // 64, 16, 1, 0xF8_0000)]
    p = Test()
    p.to_ram(BUFFER, commands + [0] * (-len(commands) % 16), 0x10000)
    p.write(I_STAT, 0)
    gpu_words(p, SLOW_FILL * 4)
    p.start_dma(2, BUFFER, (len(commands) + 15) // 16 << 16 | 16, DMA_SLICES | DMA_FROM_RAM)
    p.write(GP0, 0x1F00_0000)
    p.wait(I_STAT, IRQ_GPU, IRQ_GPU)
    p.end_dma(2)
    p.wait(GP1, GPU_IDLE, GPU_IDLE)
    result = run(p)
    for i in range(200):
        assert result.pixels(16 * (i % 64), 16 + i // 64, 16) == [blue] * 16, f"fill {i}"


def test_clear_list_dma(run):
    p = Test()
    p.dma(6, BUFFER + 0x3C, 16, DMA_TRIGGER)
    result = run(p)
    links = [0xFF_FFFF] + [(BUFFER & 0xFF_FFFF) + 4 * i for i in range(15)]
    assert result.words(BUFFER, 17) == [*links, 0]


def test_sound_ram(run):
    rng = random.Random(1)
    sound = [rng.getrandbits(32) for _ in range(64)]
    fifo = [rng.getrandbits(16) for _ in range(9)]
    p = Test()
    p.to_ram(BUFFER, sound, 0x10000)

    # The CPU's port, with the address set by a halfword store.
    p.write(SPU_ADDR, 0x0200, 2)
    p.write(SPU_ATTR, 0xC010, 2)
    for value in fifo:
        p.write(SPU_FIFO, value, 2)
    p.get("manual", SPU_STATX, 2)
    p.write(SPU_ADDR, 0x0200, 2)
    for i in range(4):
        p.get(f"fifo {i}", SPU_FIFO, 2)

    # Word stores. The first sets both addresses. The second is a halfword for
    # the FIFO, and lands in the upper half of a word.
    p.write(SPU_IRQ_ADDR, 0x0300_0999)
    p.write(SPU_FIFO, 0x1111, 2)
    p.write(SPU_FIFO, 0xC010_2222)
    p.get("addresses", SPU_IRQ_ADDR)

    p.write(SPU_ADDR, 0x0400, 2)
    p.write(SPU_ATTR, 0xC020, 2)
    p.get("to sound ram", SPU_STATX, 2)
    p.dma(4, BUFFER, 4 << 16 | 16, DMA_SLICES | DMA_FROM_RAM)
    p.write(SPU_ADDR, 0x0400, 2)
    p.write(SPU_ATTR, 0xC030, 2)
    p.get("from sound ram", SPU_STATX, 2)
    p.dma(4, BUFFER + 0x1000, 4 << 16 | 16, DMA_SLICES)

    result = run(p)
    assert result.values == {
        "manual": 0x0010,
        **{f"fifo {i}": fifo[i] for i in range(4)},
        "addresses": 0x0300_0999,
        "to sound ram": 0x01A0,
        "from sound ram": 0x02B0,
    }
    assert result.halves(SOUND_RAM + 0x1000, 9) == fifo
    assert result.halves(SOUND_RAM + 0x1800, 3) == [0x1111, 0x2222, 0]
    assert result.words(SOUND_RAM + 0x2000, 64) == sound
    assert result.words(BUFFER + 0x1000, 64) == sound


def test_sound_interrupt(run):
    p = Test()
    p.write(I_STAT, 0)
    p.write(SPU_IRQ_ADDR, 0x0404, 2)
    p.write(SPU_ADDR, 0x0400, 2)
    p.write(SPU_ATTR, 0xC060, 2)
    p.dma(4, BUFFER, 1 << 16 | 8, DMA_SLICES | DMA_FROM_RAM)
    p.get("not yet", SPU_STATX, 2)
    p.get("no request", I_STAT)
    p.dma(4, BUFFER, 1 << 16 | 8, DMA_SLICES | DMA_FROM_RAM)
    p.get("reached", SPU_STATX, 2)
    p.get("request", I_STAT)
    p.write(SPU_ATTR, 0xC020, 2)
    p.get("acknowledged", SPU_STATX, 2)
    values = run(p).values
    assert values.pop("no request") & IRQ_SPU == 0
    assert values.pop("request") & IRQ_SPU
    assert values == {"not yet": 0x01A0, "reached": 0x01E0, "acknowledged": 0x01A0}


def test_voice(run):
    # A block that repeats, with a loud constant level.
    block = [0x7777_0700, 0x7777_7777, 0x7777_7777, 0x7777_7777]
    p = Test()
    p.to_ram(BUFFER, block, 0x10000)
    p.write(SPU_ADDR, 0x0400, 2)
    p.write(SPU_ATTR, 0xC020, 2)
    p.dma(4, BUFFER, 1 << 16 | 4, DMA_SLICES | DMA_FROM_RAM)
    p.write(0x1F80_1D80, 0x3FFF_3FFF)
    voice = 0x1F80_1C10
    p.write(voice, 0x0000_3FFF)  # Only on the left
    p.write(voice + 4, 0x0400_1000)
    p.write(voice + 8, 0x0000_000F)
    p.get("registers", voice + 4)
    p.get("silent", voice + 12, 2)
    p.write(SPU_KEY_ON, 1 << 1)
    p.wait(SPU_ENDX, 1 << 1, 1 << 1)
    p.record("ended")
    p.delay(5000)
    p.get("envelope", voice + 12, 2)
    result = run(p)
    assert result.values == {"registers": 0x0400_1000, "silent": 0, "ended": 2, "envelope": 0x7FFF}
    left, right = result.loudest()
    assert left > 5000
    assert right == 0


def bcd(value):
    return value // 10 << 4 | value % 10


def disc_image(path, sectors):
    """Sectors of 2336 bytes, from the subheader on, starting at 00:02:00."""
    with path.open("wb") as file:
        for i, sector in enumerate(sectors):
            minute, second, frame = (i + 150) // 4500, (i + 150) // 75 % 60, (i + 150) % 75
            assert len(sector) == 2336
            file.write(b"\0" + b"\xff" * 10 + b"\0" + bytes([bcd(minute), bcd(second), bcd(frame), 2]) + sector)
    return path


def cd_write(p, bank, register, value):
    p.write(CD, bank, 1)
    p.write(CD + register, value, 1)


def cd_command(p, command, *parameters):
    p.write(CD, 0, 1)
    for value in parameters:
        p.write(CD + 2, value, 1)
    p.write(CD + 1, command, 1)


def cd_interrupt(p, number, name=None):
    """Wait for a response, record its first byte and acknowledge it."""
    p.write(CD, 1, 1)
    p.wait(CD + 3, 7, number, 1)
    if name:
        p.get(name, CD + 1, 1)
    p.write(CD + 3, 7, 1)


SETLOC, READN, SETMODE = 0x02, 0x06, 0x0E


@pytest.mark.parametrize("disc_latency", (0, 900000))
def test_disc(run, tmp_path, disc_latency):
    rng = random.Random(2)
    sectors = [bytes([0, 0, 8, 0] * 2) + rng.randbytes(2328) for _ in range(8)]
    p = Test()
    p.write(I_STAT, 0)
    cd_write(p, 1, 2, 0x1F)
    cd_command(p, SETLOC, 0x00, 0x02, 0x05)
    cd_interrupt(p, 3, "setloc")
    p.get("request", I_STAT)
    cd_command(p, SETMODE, 0x80)
    cd_interrupt(p, 3)
    p.start_lines()
    cd_command(p, READN)
    cd_interrupt(p, 3)
    cd_interrupt(p, 1, "sector")
    p.get_lines("lines")
    cd_write(p, 0, 3, 0x80)
    p.wait(CD, 0x40, 0x40, 1)
    p.get("first byte", CD + 2, 1)
    p.write(CD + 3, 0, 1)
    cd_interrupt(p, 1)
    cd_write(p, 0, 3, 0x80)
    p.wait(CD, 0x40, 0x40, 1)
    p.dma(3, BUFFER, 1 << 16 | 512, DMA_TRIGGER)
    result = run(p, disc=disc_image(tmp_path / "disc.bin", sectors), disc_latency=disc_latency)
    assert result.values["setloc"] == 0x02
    assert result.values["request"] & IRQ_CD
    assert result.values["sector"] == 0x22
    assert result.values["first byte"] == sectors[5][8]
    assert result.memory[BUFFER & 0x1F_FFFF :][:2048] == sectors[6][8 : 8 + 2048]
    # The console's time stops while the disc is late, so it cannot tell.
    assert 105 <= result.values["lines"] <= 115


def test_disc_audio(run, tmp_path):
    # Stereo XA-ADPCM with a loud left channel and a silent right one.
    group = bytes(16) + bytes([0x07] * 112)
    sector = bytes([1, 1, 0x64, 1] * 2) + group * 18 + bytes(24)
    p = Test()
    p.write(0x1F80_1D80, 0x3FFF_3FFF)
    p.write(0x1F80_1DB0, 0x7FFF_7FFF)
    p.write(SPU_ATTR, 0xC001, 2)
    cd_write(p, 1, 2, 0x1F)
    cd_command(p, SETMODE, 0xC0)
    cd_interrupt(p, 3)
    cd_command(p, READN)
    cd_interrupt(p, 3)
    p.delay(100000)
    left, right = run(p, disc=disc_image(tmp_path / "disc.bin", [sector] * 8)).loudest()
    assert left > 5000
    assert right == 0


def sio_select(p):
    p.write(SIO_CTRL, 0, 2)
    p.write(SIO_CTRL, 0x1003, 2)


def sio_exchange(p, value, name=None, last=False):
    p.write(SIO_DATA, value, 1)
    p.wait(SIO_STAT, 2, 2)
    p.read(SIO_DATA, 1)
    if name:
        p.record(name)
    if not last:
        p.wait(I_STAT, IRQ_SIO, IRQ_SIO)
        p.write(SIO_CTRL, 0x1013, 2)
        p.write(I_STAT, ~IRQ_SIO & 0xFFFFFFFF)


def test_controller(run):
    p = Test()
    p.write(SIO_BAUD, 0x88, 2)
    p.write(I_STAT, 0)
    sio_select(p)
    for i, value in enumerate((0x01, 0x42, 0, 0, 0)):
        sio_exchange(p, value, f"reply {i}", last=i == 4)
    assert list(run(p, buttons=0xBF7E).values.values()) == [0xFF, 0x41, 0x5A, 0x7E, 0xBF]


@pytest.mark.parametrize("card_latency", (1000, 200000))
def test_memory_card(run, tmp_path, card_latency):
    rng = random.Random(3)
    image = bytearray(rng.randbytes(128 * 1024))
    card = tmp_path / "card.mcr"
    card.write_bytes(image)
    new = rng.randbytes(128)

    def address(frame):
        return [0, 0, frame >> 8, frame & 0xFF]

    p = Test()
    p.write(SIO_BAUD, 0x10, 2)
    p.write(I_STAT, 0)
    for name, frame in (("first", 200), ("second", 1001)):
        p.start_lines()
        sio_select(p)
        for i, value in enumerate([0x81, ord("R"), *address(frame), *[0] * 134]):
            sio_exchange(p, value, f"{name} {i}", last=i == 139)
        p.get_lines(f"{name} lines")
        if name == "first":
            sio_select(p)
            check = frame + 1 >> 8 ^ frame + 1 & 0xFF
            for value in new:
                check ^= value
            message = [0x81, ord("W"), *address(frame + 1), *new, check, 0, 0, 0]
            for i, value in enumerate(message):
                sio_exchange(p, value, "written" if i == len(message) - 1 else None, last=i == len(message) - 1)
    result = run(p, card=card, card_latency=card_latency, steps=6000000)

    for name, frame in (("first", 200), ("second", 1001)):
        reply = bytes(result.values[f"{name} {i}"] for i in range(140))
        data = image[128 * frame : 128 * (frame + 1)]
        assert reply[10:138] == data, name
        assert reply[139:] == b"G", name
        assert result.values[f"{name} lines"] < 100, name
    assert result.values["written"] == ord("G")
    image[128 * 201 : 128 * 202] = new
    assert card.read_bytes() == image


def test_mdec(run):
    rng = random.Random(4)
    table = [2] * 64
    pixels = [[(rng.randrange(256), 9 * x, 9 * y) for y in range(16) for x in range(16)] for _ in range(2)]
    data = [mdec_model.words(mdec_model.encode_macroblock(block, table, table, 2)) for block in pixels]
    decode = [[0x3800_0000 | len(words)] for words in data]  # 15-bit color
    dense = [0x3800_0000 | 768, *[0x0005_0005] * 768]  # Four macroblocks
    tables = [
        0x4000_0001,
        *mdec_model.table_words(table + table),
        0x6000_0000,
        *mdec_model.scale_words(mdec_model.SCALE),
    ]
    model = mdec_model.Mdec()
    for word in [*tables, *decode[0], *data[0], *decode[1], *data[1], *dense]:
        model.write(word)
    assert len(model.out) == 6 * 128

    p = Test()
    p.write(MDEC_CONTROL, 0x8000_0000)
    p.get("reset", MDEC_CONTROL)
    p.write(MDEC_CONTROL, 0x6000_0000)
    # Longer than the FIFO, so the CPU has to wait.
    p.copy(p.place(0x10000, struct.pack(f"<{len(tables)}I", *tables)), MDEC_DATA, len(tables))

    p.to_ram(BUFFER, data[0], 0x11000)
    p.write(MDEC_DATA, decode[0][0])
    p.start_dma(1, BUFFER + 0x1000, 4 << 16 | 32, DMA_SLICES)
    p.start_dma(0, BUFFER, len(data[0]) // 32 << 16 | 32, DMA_SLICES | DMA_FROM_RAM)
    p.end_dma(0)
    p.end_dma(1)

    # The CPU writes the next one, and reads the second half.
    p.to_ram(BUFFER + 0x2000, data[1], 0x12000)
    p.write(MDEC_DATA, decode[1][0])
    p.start_dma(1, BUFFER + 0x3000, 2 << 16 | 32, DMA_SLICES)
    p.copy(BUFFER + 0x2000, MDEC_DATA, len(data[1]))
    p.end_dma(1)
    for i in range(64):
        p.wait(MDEC_CONTROL, 0x8000_0000, 0)
        p.get(f"word {i}", MDEC_DATA)
    p.get("end", MDEC_CONTROL)

    # Blocks without zeros, faster than the MDEC decodes them. The CPU has to
    # wait for space.
    p.write(MDEC_DATA, dense[0])
    p.start_dma(1, BUFFER + 0x4000, 16 << 16 | 32, DMA_SLICES)
    p.li(T0, MDEC_DATA)
    p.li(T1, dense[1])
    top = p.repeat(T3, 768 // 16)
    for _ in range(16):
        p.store(T1, 0, T0)
    p.again(T3, top)
    p.end_dma(1)
    result = run(p)
    assert result.words(BUFFER + 0x1000, 128) == model.out[:128]
    assert result.words(BUFFER + 0x3000, 64) == model.out[128:192]
    assert [result.values[f"word {i}"] for i in range(64)] == model.out[192:256]
    assert result.words(BUFFER + 0x4000, 512) == model.out[256:]
    assert result.values["reset"] == 0x8004_0000
    assert result.values["end"] >> 31 == 1


def test_cop2(run):
    """GTE instructions, with stalls for memory, and stores while the cache is isolated."""
    ir1, zsf = 9, 9  # Data and control register 9
    p = Test()
    p.li(T1, 12)
    p.li(T0, BUFFER)
    p.store(T1, 0, T0)
    p.li(T2, CU2 | 1 << 16)
    p.mtc0(T2, STATUS)
    p.store(ZERO, 0, T0)
    p.nop(4)
    p.li(T2, CU2)
    p.mtc0(T2, STATUS)
    p.emit(0x48C0_0000 | T1 << 16 | zsf << 11)  # ctc2
    p.emit(0xC800_0000 | T0 << 21 | ir1 << 16)  # lwc2
    p.emit(0x4A00_0028)  # SQR
    p.emit(0xE800_0000 | T0 << 21 | ir1 << 16 | 4)  # swc2
    p.load(T2, 4, T0)
    p.record("square")
    p.emit(0x4840_0000 | T2 << 16 | zsf << 11, 0)  # cfc2
    p.record("control")
    p.li(T1, 7)
    p.emit(0x4880_0000 | T1 << 16 | ir1 << 11)  # mtc2
    p.emit(0x4800_0000 | T2 << 16 | ir1 << 11, 0)  # mfc2
    p.record("moved")
    assert run(p).values == {"square": 144, "control": 12, "moved": 7}


@pytest.mark.parametrize("seed", (0, 2))
def test_gte_program(run_rom, seed):
    run_rom(gte_program.program(seed), latency=23, steps=100000)


def test_bios(run_rom):
    if not BIOS.is_file():
        pytest.skip("Set BIOS to a 512 KiB SCPH-1001 image to boot it")
    run_rom(BIOS.read_bytes())
