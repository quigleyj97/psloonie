import math

# fmt: off
ZIGZAG = [
    0, 1, 5, 6, 14, 15, 27, 28,
    2, 4, 7, 13, 16, 26, 29, 42,
    3, 8, 12, 17, 25, 30, 41, 43,
    9, 11, 18, 24, 31, 40, 44, 53,
    10, 19, 23, 32, 39, 45, 52, 54,
    20, 22, 33, 38, 46, 51, 55, 60,
    21, 34, 37, 47, 50, 56, 59, 61,
    35, 36, 48, 49, 57, 58, 62, 63,
]
SCALE = [
    0x5A82, 0x5A82, 0x5A82, 0x5A82, 0x5A82, 0x5A82, 0x5A82, 0x5A82,
    0x7D8A, 0x6A6D, 0x471C, 0x18F8, 0xE707, 0xB8E3, 0x9592, 0x8275,
    0x7641, 0x30FB, 0xCF04, 0x89BE, 0x89BE, 0xCF04, 0x30FB, 0x7641,
    0x6A6D, 0xE707, 0x8275, 0xB8E3, 0x471C, 0x7D8A, 0x18F8, 0x9592,
    0x5A82, 0xA57D, 0xA57D, 0x5A82, 0x5A82, 0xA57D, 0xA57D, 0x5A82,
    0x471C, 0x8275, 0x18F8, 0x6A6D, 0x9592, 0xE707, 0x7D8A, 0xB8E3,
    0x30FB, 0x89BE, 0x7641, 0xCF04, 0xCF04, 0x7641, 0x89BE, 0x30FB,
    0x18F8, 0xB8E3, 0x6A6D, 0x8275, 0x7D8A, 0x9592, 0x471C, 0xE707,
]
# fmt: on
ZAGZIG = [ZIGZAG.index(i) for i in range(64)]

PADDING = 0xFE00


def signed(value, bits):
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


def clamp(value, low, high):
    return max(low, min(high, value))


def halves(words):
    return [(w >> shift) & 0xFFFF for w in words for shift in (0, 16)]


def idct(block, scale):
    factors = [signed(x, 16) >> 3 for x in scale]
    for _ in range(2):
        block = [
            (sum(block[y + z * 8] * factors[x + z * 8] for z in range(8)) + 0xFFF) >> 13
            for y in range(8)
            for x in range(8)
        ]
    return block


