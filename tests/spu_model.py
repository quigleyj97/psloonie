"""Bit-exact model of the SPU in rtl/spu/spu.vhdl, after the psx-spx notes.

It runs one 44.1 kHz tick at a time. Register writes between ticks take effect
at the next one, as in the RTL. A voice stays silent for four ticks after Key On,
while the RTL fetches and decodes its first block. Voices read the whole 512 KiB
of sound RAM, but the reverb unit works on its own copy of the top 64 KiB, which
CPU writes update and which reverb writes never leave.

The interrupt follows what the hardware reads and writes in a tick, rather than
when the RTL fetches a block. Nothing is written to the capture buffers.
"""

# The table of psx-spx, "4-Point Gaussian Interpolation". Kept apart from the copy
# in the RTL, so that a mistake in either one shows.
GAUSS = [
    -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001, -0x0001,
    0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0001, 0x0001, 0x0001, 0x0001, 0x0002, 0x0002, 0x0002, 0x0003, 0x0003,
    0x0003, 0x0004, 0x0004, 0x0005, 0x0005, 0x0006, 0x0007, 0x0007, 0x0008, 0x0009, 0x0009, 0x000a, 0x000b, 0x000c, 0x000d, 0x000e,
    0x000f, 0x0010, 0x0011, 0x0012, 0x0013, 0x0015, 0x0016, 0x0018, 0x0019, 0x001b, 0x001c, 0x001e, 0x0020, 0x0021, 0x0023, 0x0025,
    0x0027, 0x0029, 0x002c, 0x002e, 0x0030, 0x0033, 0x0035, 0x0038, 0x003a, 0x003d, 0x0040, 0x0043, 0x0046, 0x0049, 0x004d, 0x0050,
    0x0054, 0x0057, 0x005b, 0x005f, 0x0063, 0x0067, 0x006b, 0x006f, 0x0074, 0x0078, 0x007d, 0x0082, 0x0087, 0x008c, 0x0091, 0x0096,
    0x009c, 0x00a1, 0x00a7, 0x00ad, 0x00b3, 0x00ba, 0x00c0, 0x00c7, 0x00cd, 0x00d4, 0x00db, 0x00e3, 0x00ea, 0x00f2, 0x00fa, 0x0101,
    0x010a, 0x0112, 0x011b, 0x0123, 0x012c, 0x0135, 0x013f, 0x0148, 0x0152, 0x015c, 0x0166, 0x0171, 0x017b, 0x0186, 0x0191, 0x019c,
    0x01a8, 0x01b4, 0x01c0, 0x01cc, 0x01d9, 0x01e5, 0x01f2, 0x0200, 0x020d, 0x021b, 0x0229, 0x0237, 0x0246, 0x0255, 0x0264, 0x0273,
    0x0283, 0x0293, 0x02a3, 0x02b4, 0x02c4, 0x02d6, 0x02e7, 0x02f9, 0x030b, 0x031d, 0x0330, 0x0343, 0x0356, 0x036a, 0x037e, 0x0392,
    0x03a7, 0x03bc, 0x03d1, 0x03e7, 0x03fc, 0x0413, 0x042a, 0x0441, 0x0458, 0x0470, 0x0488, 0x04a0, 0x04b9, 0x04d2, 0x04ec, 0x0506,
    0x0520, 0x053b, 0x0556, 0x0572, 0x058e, 0x05aa, 0x05c7, 0x05e4, 0x0601, 0x061f, 0x063e, 0x065c, 0x067c, 0x069b, 0x06bb, 0x06dc,
    0x06fd, 0x071e, 0x0740, 0x0762, 0x0784, 0x07a7, 0x07cb, 0x07ef, 0x0813, 0x0838, 0x085d, 0x0883, 0x08a9, 0x08d0, 0x08f7, 0x091e,
    0x0946, 0x096f, 0x0998, 0x09c1, 0x09eb, 0x0a16, 0x0a40, 0x0a6c, 0x0a98, 0x0ac4, 0x0af1, 0x0b1e, 0x0b4c, 0x0b7a, 0x0ba9, 0x0bd8,
    0x0c07, 0x0c38, 0x0c68, 0x0c99, 0x0ccb, 0x0cfd, 0x0d30, 0x0d63, 0x0d97, 0x0dcb, 0x0e00, 0x0e35, 0x0e6b, 0x0ea1, 0x0ed7, 0x0f0f,
    0x0f46, 0x0f7f, 0x0fb7, 0x0ff1, 0x102a, 0x1065, 0x109f, 0x10db, 0x1116, 0x1153, 0x118f, 0x11cd, 0x120b, 0x1249, 0x1288, 0x12c7,
    0x1307, 0x1347, 0x1388, 0x13c9, 0x140b, 0x144d, 0x1490, 0x14d4, 0x1517, 0x155c, 0x15a0, 0x15e6, 0x162c, 0x1672, 0x16b9, 0x1700,
    0x1747, 0x1790, 0x17d8, 0x1821, 0x186b, 0x18b5, 0x1900, 0x194b, 0x1996, 0x19e2, 0x1a2e, 0x1a7b, 0x1ac8, 0x1b16, 0x1b64, 0x1bb3,
    0x1c02, 0x1c51, 0x1ca1, 0x1cf1, 0x1d42, 0x1d93, 0x1de5, 0x1e37, 0x1e89, 0x1edc, 0x1f2f, 0x1f82, 0x1fd6, 0x202a, 0x207f, 0x20d4,
    0x2129, 0x217f, 0x21d5, 0x222c, 0x2282, 0x22da, 0x2331, 0x2389, 0x23e1, 0x2439, 0x2492, 0x24eb, 0x2545, 0x259e, 0x25f8, 0x2653,
    0x26ad, 0x2708, 0x2763, 0x27be, 0x281a, 0x2876, 0x28d2, 0x292e, 0x298b, 0x29e7, 0x2a44, 0x2aa1, 0x2aff, 0x2b5c, 0x2bba, 0x2c18,
    0x2c76, 0x2cd4, 0x2d33, 0x2d91, 0x2df0, 0x2e4f, 0x2eae, 0x2f0d, 0x2f6c, 0x2fcc, 0x302b, 0x308b, 0x30ea, 0x314a, 0x31aa, 0x3209,
    0x3269, 0x32c9, 0x3329, 0x3389, 0x33e9, 0x3449, 0x34a9, 0x3509, 0x3569, 0x35c9, 0x3629, 0x3689, 0x36e8, 0x3748, 0x37a8, 0x3807,
    0x3867, 0x38c6, 0x3926, 0x3985, 0x39e4, 0x3a43, 0x3aa2, 0x3b00, 0x3b5f, 0x3bbd, 0x3c1b, 0x3c79, 0x3cd7, 0x3d35, 0x3d92, 0x3def,
    0x3e4c, 0x3ea9, 0x3f05, 0x3f62, 0x3fbd, 0x4019, 0x4074, 0x40d0, 0x412a, 0x4185, 0x41df, 0x4239, 0x4292, 0x42eb, 0x4344, 0x439c,
    0x43f4, 0x444c, 0x44a3, 0x44fa, 0x4550, 0x45a6, 0x45fc, 0x4651, 0x46a6, 0x46fa, 0x474e, 0x47a1, 0x47f4, 0x4846, 0x4898, 0x48e9,
    0x493a, 0x498a, 0x49d9, 0x4a29, 0x4a77, 0x4ac5, 0x4b13, 0x4b5f, 0x4bac, 0x4bf7, 0x4c42, 0x4c8d, 0x4cd7, 0x4d20, 0x4d68, 0x4db0,
    0x4df7, 0x4e3e, 0x4e84, 0x4ec9, 0x4f0e, 0x4f52, 0x4f95, 0x4fd7, 0x5019, 0x505a, 0x509a, 0x50da, 0x5118, 0x5156, 0x5194, 0x51d0,
    0x520c, 0x5247, 0x5281, 0x52ba, 0x52f3, 0x532a, 0x5361, 0x5397, 0x53cc, 0x5401, 0x5434, 0x5467, 0x5499, 0x54ca, 0x54fa, 0x5529,
    0x5558, 0x5585, 0x55b2, 0x55de, 0x5609, 0x5632, 0x565b, 0x5684, 0x56ab, 0x56d1, 0x56f6, 0x571b, 0x573e, 0x5761, 0x5782, 0x57a3,
    0x57c3, 0x57e2, 0x57ff, 0x581c, 0x5838, 0x5853, 0x586d, 0x5886, 0x589e, 0x58b5, 0x58cb, 0x58e0, 0x58f4, 0x5907, 0x5919, 0x592a,
    0x593a, 0x5949, 0x5958, 0x5965, 0x5971, 0x597c, 0x5986, 0x598f, 0x5997, 0x599e, 0x59a4, 0x59a9, 0x59ad, 0x59b0, 0x59b2, 0x59b3,
]  # fmt: skip
assert len(GAUSS) == 512

