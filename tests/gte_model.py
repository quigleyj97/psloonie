"""A model of the GTE's registers and commands, one whole command at a time.

It follows the console's documented formulas, not the pipeline in rtl/gte.vhdl,
except where that differs on purpose. Those places are marked "RTL:".
"""

from __future__ import annotations

OPS = {
    "RTPS": 0x01, "NCLIP": 0x06, "OP": 0x0C, "DPCS": 0x10, "INTPL": 0x11, "MVMVA": 0x12, "CC": 0x1C,
    "SQR": 0x28, "AVSZ3": 0x2D, "AVSZ4": 0x2E, "RTPT": 0x30, "GPF": 0x3D, "GPL": 0x3E,
}  # fmt: skip
SF, LM = 1 << 19, 1 << 10

SIGNED_HALVES = {1, 3, 5, 8, 9, 10, 11, 36, 44, 52, 58, 59, 61, 62}
UNSIGNED_HALVES = {7, 16, 17, 18, 19}


def signed(value: int, bits: int) -> int:
    value &= (1 << bits) - 1
    return value - (value >> bits - 1 << bits)


class Gte:
    def __init__(self) -> None:
        self.r = [0] * 64

    def write(self, n: int, value: int) -> None:
        r = self.r
        if n == 15:
            r[12:15] = r[13], r[14], value
        elif n == 28:
            r[9:12] = ((value >> 5 * i & 31) << 7 for i in range(3))
        elif n not in (29, 31):
            r[n] = value

    def read(self, n: int) -> int:
        value = self.r[n]
        if n in SIGNED_HALVES:
            return signed(value, 16) & 0xFFFFFFFF
        if n in UNSIGNED_HALVES:
            return value & 0xFFFF
        if n == 15:
            return self.r[14]
        if n in (28, 29):
            return sum(min(max(self.half(9 + i) >> 7, 0), 31) << 5 * i for i in range(3))
        if n == 31:
            bits = f"{self.r[30]:032b}"
            return 32 - len(bits.lstrip(bits[0]))
        if n == 63:
            return value & 0x7FFFF000 | bool(value & 0x7F87E000) << 31
        return value

    def half(self, n: int, upper: bool = False) -> int:
        return signed(self.r[n] >> 16 * upper, 16)

    def word(self, n: int) -> int:
        return signed(self.r[n], 32)

    def ir(self) -> list[int]:
        return [self.half(9 + i) for i in range(3)]

    def rgb(self) -> list[int]:
        return [self.r[6] >> 8 * i & 255 for i in range(3)]

    def matrix(self, start: int) -> list[list[int]]:
        cells = [self.half(start + i // 2, bool(i % 2)) for i in range(9)]
        return [cells[0:3], cells[3:6], cells[6:9]]

    def clamp(self, value: int, low: int, high: int, flag: int | None) -> int:
        if flag is not None and not low <= value <= high:
            self.r[63] |= 1 << flag
        return min(max(value, low), high)

    def set_vector(self, sums: list[int]) -> list[int]:
        """Store the sums in MAC1-3 and IR1-3, and return the MACs."""
        macs = [a >> 12 * self.sf for a in sums]
        for i, mac in enumerate(macs):
            self.r[25 + i] = mac & 0xFFFFFFFF
            self.r[9 + i] = self.clamp(mac, 0 if self.lm else -0x8000, 0x7FFF, 24 - i) & 0xFFFFFFFF
        return macs

    def push_color(self, macs: list[int]) -> None:
        color = self.r[6] & 0xFF000000
        for i, mac in enumerate(macs):
            color |= self.clamp(mac >> 4, 0, 255, None) << 8 * i  # RTL: no flags
        self.r[20:23] = self.r[21], self.r[22], color

    def transform(self, matrix: int, vector: list[int], translation: int | None) -> list[int]:
        return [
            (self.word(translation + i) << 12 if translation is not None else 0)
            + sum(a * b for a, b in zip(row, vector, strict=True))
            for i, row in enumerate(self.matrix(matrix))
        ]

    def interpolate(self, start: list[int]) -> None:
        """Move from `start` to the far color by IR0."""
        sums = []
        for i, value in enumerate(start):
            delta = (self.word(53 + i) << 12) - value >> 12 * self.sf
            sums.append(value + self.clamp(delta, -0x8000, 0x7FFF, 24 - i) * self.half(8))
        self.push_color(self.set_vector(sums))

    def vertex(self, n: int) -> list[int]:
        return [self.half(2 * n), self.half(2 * n, True), self.half(2 * n + 1)]

    def project(self, n: int) -> None:
        sums = self.transform(32, self.vertex(n), 37)
        self.set_vector(sums)  # RTL: IR3's flag is not a special case
        depth = self.clamp(sums[2] >> 12, 0, 0xFFFF, 18)
        self.r[16:20] = *self.r[17:20], depth
        h = self.r[58] & 0xFFFF
        if h < 2 * depth:
            # RTL: rounded to nearest, not the console's reciprocal table
            quotient = ((h << 16) + depth // 2) // depth
        else:
            quotient = 0x1FFFF
            self.r[63] |= 1 << 17
        x = self.word(56) + quotient * self.half(9) >> 16
        y = self.word(57) + quotient * self.half(10) >> 16
        x, y = self.clamp(x, -0x400, 0x3FF, 14), self.clamp(y, -0x400, 0x3FF, 13)
        self.write(15, (y & 0xFFFF) << 16 | x & 0xFFFF)
        cue = self.word(60) + quotient * self.half(59)
        self.r[24] = cue & 0xFFFFFFFF
        self.r[8] = self.clamp(cue >> 12, 0, 0x1000, None)  # RTL: no flag

    def average(self, scale: int, first: int) -> None:
        total = self.half(scale) * sum(self.r[n] & 0xFFFF for n in range(first, 20))
        self.r[24] = total & 0xFFFFFFFF
        self.r[7] = self.clamp(total >> 12, 0, 0xFFFF, 18)

    def command(self, word: int) -> None:
        op = word & 63
        self.sf, self.lm = bool(word & SF), bool(word & LM)
        self.r[63] = 0
        ir, ir0 = self.ir(), self.half(8)

        if op == OPS["RTPS"]:
            self.project(0)
        elif op == OPS["RTPT"]:
            for n in range(3):
                self.project(n)
        elif op == OPS["NCLIP"]:
            (x0, y0), (x1, y1), (x2, y2) = ((self.half(n), self.half(n, True)) for n in (12, 13, 14))
            self.r[24] = x0 * y1 + x1 * y2 + x2 * y0 - x0 * y2 - x1 * y0 - x2 * y1 & 0xFFFFFFFF
        elif op == OPS["OP"]:
            d1, d2, d3 = self.half(32), self.half(34), self.half(36)
            self.set_vector([ir[2] * d2 - ir[1] * d3, ir[0] * d3 - ir[2] * d1, ir[1] * d1 - ir[0] * d2])
        elif op == OPS["DPCS"]:
            self.interpolate([c << 16 for c in self.rgb()])
        elif op == OPS["INTPL"]:
            self.interpolate([a << 12 for a in ir])
        elif op == OPS["MVMVA"]:
            matrix = (32, 40, 48, 48)[word >> 17 & 3]  # RTL: 3 is not a garbage matrix
            vector = ir if word >> 15 & 3 == 3 else self.vertex(word >> 15 & 3)
            translation = (37, 45, None, None)[word >> 13 & 3]
            if word >> 13 & 3 == 2:
                vector = [0, *vector[1:]]  # RTL: no flags for the lost terms
            self.set_vector(self.transform(matrix, vector, translation))
        elif op == OPS["CC"]:
            self.set_vector(self.transform(48, ir, 45))
            self.push_color(self.set_vector([c * a << 4 for c, a in zip(self.rgb(), self.ir(), strict=True)]))
        elif op == OPS["SQR"]:
            self.set_vector([a * a for a in ir])
        elif op == OPS["AVSZ3"]:
            self.average(61, 17)
        elif op == OPS["AVSZ4"]:
            self.average(62, 16)
        elif op == OPS["GPF"]:
            self.push_color(self.set_vector([a * ir0 for a in ir]))
        elif op == OPS["GPL"]:
            macs = [self.word(25 + i) << 12 * self.sf for i in range(3)]
            self.push_color(self.set_vector([m + a * ir0 for m, a in zip(macs, ir, strict=True)]))
        # RTL: the rest only clear FLAG
