from collections import deque

POS = [0, 60, 115, 98]
NEG = [0, 0, -52, -55]

# Table1 to Table7 of psx-spx, "25-point Zigzag Interpolation". Kept apart from
# the copy in the RTL, so that a mistake in either one shows.
ZIGZAG = [
    [0, 0, 0, 0, 0, -2, 10, -34, 65, -84, 52, 9, -266, 1024, -2680, 9036, 26516, -6016, 3021, -1571, 848, -365, 107, 10, -16, 17, -8, 3, -1],
    [0, 0, 0, -2, 0, 3, -19, 60, -75, 162, -227, 306, -67, -615, 3229, 29883, -4532, 2488, -1471, 882, -424, 166, -27, 5, 6, -8, 3, -1, 0],
    [0, 0, -1, 3, -2, -5, 31, -74, 179, -402, 689, -926, 1272, -1446, 31033, -1446, 1272, -926, 689, -402, 179, -74, 31, -5, -2, 3, -1, 0, 0],
    [0, -1, 3, -8, 6, 5, -27, 166, -424, 882, -1471, 2488, -4532, 29883, 3229, -615, -67, 306, -227, 162, -75, 60, -19, 3, 0, -2, 0, 0, 0],
    [-1, 3, -8, 17, -16, 10, 107, -365, 848, -1571, 3021, -6016, 26516, 9036, -2680, 1024, -266, 9, 52, -84, 65, -34, 10, -1, 0, 1, 0, 0, 0],
    [2, -8, 16, -35, 43, 26, -235, 635, -1352, 2810, -5882, 21472, 15367, -4681, 2062, -839, 347, -68, -23, 70, -35, 17, -5, 0, 0, 0, 0, 0, 0],
    [-5, 17, -35, 70, -23, -68, 347, -839, 2062, -4681, 15367, 21472, -5882, 2810, -1352, 635, -235, 26, 43, -35, 16, -8, 2, 0, 0, 0, 0, 0, 0],
]  # fmt: skip
assert len(ZIGZAG) == 7 and all(len(t) == 29 for t in ZIGZAG)


def s16(x):
    x &= 0xffff
    return x - 0x10000 if x & 0x8000 else x


def clamp16(x):
    return max(-0x8000, min(0x7fff, x))


class Xa:
    def __init__(self):
        self.ring = deque()
        self.history = [[0, 0], [0, 0]]  # (old, older) for left/mono, right
        self.zl = [0] * 32
        self.zr = [0] * 32
        self.zp = 0
        self.phase = 0
        self.atv = (0x80, 0, 0x80, 0)
        self.mute = False

    def push(self, left, right):
        if len(self.ring) < 8191:
            self.ring.append((left, right))

    def decode(self, sector, coding):
        """sector: the 2340 bytes after the sync pattern."""
        if coding & 0x30:
            return
        stereo, half_rate = coding & 1, coding & 4
        copies = 2 if half_rate else 1
        for group in range(18):
            base = 12 + 128 * group
            for blk in range(4):
                left = []
                for nib in range(2):
                    header = sector[base + 4 + blk * 2 + nib]
                    shift = header & 15
                    if shift > 12:
                        shift = 9
                    filt = (header >> 4) & 3
                    h = self.history[nib if stereo else 0]
                    for j in range(28):
                        t = (sector[base + 16 + blk + 4 * j] >> (4 * nib)) & 15
                        s = clamp16((s16(t << 12) >> shift) +
                                    ((h[0] * POS[filt] + h[1] * NEG[filt] + 32) >> 6))
                        h[1], h[0] = h[0], s
                        if stereo and nib == 0:
                            left.append(s)
                            continue
                        frame = (left[j], s) if stereo else (s, s)
                        for _ in range(copies):
                            self.push(*frame)

    def flush(self):
        self.ring.clear()

    def tick(self):
        if self.phase == 0:
            for _ in range(6):
                left, right = self.ring.popleft() if self.ring else (0, 0)
                self.zl[self.zp] = left
                self.zr[self.zp] = right
                self.zp = (self.zp + 1) & 31
        table = ZIGZAG[self.phase]
        acc_l = sum(self.zl[(self.zp - 1 - k) & 31] * table[k] for k in range(29))
        acc_r = sum(self.zr[(self.zp - 1 - k) & 31] * table[k] for k in range(29))
        self.phase = (self.phase + 1) % 7
        lv, rv = clamp16(acc_l >> 15), clamp16(acc_r >> 15)
        if self.mute:
            return 0, 0
        a0, a1, a2, a3 = self.atv
        return clamp16((lv * a0 + rv * a3) >> 7), clamp16((rv * a2 + lv * a1) >> 7)