FIR = [-0x0001, 0, 0x0002, 0, -0x000A, 0, 0x0023, 0, -0x0067, 0, 0x010A, 0, -0x0268, 0,
       0x0534, 0, -0x0B90, 0, 0x2806, 0x4000, 0x2806, 0, -0x0B90, 0, 0x0534, 0, -0x0268, 0,
       0x010A, 0, -0x0067, 0, 0x0023, 0, -0x000A, 0, 0x0002, 0, -0x0001]
POS = [0, 60, 115, 98, 122]
NEG = [0, 0, -52, -55, -60]


def s16(x):
    x &= 0xffff
    return x - 0x10000 if x & 0x8000 else x


def clamp16(x):
    return max(-0x8000, min(0x7fff, x))


def envelope(level, counter, exponential, decreasing, negative, shift, step, never):
    """One 44.1 kHz envelope tick. Returns (level, counter)."""
    adsr_step = 7 - step
    if decreasing != negative:
        adsr_step = ~adsr_step
    adsr_step <<= max(0, 11 - shift)
    increment = 0x8000 >> max(0, shift - 11)
    if exponential and not decreasing and level > 0x6000:
        if shift < 10:
            adsr_step >>= 2
        elif shift >= 11:
            increment >>= 2
        else:
            adsr_step >>= 1
            increment >>= 1
    elif exponential and decreasing:
        adsr_step = (adsr_step * level) >> 15
    if never:
        return level, counter
    increment = max(increment, 1)
    counter = (counter + increment) & 0xffff
    if not counter & 0x8000:
        return level, counter
    counter = 0
    level += adsr_step
    if not decreasing:
        level = clamp16(level)
    elif negative:
        level = max(-0x8000, min(0, level))
    else:
        level = max(level, 0)
    return level, counter


