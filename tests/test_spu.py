import random
from pathlib import Path

import pytest
import spu_model
from harness import run_verilog

HERE = Path(__file__).resolve().parent

# The settings of the BIOS start-up sound, from 1F801DC0h.
BIOS_REVERB = [0x033d, 0x0231, 0x7e00, 0x5000, 0xb400, 0xb000, 0x4c00, 0xb000,
               0x6000, 0x5400, 0x1ed6, 0x1a31, 0x1d14, 0x183b, 0x1bc2, 0x16b2,
               0x1a32, 0x15ef, 0x15ee, 0x1055, 0x1334, 0x0f2d, 0x11f6, 0x0c5d,
               0x1056, 0x0ae1, 0x0ae0, 0x07a2, 0x0464, 0x0232, 0x8000, 0x8000]  # fmt: skip
BIOS_AREA = 0xe128

PITCHES = (0, 0x0123, 0x0800, 0x1000, 0x2000, 0x3fff, 0x4000, 0x7000)


class Scenario:
    """Sound RAM, CD audio, and a list of writes in the format of spu_tb.sv."""

    def __init__(self, seed: int, ticks: int) -> None:
        self.rng = random.Random(seed)
        self.ticks = ticks
        self.ram = bytearray(0x80000)
        self.stim: list[tuple[int, str, int, int]] = []
        self.cd = [(self.rng.randrange(-0x8000, 0x8000), self.rng.randrange(-0x8000, 0x8000)) for _ in range(ticks)]
        self.samples: list[int] = []
        self.fill_ram()

    def noise_blocks(self, count, first=0, last=0):
        """ADPCM blocks of random samples, with these flags in the first and last ones."""
        data = bytearray()
        for i in range(count):
            flags = last if i == count - 1 else first if i == 0 else 0
            data += bytes([self.rng.randrange(128), flags]) + self.rng.randbytes(14)
        return data

    def fill_ram(self):
        for address, count, last, first in (
            (0x1000, 20, 3, 4),
            (0x2008, 10, 1, 0),  # An odd multiple of 8 takes two lines
            (0x3000, 8, 3, 0),
            (0x60010, 12, 3, 4),
            (0x4000, 6, 2, 0),
        ):
            self.ram[address : address + 16 * count] = self.noise_blocks(count, first, last)
            self.samples.append(address // 8)
        # Any flags anywhere, with loops into this region.
        for address in range(0x5000, 0x5800, 16):
            flags = self.rng.choice((0, 0, 0, 1, 2, 3, 4, 6, 7))
            self.ram[address : address + 16] = self.noise_blocks(1, last=flags)
        self.samples.append(0x5000 // 8)
        for address in range(0x70100, 0x7ff80, 2):
            self.ram[address : address + 2] = self.rng.randrange(-200, 200).to_bytes(2, "little", signed=True)
        # Two sounds that go on from the end of sound RAM to its start.
        self.ram[0x7ff80:] = self.noise_blocks(8)
        self.ram[:0x100] = self.noise_blocks(16, last=3)
        self.samples += [0xfff8, 0xfffb]

    def write(self, tick, offset, value, kind="W"):
        self.stim.append((tick, kind, offset, value & 0xffff))

    def write_pair(self, tick, offset, low, high):
        """Write two registers, together or one by one."""
        if self.rng.random() < 0.5:
            self.stim.append((tick, "D", offset, (high & 0xffff) << 16 | low & 0xffff))
        else:
            self.write(tick, offset, low)
            self.write(tick, offset + 2, high)

    def volume(self):
        if self.rng.random() < 0.3:
            return 0x8000 | self.rng.randrange(0x8000) & 0x707f  # A sweep
        return self.rng.randrange(0x8000)

    def set_voice(self, tick, n):
        base = 16 * n
        self.write_pair(tick, base, self.volume(), self.volume())
        pitch = self.rng.choice((*PITCHES, self.rng.randrange(0x10000)))
        self.write_pair(tick, base + 4, pitch, self.rng.choice(self.samples))
        self.write_pair(tick, base + 8, self.rng.randrange(0x10000), self.rng.randrange(0x10000))

    def set_key(self, tick, offset, n, kind="W"):
        self.write(tick, offset + 2 * (n >> 4), 1 << (n & 15), kind)

    def play(self):
        """Set up everything, start all voices, then change things at random."""
        rng = self.rng
        self.write_pair(0, 0x180, 0x3fff, 0x37ef)
        self.write_pair(0, 0x184, 0x5ebc, 0x5ebc)
        self.write_pair(0, 0x1b0, 0x3fff, 0x2000)
        self.write_pair(0, 0x190, 0x4081, 0x0010)
        self.write_pair(0, 0x194, 0x0020, 0x0040)
        self.write_pair(0, 0x198, 0x0f3f, 0x0081)
        self.write(0, 0x1ac, 0x0004)
        attr = 0xc000 | 12 << 10 | 1 << 8 | 0xc5
        self.write(0, 0x1aa, attr)
        for n in range(24):
            self.set_voice(0, n)
        self.write_pair(1, 0x188, 0xffff, 0x00ff)
        for tick in range(2, self.ticks):
            n = rng.randrange(24)
            roll = rng.random()
            if roll < 0.04:
                self.set_voice(tick, n)
                self.set_key(tick, 0x188, n)
            elif roll < 0.07:
                self.set_key(tick, 0x18c, n)
            elif roll < 0.10:
                # Neither write may be lost or done twice.
                offset = rng.choice((0x188, 0x18c))
                self.set_key(tick, offset, n)
                self.set_key(tick, offset, rng.randrange(24), "L")
            elif roll < 0.12:
                self.write(tick, 16 * n + 12, rng.randrange(0x10000))
            elif roll < 0.14:
                self.write(tick, 16 * n + 14, rng.choice(self.samples))
            elif roll < 0.15:
                self.write_pair(tick, 16 * n + 12, rng.randrange(0x8000), rng.choice(self.samples))
            elif roll < 0.17:
                self.write(tick, 16 * n + 4, rng.randrange(0x10000))
            elif roll < 0.18:
                attr = rng.choice((0xc0c1, 0x8080, 0xc0c5, 0xc045, 0x40c5)) | rng.randrange(0x40) << 8
                self.write(tick, 0x1aa, attr)
            elif roll < 0.20:
                self.write(tick, 0x180 + 2 * rng.randrange(2), self.volume())
            elif roll < 0.22:
                offset = rng.choice((0x190, 0x194, 0x198))
                self.write_pair(tick, offset, rng.getrandbits(16) & rng.getrandbits(16), rng.getrandbits(8))
            elif roll < 0.24:
                self.write_pair(tick, rng.choice((0x184, 0x1b0)), rng.getrandbits(16), rng.getrandbits(16))
            elif roll < 0.25:
                # Start all voices, and again with other sounds while the first
                # blocks are being decoded. There isn't time for that many sounds
                # that take two lines a block.
                aligned = [address for address in self.samples if address % 2 == 0]
                for t in range(tick, min(tick + 2, self.ticks)):
                    for voice in range(24):
                        self.write(t, 16 * voice + 6, rng.choice(aligned))
                    self.write_pair(t, 0x188, 0xffff, 0x00ff)
            elif roll < 0.30:
                self.stim.append((tick, "R", rng.randrange(0x100) * 4, rng.getrandbits(32)))

            if rng.random() < 0.1:
                self.interrupt(tick)
            if rng.random() < 0.1:
                self.write(tick, 0x1aa, attr & ~0x40)
                self.write(tick, 0x1aa, attr)

    def interrupt(self, tick):
        """Set an interrupt address that something may read or write."""
        rng = self.rng
        roll = rng.random()
        if roll < 0.5:
            self.write(tick, 0x1a4, rng.choice(self.samples) + rng.randrange(6))
        elif roll < 0.6:
            self.write(tick, 0x1a4, rng.randrange(0x200))
            self.write(tick, 0x1ac, rng.choice((0x0000, 0x0004, 0x0008)))
        elif roll < 0.8:
            self.write(tick, 0x1a4, rng.randrange(0xe000, 0x10000))
        else:
            # Next to an access, or at it.
            address = 0x8000 + rng.randrange(0x400) * 4
            self.write(tick, 0x1a4, address // 8 + rng.choice((0, 0, 0, 1)))
            kind = rng.choice("SHT")
            if kind == "H":
                self.stim.append((tick, kind, address + rng.choice((0, 2)), rng.getrandbits(16)))
            else:
                self.stim.append((tick, kind, address, rng.getrandbits(32)))

    def reverb(self, tick, area, registers):
        self.write(tick, 0x1a2, area)
        for i in range(0, 32, 2):
            self.write_pair(tick, 0x1c0 + 2 * i, registers[i], registers[i + 1])

    def store(self, tick, kind, address):
        value = self.rng.randrange(-0x2000, 0x2000) & 0xffff | (self.rng.randrange(-0x2000, 0x2000) & 0xffff) << 16
        self.stim.append((tick, kind, address, value))

    def bios_reverb(self, shorten):
        """The BIOS settings, with other writes to sound RAM during the reverb unit's own.

        The delays are longer than these tests, unless shortened by this many bits.
        """
        rng = self.rng
        registers = [r >> shorten if i < 2 or 10 <= i < 30 else r for i, r in enumerate(BIOS_REVERB)]
        self.reverb(0, BIOS_AREA, registers)
        last = self.ticks - 200
        for tick in range(10, last):
            if tick % 8 < 2:
                for _ in range(120):
                    self.store(tick, "C", 0x70000 + rng.randrange(0x40) * 4)
            elif rng.random() < 0.2:
                self.store(tick, "S", 0x70940 + rng.randrange(0x1000) * 4)
        # These are not in the unit's copy, but 60000h below it.
        for _ in range(16):
            self.store(last - 1, "S", 0x10000 + rng.randrange(0x40) * 4)
        # Listen to what the writes before those left: only echoes from the start
        # of the work area, which now has them at its start.
        self.reverb(last, 0xe000, [0, 0, 0, 0x7fff, 0, 0, 0, 0] + [0] * 24)

    def random_reverb(self):
        """Any settings, with work areas of any size."""
        rng = self.rng
        for tick in range(0, self.ticks - 10, 60):
            area = rng.choice((rng.randrange(0x10000), rng.randrange(0xe000, 0x10000), 0xfffe))
            registers = [rng.getrandbits(16) for _ in range(32)]
            for i in (0, 1, *range(10, 30)):
                if rng.random() < 0.4:
                    registers[i] = rng.randrange(0x40)
            self.reverb(tick, area, registers)

    def model(self):
        """Return the lines that spu_tb.sv should log."""
        spu = spu_model.Spu(bytearray(self.ram))
        rows = []
        stim = iter(self.stim)
        row = next(stim, None)

        def take(tick, kinds):
            nonlocal row
            while row is not None and row[0] == tick and row[1] in kinds:
                _, kind, address, value = row
                if kind in "WL":
                    spu.write(address, value)
                elif kind == "D":
                    spu.write(address, value & 0xffff)
                    spu.write(address + 2, value >> 16)
                elif kind in "SC":
                    spu.store(address, value.to_bytes(4, "little"))
                elif kind == "H":
                    spu.store(address, value.to_bytes(2, "little"))
                elif kind == "T":
                    spu.load(address)
                row = next(stim, None)

        for tick in range(self.ticks):
            take(tick, "WDRSHT")
            spu.cd = self.cd[tick]
            left, right = spu.tick()
            take(tick, "LC")
            envx = spu.voices[tick % 24].level & 0xffff
            rows.append(f"{left} {right} {envx:04x} {spu.endx:06x} {spu.irq:d}")
        assert row is None
        return rows

    def save(self, directory: Path) -> None:
        order = {"W": 0, "D": 0, "R": 0, "S": 0, "H": 0, "T": 0, "L": 1, "C": 2}
        self.stim.sort(key=lambda x: (x[0], order[x[1]]))
        with open(directory / "ram.hex", "w") as f:
            f.writelines(self.ram[i : i + 16][::-1].hex() + "\n" for i in range(0, len(self.ram), 16))
        with open(directory / "stim.txt", "w") as f:
            f.writelines(f"{tick} {kind} {address:x} {value:x}\n" for tick, kind, address, value in self.stim)
        with open(directory / "cd.txt", "w") as f:
            f.writelines(f"{left} {right}\n" for left, right in self.cd)


def simulate(directory: Path, name: str, **plusargs: int) -> tuple[list[str], bool]:
    """Return the line for each tick, and whether the SPU reported an overrun."""
    run_verilog(
        toplevel="spu_tb",
        filesets=["rtl"],
        entities=["spu"],
        verilog_sources=[HERE / "spu_tb.sv"],
        build_name=f"spu_tb_{name}",
        run_dir=directory,
        plusargs=[f"+{key}={value}" for key, value in plusargs.items()],
    )
    *lines, last = (directory / "out.txt").read_text().splitlines()
    assert last in ("overrun 0", "overrun 1")
    return lines, last == "overrun 1"


def check(scenario: Scenario, directory: Path, name: str, **plusargs: int) -> None:
    scenario.save(directory)
    expected = scenario.model()
    lines, overrun = simulate(directory, name, ticks=scenario.ticks, **plusargs)
    assert not overrun
    assert len(lines) == scenario.ticks
    for tick, (got, want) in enumerate(zip(lines, expected)):
        assert got == want, f"tick {tick}: rtl {got} model {want}"
    assert len(set(lines)) > scenario.ticks // 2


@pytest.mark.parametrize("seed", range(3))
def test_spu_matches_model(tmp_path: Path, seed: int) -> None:
    scenario = Scenario(seed, 700)
    scenario.play()
    scenario.bios_reverb(shorten=8 if seed else 0)
    check(scenario, tmp_path, f"bios_{seed}")


@pytest.mark.parametrize("seed", range(3, 5))
def test_spu_random_reverb(tmp_path: Path, seed: int) -> None:
    scenario = Scenario(seed, 700)
    scenario.play()
    scenario.random_reverb()
    check(scenario, tmp_path, f"reverb_{seed}")


def test_spu_rates_that_never_step(tmp_path: Path) -> None:
    # The slowest rate would take 32768 ticks for a step. Get the counters to four
    # ticks before one with faster rates first.
    scenario = Scenario(7, 330)
    write = scenario.write
    write(0, 0x1aa, 0xc000)
    for n in range(2):
        write(0, 16 * n + 4, 0x1000)
        write(0, 16 * n + 6, 0x1000 // 8)
        write(0, 16 * n + 8, 0x000f)  # The fastest attack, and no decay
    write(1, 0x188, 0x0003)
    write(20, 0x18c, 0x0001)
    for tick, shift, step in ((0, 31, 3), (40, 18, 0), (40 + 127, 25, 0), (40 + 127 + 126, 31, 3)):
        rate = shift << 2 | step
        for offset in (0x000, 0x002, 0x010, 0x012, 0x180, 0x182):
            write(tick, offset, 0x8000 | rate)
        write(tick, 0x00a, shift)  # Release
        write(tick, 0x01a, 0x4000 | rate << 6)  # Sustain, falling
    scenario.save(tmp_path)
    expected = scenario.model()
    assert {expected[tick].split()[2] for tick in range(24, 330, 24)} == {"7fff"}
    lines, _ = simulate(tmp_path, "never", ticks=scenario.ticks)
    assert lines == expected


def test_spu_interrupt(tmp_path: Path) -> None:
    """Each thing that raises the interrupt, at ticks worked out by hand."""
    scenario = Scenario(8, 600)
    write = scenario.write

    def expect(tick, address, attr=0xc040):
        # Acknowledge, then wait for this address.
        write(tick, 0x1a4, address // 8)
        write(tick, 0x1aa, attr & ~0x40)
        write(tick, 0x1aa, attr)

    write(0, 0x1ac, 0x0004)
    # The right CD buffer gets its halfword 64 in tick 64.
    expect(0, 0x0480)
    # A voice started in tick 71 plays the first of its 28 samples a block in
    # tick 75.
    write(70, 0x004, 0x1000)
    write(70, 0x006, 0x1000 // 8)
    write(71, 0x188, 0x0001)
    expect(70, 0x1030)  # 75 + 3 * 28 = 159
    expect(190, 0x1058)  # Sample 12 of the block at 75 + 5 * 28: 227
    # Writes and reads.
    expect(240, 0x8000)
    scenario.stim.append((245, "S", 0x8004, 0))
    scenario.stim.append((247, "H", 0x8002, 0))
    scenario.stim.append((250, "H", 0x8000, 0))
    expect(255, 0x8000)
    scenario.stim.append((260, "T", 0x8000, 0))
    # Not with the SPU or the interrupt off.
    expect(265, 0x8000, 0x4040)
    scenario.stim.append((270, "T", 0x8000, 0))
    expect(275, 0x8000, 0x8000)
    scenario.stim.append((280, "T", 0x8000, 0))
    # The left side runs in even ticks, and moves 2 bytes each time. It gets to
    # 40h bytes in 32 of them. That goes for a reflection too, though the reverb
    # is off. Then it goes on to the other halfwords of the same 8 bytes.
    scenario.reverb(300, 0x41000 // 8, [0] * 16 + [0x80 // 8] + [0] * 15)
    expect(300, 0x410c0)
    expect(365, 0x410c0)
    # The capture buffers are off when they get to the same place again.
    expect(370, 0x0480)
    write(370, 0x1ac, 0x0000)

    scenario.save(tmp_path)
    lines, _ = simulate(tmp_path, "interrupt", ticks=scenario.ticks)
    assert lines == scenario.model()
    irq = [line.endswith("1") for line in lines]
    assert [tick for tick in range(1, 600) if irq[tick] and not irq[tick - 1]] == [64, 159, 227, 250, 260, 364]


def test_spu_interrupt_repeats(tmp_path: Path) -> None:
    # A voice goes on reading its block, so an interrupt that is acknowledged
    # early comes back until the block ends.
    scenario = Scenario(9, 60)
    write = scenario.write
    write(0, 0x004, 0x1000)
    write(0, 0x006, 0x1000 // 8)
    write(0, 0x188, 0x0001)
    write(0, 0x1a4, 0x1000 // 8)
    for tick in range(60):
        write(tick, 0x1aa, 0xc000)
        write(tick, 0x1aa, 0xc040)
    scenario.save(tmp_path)
    lines, _ = simulate(tmp_path, "interrupt_repeats", ticks=scenario.ticks)
    assert [tick for tick, line in enumerate(lines) if line.endswith("1")] == list(range(4, 32))


def test_spu_reset(tmp_path: Path) -> None:
    scenario = Scenario(5, 200)
    scenario.play()
    # The capture buffers start over: they get here in tick 4.
    scenario.write(1, 0x1a4, 0x0001)
    scenario.reverb(0, BIOS_AREA, BIOS_REVERB)
    check(scenario, tmp_path, "reset", restart=150)


@pytest.mark.parametrize("late", ("tick", "block"))
def test_spu_overrun(tmp_path: Path, late: str) -> None:
    scenario = Scenario(6, 40)
    scenario.play()
    scenario.save(tmp_path)
    # A tick takes at least 24 * 15 clocks, and a block has at least 7 ticks.
    plusargs = {"period": 368, "busy": 300} if late == "tick" else {"latency": 2000}
    _, overrun = simulate(tmp_path, f"overrun_{late}", ticks=scenario.ticks, **plusargs)
    assert overrun