class Mdec:
    def __init__(self):
        self.qy = [0] * 64
        self.quv = [0] * 64
        self.scale = list(SCALE)
        self.out = []
        self.enable_in = 0
        self.reset()

    def reset(self):
        self.expect = 0
        self.kind = 0
        self.words = []
        self.stat_mode = 0
        self.stat_words = 0
        self.depth = 0
        self.signed = 0
        self.bit15 = 0

    def control(self, word):
        """Write 1F801824h. Words that the hardware had no time for stay in self.out."""
        self.enable_in = (word >> 30) & 1
        if word >> 31:
            self.finish()
            self.reset()

    def status(self):
        """The status once everything is decoded and read."""
        return 1 << 31 | self.enable_in << 28 | self.stat_mode << 23 | 4 << 16 | self.stat_words

    def write(self, word):
        """Write 1F801820h."""
        if self.expect:
            self.words.append(word)
            self.expect -= 1
            self.stat_words = (self.stat_words - 1) & 0xFFFF
        else:
            self.kind = word >> 29
            self.stat_mode = (word >> 25) & 15
            if self.kind == 1:
                self.expect = word & 0xFFFF
                self.depth = (word >> 27) & 3
                self.signed = (word >> 26) & 1
                self.bit15 = (word >> 25) & 1
            elif self.kind == 2:
                self.expect = 32 if word & 1 else 16
            elif self.kind == 3:
                self.expect = 32
            self.stat_words = (self.expect - 1 if self.kind in (1, 2, 3) else word) & 0xFFFF
        if self.expect == 0:
            self.finish()

    def finish(self):
        """Run the command with the parameters so far."""
        words, self.words = self.words, []
        if self.kind == 2 and words:
            table = [(w >> shift) & 0xFF for w in words for shift in (0, 8, 16, 24)]
            self.qy[: len(table[:64])] = table[:64]
            self.quv[: len(table[64:])] = table[64:]
        elif self.kind == 3:
            table = halves(words)
            self.scale[: len(table)] = table
        elif self.kind == 1:
            self.decode(halves(words))

    def read_block(self, data, table):
        """Return the next block's coefficients, or None if the data runs out."""
        value = next((x for x in data if x != PADDING), None)
        if value is None:
            return None
        block = [0] * 64
        scale = value >> 10
        k = 0
        coefficient = signed(value, 10) * table[0]
        while True:
            if scale == 0:
                coefficient = signed(value, 10) * 2
            block[ZAGZIG[k] if scale else k] = clamp(coefficient, -0x400, 0x3FF)
            if k == 63:
                return block
            value = next(data, None)
            if value is None:
                return None
            k += (value >> 10) + 1
            if k > 63:
                return block
            coefficient = (signed(value, 10) * table[k] * scale + 4) >> 3

    def byte(self, value):
        value = clamp(value, -128, 127) & 0xFF
        return value if self.signed else value ^ 0x80

    def put(self, pixels):
        """Pack pixels, which are (r, g, b) or, in monochrome, bytes."""
        packed = 0
        size = (4, 8, 24, 16)[self.depth]
        for i, pixel in enumerate(pixels):
            if self.depth == 0:
                value = pixel >> 4
            elif self.depth == 1:
                value = pixel
            elif self.depth == 2:
                value = pixel[0] | pixel[1] << 8 | pixel[2] << 16
            else:
                value = pixel[0] >> 3 | (pixel[1] >> 3) << 5 | (pixel[2] >> 3) << 10 | self.bit15 << 15
            packed |= value << (i * size)
        self.out += [(packed >> shift) & 0xFFFFFFFF for shift in range(0, len(pixels) * size, 32)]

    def decode(self, values):
        data = iter(values)
        while True:
            if self.depth < 2:
                block = self.read_block(data, self.qy)
                if block is None:
                    return
                self.put([self.byte(signed(y, 9)) for y in idct(block, self.scale)])
                continue
            blocks = []
            for i in range(6):
                block = self.read_block(data, self.quv if i < 2 else self.qy)
                if block is None:
                    return
                blocks.append(idct(block, self.scale))
            pixels = []
            for y in range(16):
                for x in range(16):
                    cr, cb = (blocks[i][x // 2 + y // 2 * 8] for i in (0, 1))
                    luma = blocks[2 + x // 8 + y // 8 * 2][x % 8 + y % 8 * 8]
                    offsets = (5743 * cr, -1408 * cb - 2926 * cr, 7258 * cb)
                    pixels.append(tuple(self.byte(luma + ((o + 2048) >> 12)) for o in offsets))
            self.put(pixels)


# An encoder for test pictures, with a DCT in floating point as in JPEG. It has
# its own idea of the zigzag, so that a mistake in the tables above shows.
SCAN = sorted(range(64), key=lambda i: (i % 8 + i // 8, i % 8 if (i % 8 + i // 8) % 2 == 0 else i // 8))
COSINES = [
    [(math.sqrt(0.5) if u == 0 else 1.0) * math.cos((2 * x + 1) * u * math.pi / 16) for x in range(8)]
    for u in range(8)
]


def fdct(block):
    rows = [[sum(block[x + y * 8] * COSINES[u][x] for x in range(8)) for u in range(8)] for y in range(8)]
    return [sum(rows[y][u] * COSINES[v][y] for y in range(8)) / 4 for v in range(8) for u in range(8)]


def encode_block(samples, table, scale):
    """Encode 64 samples from -128 to 127, with an end code."""
    coefficients = fdct(samples)
    out = [scale << 10 | clamp(round(coefficients[0] / table[0]), -512, 511) & 0x3FF]
    run = 0
    for k in range(1, 64):
        value = clamp(round(8 * coefficients[SCAN[k]] / (table[k] * scale)), -512, 511)
        if value == 0:
            run += 1
        else:
            out.append(run << 10 | value & 0x3FF)
            run = 0
    return [*out, PADDING]


def encode_macroblock(pixels, qy, quv, scale):
    """Encode 16x16 pixels, each (r, g, b) from 0 to 255."""
    ys, cbs, crs = [], [], []
    for r, g, b in pixels:
        y = 0.299 * r + 0.587 * g + 0.114 * b
        ys.append(y - 128)
        cbs.append((b - y) / 1.772)
        crs.append((r - y) / 1.402)

    out = []
    for c in (crs, cbs):
        mean = [sum(c[2 * x + i + (2 * y + j) * 16] for i in (0, 1) for j in (0, 1)) / 4 for y in range(8) for x in range(8)]
        out += encode_block(mean, quv, scale)
    for corner in (0, 8, 128, 136):
        out += encode_block([ys[corner + x + y * 16] for y in range(8) for x in range(8)], qy, scale)
    return out


def words(values, block=32):
    """Pack halfwords into words, padded to whole DMA blocks."""
    padded = [*values, *[PADDING] * (-len(values) % (2 * block))]
    return [low | high << 16 for low, high in zip(padded[::2], padded[1::2])]


def table_words(table):
    """Pack the bytes of quantization tables into words."""
    return [int.from_bytes(bytes(table[i : i + 4]), "little") for i in range(0, len(table), 4)]


def scale_words(table):
    return [low | high << 16 for low, high in zip(table[::2], table[1::2])]