class Sweep:
    """A voice or main volume: direct, or swept like an envelope."""

    def __init__(self):
        self.level = 0
        self.counter = 0

    def tick(self, reg):
        if not reg & 0x8000:
            self.level = s16(reg << 1)
            return self.level
        shift, step = (reg >> 2) & 31, reg & 3
        self.level, self.counter = envelope(
            self.level, self.counter, bool(reg & 0x4000), bool(reg & 0x2000),
            bool(reg & 0x1000), shift, step, shift == 31 and step == 3)
        return self.level


ATTACK, DECAY, SUSTAIN, RELEASE = range(4)


class Voice:
    def __init__(self):
        self.regs = [0] * 8          # VOLL VOLR PITCH SSA ADSR1 ADSR2 ENVX LSAX
        self.active = False
        self.wait = 0
        self.level = 0
        self.counter = 0
        self.phase = RELEASE
        self.left, self.right = Sweep(), Sweep()
        self.loop = 0
        self.locked = False
        self.address = 0
        self.flags = 0
        self.pos = 0
        self.frac = 0
        self.window = [0, 0, 0]      # three samples before the block
        self.block = [0] * 28
        self.next: tuple[int, int, list[int]] = (0, 0, [0] * 28)  # address, flags and samples of the next block

    def adsr_tick(self):
        a1, a2 = self.regs[4], self.regs[5]
        if self.phase == ATTACK:
            shift, step = (a1 >> 10) & 31, (a1 >> 8) & 3
            self.level, self.counter = envelope(self.level, self.counter, bool(a1 & 0x8000),
                                                False, False, shift, step, shift == 31 and step == 3)
            if self.level >= 0x7fff:
                self.phase, self.counter = DECAY, 0
        elif self.phase == DECAY:
            self.level, self.counter = envelope(self.level, self.counter, True, True, False,
                                                (a1 >> 4) & 15, 0, False)
            if self.level <= ((a1 & 15) + 1) * 0x800:
                self.phase, self.counter = SUSTAIN, 0
        elif self.phase == SUSTAIN:
            shift, step = (a2 >> 8) & 31, (a2 >> 6) & 3
            self.level, self.counter = envelope(self.level, self.counter, bool(a2 & 0x8000),
                                                bool(a2 & 0x4000), False, shift, step,
                                                shift == 31 and step == 3)
        else:
            shift = a2 & 31
            self.level, self.counter = envelope(self.level, self.counter, bool(a2 & 0x20),
                                                True, False, shift, 0, shift == 31)


def decode(data: bytes, history: tuple[int, int]) -> list[int]:
    """Decode a 16-byte SPU-ADPCM block. history = (older, old)."""
    shift = data[0] & 15
    if shift > 12:
        shift = 9
    filt = min((data[0] >> 4) & 7, 4)
    older, old = history
    out = []
    for i in range(28):
        nibble = (data[2 + i // 2] >> (4 * (i & 1))) & 15
        sample = s16(nibble << 12) >> shift
        sample += (old * POS[filt] + older * NEG[filt] + 32) >> 6
        sample = clamp16(sample)
        older, old = old, sample
        out.append(sample)
    return out


class Spu:
    def __init__(self, ram):
        self.ram = ram                # bytearray(512 KiB)
        self.rram = bytearray(ram[0x70000:])
        self.voices = [Voice() for _ in range(24)]
        self.regs: dict[int, int] = {}
        self.kon = self.koff = 0
        self.endx = 0
        self.irq = False
        self.capture = 0
        self.noise = 0
        self.noise_timer = 0
        self.main = [Sweep(), Sweep()]
        self.cd: tuple[int, int] = (0, 0)
        self.buffer = 0
        self.rev_hist = [[0] * 39, [0] * 39]
        self.rev_out = [[0] * 20, [0] * 20]
        self.rev_phase = 0
        self.reverb_out: tuple[int, int] = (0, 0)

    def touch(self, address):
        """Read or write the halfword at address."""
        if address == self.reg(0x1a4) * 8 and self.reg(0x1aa) & 0x8040 == 0x8040:
            self.irq = True

    def load(self, address):
        """CPU or DMA read of 32 bits of sound RAM."""
        self.touch(address)
        self.touch(address + 2)

    def store(self, address, data):
        """CPU or DMA write to sound RAM."""
        for i in range(0, len(data), 2):
            self.touch(address + i)
        self.ram[address:address + len(data)] = data
        for i, b in enumerate(data):
            if address + i >= 0x70000:
                self.rram[address + i - 0x70000] = b

    def reg(self, offset):
        return self.regs.get(offset, 0)

    def write(self, offset, value):
        """16-bit register write at byte offset from 1F801C00h."""
        value &= 0xffff
        if offset < 0x180:
            v, r = self.voices[offset >> 4], (offset >> 1) & 7
            v.regs[r] = value
            if r == 6:
                v.level = s16(value)
            if r == 7:
                v.loop, v.locked = value, True
            return
        self.regs[offset] = value
        if offset == 0x188:
            self.kon |= value
        elif offset == 0x18a:
            self.kon |= (value & 0xff) << 16
        elif offset == 0x18c:
            self.koff |= value
        elif offset == 0x18e:
            self.koff |= (value & 0xff) << 16
        elif offset == 0x1a2:
            self.buffer = value * 8
        elif offset == 0x1aa and not value & 0x40:
            self.irq = False

    def bits(self, offset):
        return self.reg(offset) | (self.reg(offset + 2) & 0xff) << 16

    def block(self, address: int, history: tuple[int, int]) -> tuple[int, int, list[int]]:
        data = bytes(self.ram[(address * 8 + i) % len(self.ram)] for i in range(16))
        return address, data[1] & 7, decode(data, history)

    def noise_tick(self):
        attr = self.reg(0x1aa)
        shift, step = (attr >> 10) & 15, (attr >> 8) & 3
        period = 0x20000 >> shift
        t = self.noise_timer & (period - 1)
        # 4 to 7 steps a period, which is the average rate psx-spx gives.
        clocks = t % (period // 4) == 0
        if not clocks and period >= 8:
            eighth = t // (period // 8)
            clocks = t % (period // 8) == 0 and eighth in ((), (1,), (1, 5), (1, 3, 5))[step]
        if clocks:
            n = self.noise
            parity = ((n >> 15) ^ (n >> 12) ^ (n >> 11) ^ (n >> 10) ^ 1) & 1
            self.noise = (n << 1 | parity) & 0xffff
        self.noise_timer = (self.noise_timer + 1) & 0x1ffff

    def tick(self) -> list[int]:
        attr = self.reg(0x1aa)
        kon, koff = self.kon, self.koff
        self.kon = self.koff = 0
        self.noise_tick()
        if self.reg(0x1ac) & 0xc:
            for start in range(0, 0x1000, 0x400):
                self.touch(start + 2 * self.capture)
        self.capture = (self.capture + 1) % 0x200
        pmon, non, eon = self.bits(0x190), self.bits(0x194), self.bits(0x198)
        audible = attr & 0xc000 == 0xc000
        mix = [0, 0]
        rev = [0, 0]
        prev = 0
        for n, v in enumerate(self.voices):
            if kon >> n & 1:
                v.active, v.wait = True, 4
                v.level, v.counter, v.phase = 0, 0, ATTACK
                v.locked = False
                v.pos = v.frac = 0
                v.block = [0] * 28
                v.next = self.block(v.regs[3], (0, 0))
                self.endx &= ~(1 << n)
            elif koff >> n & 1 and v.active:
                v.phase, v.counter = RELEASE, 0
            out = 0
            prev_out = 0
            if not v.active:
                pass
            elif v.wait:
                v.wait -= 1
                if v.wait == 0:
                    self.advance_block(v)
            else:
                self.touch(v.address * 8)
                self.touch((v.address * 8 + 2 + v.pos // 4 * 2) % len(self.ram))
                i = v.frac >> 4
                s = v.window + v.block
                p = v.pos
                sample = ((GAUSS[0xff - i] * s[p]) >> 15) + ((GAUSS[0x1ff - i] * s[p + 1]) >> 15) \
                    + ((GAUSS[0x100 + i] * s[p + 2]) >> 15) + ((GAUSS[i] * s[p + 3]) >> 15)
                sample = clamp16(sample)
                if non >> n & 1:
                    sample = s16(self.noise)
                v.adsr_tick()
                out = clamp16((sample * v.level) >> 15)
                prev_out = out
                step = v.regs[2]
                if pmon >> n & 1 and n > 0:
                    step = ((s16(step) * ((prev + 0x8000) & 0xffff)) >> 15) & 0xffff
                step = min(step, 0x3fff)
                v.frac += step
                v.pos += v.frac >> 12
                v.frac &= 0xfff
                if v.pos >= 28:
                    v.pos -= 28
                    if v.flags & 1:
                        self.endx |= 1 << n
                        if not v.flags & 2:
                            v.phase, v.level, v.counter = RELEASE, 0, 0
                    self.advance_block(v)
            vl, vr = v.left.tick(v.regs[0]), v.right.tick(v.regs[1])
            if not audible:
                out = 0
            prev = prev_out
            left, right = (out * vl) >> 15, (out * vr) >> 15
            mix[0] += left
            mix[1] += right
            if eon >> n & 1:
                rev[0] += left
                rev[1] += right
        if attr & 1:
            cd = [(self.cd[0] * s16(self.reg(0x1b0))) >> 15, (self.cd[1] * s16(self.reg(0x1b2))) >> 15]
            mix[0] += cd[0]
            mix[1] += cd[1]
            if attr & 4:
                rev[0] += cd[0]
                rev[1] += cd[1]
        out = []
        for side in range(2):
            level = self.main[side].tick(self.reg(0x180 + 2 * side))
            value = (clamp16(mix[side]) * level) >> 15
            value += (self.reverb_out[side] * s16(self.reg(0x184 + 2 * side))) >> 15
            out.append(clamp16(value))
        self.reverb(attr, (clamp16(rev[0]), clamp16(rev[1])))
        return out

    def advance_block(self, v):
        """Move to the decoded next block and decode the one after it."""
        address, flags, samples = v.next
        v.window = v.block[25:]
        v.address, v.flags, v.block = address, flags, samples
        if flags & 4 and not v.locked:
            v.loop = address
        following = v.loop if flags & 1 else (address + 2) & 0xffff
        v.next = self.block(following, (samples[26], samples[27]))

    # Reverb: input at 44.1 kHz, left on even ticks and right on odd ticks.
    def reverb(self, attr, value):
        for side in range(2):
            self.rev_hist[side] = self.rev_hist[side][1:] + [value[side]]
        side = self.rev_phase
        x = clamp16(sum(c * h for c, h in zip(FIR, self.rev_hist[side])) >> 15)
        y = self.reverb_step(side, x, attr & 0x80)
        self.rev_out[side] = self.rev_out[side][1:] + [y]
        outs = []
        for s in range(2):
            hist = self.rev_out[s]
            if s == side:
                # A new sample: interpolate halfway between the two
                # middle ones; on the next tick, the later of them.
                acc = sum(FIR[2 * k] * hist[k] for k in range(20))
                outs.append(clamp16(acc >> 14))
            else:
                outs.append(hist[10])
        self.reverb_out = (outs[0], outs[1])
        if side == 1:
            esa = self.reg(0x1a2) * 8
            self.buffer = max(esa, (self.buffer + 2) & 0x7fffe)
        self.rev_phase ^= 1

    def addr(self, offset):
        esa = self.reg(0x1a2) * 8
        a = self.buffer + (offset & 0x7ffff)
        if a > 0x7ffff:
            a = (a - 0x80000 + esa) & 0x7fffe
        return a & 0x7fffe

    def rd(self, offset):
        self.touch(self.addr(offset))
        a = self.addr(offset) & 0xfffe
        return s16(self.rram[a] | self.rram[a + 1] << 8)

    def wr(self, offset, value, enabled):
        """Write to the work area, or read it if the reverb is off."""
        self.touch(self.addr(offset))
        if not enabled:
            return
        a = self.addr(offset) & 0xfffe
        self.rram[a] = value & 0xff
        self.rram[a + 1] = (value >> 8) & 0xff

    def reverb_step(self, side, x, enabled):
        r = lambda o: s16(self.reg(0x1c0 + o))
        m = lambda o: self.reg(0x1c0 + o) * 8
        mul = lambda a, b: (a * b) >> 15
        # Register offsets for left, right as (same, diff source, comb x4, apf1, apf2).
        if side == 0:
            msame, dsame, mdiff, ddiff = m(0x14), m(0x20), m(0x24), m(0x32)
            combs, apf1, apf2, vin = [m(0x18), m(0x1c), m(0x28), m(0x2c)], m(0x34), m(0x38), r(0x3c)
        else:
            msame, dsame, mdiff, ddiff = m(0x16), m(0x22), m(0x26), m(0x30)
            combs, apf1, apf2, vin = [m(0x1a), m(0x1e), m(0x2a), m(0x2e)], m(0x36), m(0x3a), r(0x3e)
        viir, vwall, vapf1, vapf2 = r(0x04), r(0x0e), r(0x10), r(0x12)
        dapf1, dapf2 = m(0x00), m(0x02)
        lin = clamp16(mul(x, vin))
        for dst, src in ((msame, dsame), (mdiff, ddiff)):
            prev = self.rd(dst - 2)
            t = clamp16(lin + mul(self.rd(src), vwall) - prev)
            t = clamp16(mul(t, viir) + prev)
            self.wr(dst, t, enabled)
        acc = 0
        for k, c in enumerate(combs):
            acc += mul(self.rd(c), r(0x06 + 2 * k))
        acc = clamp16(acc)
        for dst, disp, vol in ((apf1, dapf1, vapf1), (apf2, dapf2, vapf2)):
            a = self.rd(dst - disp)
            acc = clamp16(acc - mul(vol, a))
            self.wr(dst, acc, enabled)
            acc = clamp16(mul(acc, vol) + a)
        return acc
