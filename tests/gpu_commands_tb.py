import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge
from gpu_model import HEIGHT, WIDTH, Gpu, color15, triangle

SEED = 1
PATIENCE = 20_000  # Clocks. More than any command here takes.
RESET_STATUS = 0x14802000
INTERLACED = 0x24  # GP1(08h): 480 lines, interlaced


def at(x: int, y: int) -> int:
    return (y & 0xFFFF) << 16 | x & 0xFFFF


class Bench:
    def __init__(self, dut) -> None:
        self.dut = dut
        self.rng = random.Random(SEED)
        self.vram = [self.rng.getrandbits(16) for _ in range(WIDTH * HEIGHT)]
        self.model = Gpu(self.vram.copy())
        self.wait = 0
        self.stores = 0

    async def start(self) -> None:
        dut = self.dut
        for signal in (dut.odd, dut.gp1, dut.put, dut.get, dut.data, dut.done, dut.line_in, dut.field):
            signal.value = 0
        dut.reset.value = 1
        Clock(dut.clk, 10, unit="ns").start()
        for _ in range(3):
            await FallingEdge(dut.clk)
        dut.reset.value = 0
        await self.clock()

    async def clock(self) -> None:
        """Pass one clock, in which VRAM may answer."""
        dut = self.dut
        answer = False
        line = 0xDEAD_DEAD_DEAD_DEAD_DEAD_DEAD_DEAD_DEAD
        if dut.req.value:
            answer = self.wait == 0
            self.wait = self.rng.randrange(4) if answer else self.wait - 1
        if answer:
            base = int(dut.pixel_addr.value) & ~7
            if dut.write.value:
                lanes, pixels = int(dut.pixel_lanes.value), str(dut.pixel_data.value)
                assert lanes, "a store of no pixels"
                self.stores += 1
                for i in range(8):
                    if lanes >> i & 1:
                        self.vram[base + i] = int(pixels[112 - 16 * i : 128 - 16 * i], 2)
            else:
                line = sum(self.vram[base + i] << 16 * i for i in range(8))
        dut.done.value = int(answer)
        dut.line_in.value = line
        await FallingEdge(dut.clk)

    async def until(self, signal) -> None:
        for _ in range(PATIENCE):
            if signal.value:
                return
            await self.clock()
        raise AssertionError(f"{signal._name} never came")

    async def gp1(self, command: int, value: int = 0) -> None:
        self.dut.gp1.value = 1
        self.dut.data.value = command << 24 | value
        await self.clock()
        self.dut.gp1.value = 0

    async def gp0(self, *words: int) -> None:
        for word in words:
            await self.until(self.dut.ready)
            self.dut.put.value = 1
            self.dut.data.value = word
            await self.clock()
            self.dut.put.value = 0

    async def both(self, *words: int) -> None:
        """Run a command here and in the model."""
        await self.gp0(*words)
        self.model.gp0(list(words))

    async def download(self, corner: int, size: int, count: int) -> list[int]:
        await self.gp0(0xC0000000, corner, size)
        words = []
        for _ in range(count):
            await self.until(self.dut.valid)
            assert not self.dut.ready.value
            for _ in range(self.rng.randrange(3)):  # The word waits for get.
                await self.clock()
            words.append(int(self.dut.result.value))
            self.dut.get.value = 1
            await self.clock()
            self.dut.get.value = 0
        return words

    def status(self) -> int:
        return int(self.dut.status.value)

    async def compare(self, what: str) -> None:
        await self.until(self.dut.ready)
        if self.vram != self.model.vram:
            wrong = [i for i in range(WIDTH * HEIGHT) if self.vram[i] != self.model.vram[i]]
            y, x = divmod(wrong[0], WIDTH)
            raise AssertionError(
                f"{what}: {len(wrong)} pixels differ, the first at {x},{y}: "
                f"{self.vram[wrong[0]]:04x}, expected {self.model.vram[wrong[0]]:04x}"
            )

    async def whole_screen(self) -> None:
        await self.both(0xE3000000)
        await self.both(0xE4000000 | HEIGHT - 1 << 10 | WIDTH - 1)

    async def interlace(self, field: int) -> None:
        await self.gp1(0x08, INTERLACED)
        self.dut.field.value = field
        self.model.hidden_only, self.model.field = True, field


@cocotb.test()
async def display_registers(dut) -> None:
    """GP1 sets the display's registers and GPUSTAT, and GP1(00h) resets all."""
    bench = Bench(dut)
    await bench.start()
    assert bench.status() == RESET_STATUS
    assert dut.blank.value == 1

    await bench.gp1(0x03, 0)
    assert dut.blank.value == 0 and bench.status() == RESET_STATUS & ~(1 << 23)
    await bench.gp1(0x03, 1)
    assert dut.blank.value == 1 and bench.status() == RESET_STATUS

    await bench.gp1(0x05, 0x5A5A5)
    assert int(dut.display.value) == 0x5A5A5
    assert bench.status() == RESET_STATUS

    # Bits 0 to 5 are at 17 to 22, and bit 6 is at 16. Bit 5 lets bit 13
    # follow the field.
    for value in (*(1 << i for i in range(7)), 0x7F, 0):
        await bench.gp1(0x08, value)
        assert int(dut.video_mode.value) == value
        for odd in (0, 1):
            dut.odd.value = odd
            await bench.clock()
            expected = RESET_STATUS & ~(1 << 13) | odd << 31 | (value & 0x3F) << 17 | value >> 6 << 16
            expected |= (odd or not value & 0x20) << 13
            assert bench.status() == expected, f"GP1(08h) {value:02x}, odd {odd}"
    dut.odd.value = 0

    # Dirty everything, then reset.
    for command, value in ((0x03, 0), (0x04, 1), (0x05, 0x7FFFF), (0x08, 0x7F)):
        await bench.gp1(command, value)
    await bench.gp0(0x1F000000, *(op << 24 | 0x3FFFFF for op in range(0xE1, 0xE7)))
    await bench.gp1(0x00)
    assert bench.status() == RESET_STATUS
    assert int(dut.display.value) == int(dut.video_mode.value) == 0
    for register in (2, 3, 4, 5):
        await bench.gp1(0x07, 0)  # Not implemented, and must leave result alone
        await bench.gp1(0x10, register)
        assert int(dut.result.value) == 0, f"GP1(10h) {register} after a reset"


@cocotb.test()
async def drawing_registers(dut) -> None:
    """GP0(E1h) to GP0(E6h) show in GPUSTAT or are read with GP1(10h)."""
    bench = Bench(dut)
    await bench.start()
    for i in range(24):
        await bench.gp0(0xE1000000 | 1 << i)
        expected = 1 << i if i < 11 else 1 << 15 if i == 11 else 0
        assert bench.status() == RESET_STATUS | expected, f"bit {i} of GP0(E1h)"
    await bench.gp0(0xE1000000)
    for value in range(4):
        await bench.gp0(0xE6000000 | value)
        assert bench.status() == RESET_STATUS | value << 11
    await bench.gp0(0xE6000000)

    values = {2: 0xA5A5A, 3: 0x5A5A5, 4: 0xC3C3C, 5: 0x2BCDEF}
    for register, value in values.items():
        await bench.gp0(0xE0000000 | register << 24 | value | 0xC00000)
    for command in (0x10, 0x1F):  # 11h to 1Fh are the same.
        for register, value in values.items():
            await bench.gp1(command, register)
            assert int(dut.result.value) == value, f"GP1({command:x}h) {register}"
        for register in (0, 1, 6, 9, 15):
            await bench.gp1(command, register)
            assert int(dut.result.value) == values[5], f"GP1({command:x}h) {register} changed the result"
        await bench.gp1(command, 7)
        assert int(dut.result.value) == 2
        await bench.gp1(command, 8)
        assert int(dut.result.value) == 0
    assert bench.status() == RESET_STATUS
    assert bench.stores == 0


@cocotb.test()
async def interrupt(dut) -> None:
    """GP0(1Fh) raises the interrupt and only GP1(02h) or a reset clears it."""
    bench = Bench(dut)
    await bench.start()
    for clear in (0x02, 0x00):
        await bench.gp0(0x1F000000)
        assert dut.irq.value == 1 and bench.status() == RESET_STATUS | 1 << 24
        await bench.gp0(0xE1000000)
        await bench.gp1(0x01)
        assert dut.irq.value == 1
        await bench.gp1(clear)
        assert dut.irq.value == 0 and bench.status() == RESET_STATUS


@cocotb.test()
async def dma_request(dut) -> None:
    """GPUSTAT.25 follows ready or valid, as the direction asks."""
    bench = Bench(dut)
    await bench.start()

    async def check(ready: int, valid: int, where: str) -> None:
        for direction in range(4):
            await bench.gp1(0x04, direction)
            request = (0, ready, ready, valid)[direction]
            expected = RESET_STATUS & ~(5 << 26) | direction << 29 | ready * 5 << 26 | valid << 27 | request << 25
            assert bench.status() == expected, f"direction {direction}, {where}"

    await check(1, 0, "idle")
    await bench.gp0(0xC0000000, at(5, 5))
    await check(1, 0, "in a packet")
    await bench.gp0(at(2, 1))
    assert not dut.ready.value and not dut.valid.value
    await bench.until(dut.valid)
    await check(0, 1, "with a word to read")
    dut.get.value = 1
    await bench.clock()
    dut.get.value = 0
    await check(1, 0, "after the word")


@cocotb.test()
async def abort(dut) -> None:
    """GP1(01h) drops a packet or transfer that is waiting for the CPU."""
    bench = Bench(dut)
    await bench.start()
    await bench.whole_screen()
    for words in ((0x02FFFFFF, at(0, 0)), (0xA0000000, at(0, 0), at(4, 4), 0x11112222), (0xC0000000, 0, at(4, 4))):
        await bench.gp0(*words)
        if words[0] >> 24 == 0xA0:
            bench.model.gp0([0xA0000000, at(0, 0), at(2, 1), words[-1]])  # What had arrived stays.
        await bench.until(dut.valid if words[0] >> 24 == 0xC0 else dut.ready)
        await bench.gp1(0x01)
        assert dut.ready.value == 1 and dut.valid.value == 0
        await bench.both(0x60FF00FF, at(20, 20), at(3, 3))
        await bench.compare(f"after aborting {words[0]:08x}")


def packet_length(op: int) -> int:
    """The words in a packet, from the tables in psx-spx."""
    if 0x20 <= op < 0x40:
        vertices = 4 if op & 8 else 3
        return 1 + vertices * (2 if op & 4 else 1) + (vertices - 1 if op & 0x10 else 0)
    if 0x40 <= op < 0x60:
        return 4 if op & 0x10 else 3
    if 0x60 <= op < 0x80:
        return 2 + (op >> 2 & 1) + (op & 0x18 == 0)
    if 0x80 <= op < 0xA0:
        return 4
    if 0xA0 <= op < 0xE0:
        return 3
    return 3 if op == 0x02 else 1


@cocotb.test()
async def packet_lengths(dut) -> None:
    """Every command but the polylines takes the words that belong to it."""
    bench = Bench(dut)
    await bench.start()
    for op in range(0x100):
        if op & 0xE8 == 0x48 or op in range(0xE1, 0xE7):
            continue  # Polylines are not implemented, and the registers have a test.
        # As a command, a parameter would set the mask bits. As a parameter it
        # is a position off the screen, or a height of zero.
        parameters = [0xE6000003] * (packet_length(op) - 1)
        if 0x80 <= op < 0xE0:
            parameters[-1] = at(1, 1)
        await bench.gp0(op << 24, *parameters)
        if op >> 5 == 5:
            await bench.gp0(0xE6000003)
        if op >> 5 == 6:
            await bench.until(dut.valid)
            dut.get.value = 1
            await bench.clock()
            dut.get.value = 0
        marker = 0x100 | op
        await bench.gp0(0xE1000000 | marker)
        await bench.gp1(0x02)
        assert bench.status() == RESET_STATUS | marker, f"after GP0({op:02x}h): {bench.status():08x}"


@cocotb.test()
async def lines_are_skipped(dut) -> None:
    """Single lines are not implemented: they must not draw anything else."""
    bench = Bench(dut)
    await bench.start()
    await bench.whole_screen()
    await bench.gp0(0x40FFFFFF, at(10, 10), at(30, 20))
    await bench.gp0(0x50FFFFFF, at(10, 10), 0xFFFFFF, at(30, 20))
    await bench.both(0x60123456, at(50, 50), at(9, 2))
    await bench.compare("after two lines")


@cocotb.test()
async def fills(dut) -> None:
    """Fills cover multiples of 16 pixels, wrap, and ignore clip, offset and mask."""
    bench = Bench(dut)
    await bench.start()
    rng = bench.rng
    await bench.both(0xE3000000 | 100 << 10 | 100)
    await bench.both(0xE4000000 | 101 << 10 | 101)
    await bench.both(0xE5000000 | 7 << 11 | 5)
    for corner, size in (
        (at(0x1F, 3), at(1, 1)),  # X rounds down
        (at(0x20, 6), at(0x10, 2)),
        (at(0x20, 9), at(0x11, 2)),  # The width rounds up
        (at(0x3F0, 511), at(0x21, 3)),  # Past both edges
        (at(0x40, 20), at(0x3F1, 1)),  # The whole width
        (at(0x40, 22), at(0, 5)),
        (at(0x40, 22), at(5, 0)),
        (at(0x40, 22), at(0x400, 0x200)),  # Zero, both of them
        (0xFFFFFFFF, 0xFE01FC01),  # The unused bits do not count
    ):
        await bench.both(0xE6000000 | rng.randrange(4))
        await bench.both(0x02000000 | rng.getrandbits(24), corner, size)
        await bench.compare(f"fill of {size:08x} at {corner:08x}")


@cocotb.test()
async def transfers(dut) -> None:
    """Uploads, copies and downloads of any size, across the edges, with the mask bits."""
    bench = Bench(dut)
    await bench.start()
    rng = bench.rng
    # None of these counts for a transfer.
    await bench.both(0xE3000000 | 100 << 10 | 100)
    await bench.both(0xE5000000 | 7 << 11 | 5)
    await bench.interlace(field=0)
    for i in range(120):
        await bench.both(0xE6000000 | i % 4)
        width, height = rng.randrange(1, 20), rng.randrange(1, 6)
        size = at(width, height) | rng.getrandbits(6) << 10 | rng.getrandbits(7) << 25
        # Near an edge half of the time. The two never overlap.
        low = at(rng.choice((rng.randrange(WIDTH), 1020)), rng.choice((rng.randrange(20, 200), 509)))
        high = at(rng.choice((rng.randrange(WIDTH), 1017)), rng.randrange(256, 500))
        source, target = rng.sample((low, high), 2)
        count = (width * height + 1) // 2
        await bench.both(0xA0000000 | rng.getrandbits(24), source, size, *(rng.getrandbits(32) for _ in range(count)))
        await bench.both(0x80000000 | rng.getrandbits(24), source, target, size)
        await bench.compare(f"transfer {i}, {width}x{height} from {source:08x} to {target:08x}")
        pixels = [bench.vram[y * WIDTH + x] for x, y in Gpu.block(target, size)]
        words = await bench.download(target, size, count)
        actual = [word >> shift & 0xFFFF for word in words for shift in (0, 16)]
        assert actual[: len(pixels)] == pixels, f"download {i}"
    # A size of zero is the largest one.
    await bench.both(0xE6000000)
    await bench.both(0x80000000, at(0, 100), at(0, 300), at(0, 1))
    await bench.both(0x80000000, at(3, 0), at(700, 0), at(1, 0))
    await bench.compare("copies of the largest size")


def random_vertex(rng: random.Random, offset: tuple[int, int]) -> int:
    """A vertex that lands near the drawing area once `offset` is added."""
    x, y = rng.randrange(40, 150), rng.randrange(40, 140)
    # The bits above the 11 of a coordinate do not count.
    unused = rng.getrandbits(5) << 11 | rng.getrandbits(5) << 27
    return at((x - offset[0]) & 0x7FF, (y - offset[1]) & 0x7FF) | unused


async def random_shapes(bench: Bench, count: int) -> None:
    """Flat polygons and rectangles in all modes, near the edges of the drawing area."""
    rng = bench.rng
    offset = (0, 0)
    for i in range(count):
        if i % 10 == 0:
            left, top = rng.randrange(60, 80), rng.randrange(60, 80)
            await bench.both(0xE3000000 | top << 10 | left)
            await bench.both(0xE4000000 | top + rng.randrange(50) << 10 | left + rng.randrange(60))
            offset = rng.randrange(-90, 90), rng.randrange(-90, 90)
            await bench.both(0xE5000000 | (offset[1] & 0x7FF) << 11 | offset[0] & 0x7FF)
        await bench.both(0xE1000000 | rng.randrange(4) << 5)
        await bench.both(0xE6000000 | rng.choice((0, 0, 1, 2, 3)))

        color = rng.getrandbits(24)
        op = rng.choice((0x20, 0x28, 0x28, 0x60, 0x68, 0x70, 0x78)) | rng.choice((0, 2))
        words = [op << 24 | color, random_vertex(rng, offset)]
        if op < 0x40:
            words += [random_vertex(rng, offset) for _ in range(3 if op & 8 else 2)]
            if op & 8 and rng.random() < 0.3:  # Upright, which has a faster way
                a, d = words[1], words[4]
                words[2], words[3] = d & 0xFFFF | a & 0xFFFF0000, a & 0xFFFF | d & 0xFFFF0000
        elif op < 0x68:
            words.append(at(rng.randrange(40), rng.randrange(30)))
        await bench.both(*words)
        if i % 5 == 4:
            await bench.compare(f"shapes up to {i}: " + " ".join(f"{word:08x}" for word in words))


@cocotb.test()
async def flat_shapes(dut) -> None:
    """Which pixels are drawn, blended and masked, on a progressive screen."""
    bench = Bench(dut)
    await bench.start()
    await random_shapes(bench, 200)
    await bench.compare("the last shapes")


@cocotb.test()
async def interlaced_shapes(dut) -> None:
    """Drawing and fills skip the lines on screen, unless GP0(E1h) bit 10 is set."""
    bench = Bench(dut)
    await bench.start()
    for field in (0, 1):
        await bench.interlace(field)
        await random_shapes(bench, 60)
        await bench.whole_screen()
        await bench.both(0xE5000000)
        await bench.both(0xE6000000)
        for visible in (0, 0x400):
            await bench.both(0xE1000000 | visible)
            for top in (300, 301):
                for height in (1, 2, 5):
                    color = bench.rng.getrandbits(24)
                    await bench.both(0x02000000 | color, at(320, top), at(40, height))
                    await bench.both(0x60000000 | color, at(400, top), at(9, height))
                    await bench.both(0x20000000 | color, at(500, top), at(520, top), at(500, top + height))
                    await bench.compare(f"field {field}, E1h {visible:x}, {height} lines at {top}")


@cocotb.test()
async def field_changes(dut) -> None:
    """If the field changes in the middle of a shape, what is now on screen is left alone."""
    bench = Bench(dut)
    await bench.start()
    await bench.whole_screen()
    for command in (0x60FFFFFF, 0x02FFFFFF):
        halfway = 0
        for flip in range(15, 150, 9):
            stored = [0, 0]
            await bench.interlace(field=0)
            await bench.gp0(command, at(320, 300), at(32, 40))
            for i in range(PATIENCE):
                if dut.ready.value:
                    break
                if i == flip:
                    dut.field.value = 1
                    dut.done.value = 0
                    await FallingEdge(dut.clk)
                if dut.req.value and dut.write.value:
                    y = int(dut.pixel_addr.value) >> 10
                    assert y & 1 != int(dut.field.value), f"stored to line {y}, which is on screen"
                    stored[y & 1] += 1
                await bench.clock()
            # A store that the change made pointless must not wait forever.
            assert dut.ready.value, f"GP0({command >> 24:02x}h) got stuck"
            halfway += min(stored) > 0
        assert halfway > 8, "the field rarely changed in the middle"


@cocotb.test()
async def gouraud(dut) -> None:
    """Shaded polygons cover the same pixels as flat ones, with colors in between."""
    bench = Bench(dut)
    await bench.start()
    await bench.whole_screen()
    await bench.gp0(0x02000000, at(0, 0), at(160, 120))
    await bench.until(dut.ready)
    rng = bench.rng
    for i in range(40):
        width, height = (140, 110) if i % 10 == 9 else (60, 50)
        corners = [(rng.randrange(width), rng.randrange(height)) for _ in range(3 + i % 2)]
        colors = [rng.getrandbits(24) for _ in corners]
        if i < 4:  # All corners alike is exactly that color.
            colors = [colors[0]] * len(colors)
        before = bench.vram.copy()
        words = [word for color, corner in zip(colors, corners, strict=True) for word in (color, at(*corner))]
        words[0] |= (0x38 if len(corners) == 4 else 0x30) << 24
        await bench.gp0(*words)
        await bench.until(dut.ready)
        expected: dict[tuple[int, int], tuple[list[int], int]] = {}
        for n in range(len(corners) - 2):
            (ax, ay), (bx, by), (cx, cy) = corners[n : n + 3]
            area = (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)
            for x, y in triangle(*corners[n : n + 3]):
                b = (x - ax) * (cy - ay) - (y - ay) * (cx - ax)
                c = (bx - ax) * (y - ay) - (by - ay) * (x - ax)
                sign = 1 if area > 0 else -1
                expected[x, y] = [sign * weight for weight in (area - b - c, b, c)], n
        for y in range(120):
            for x in range(160):
                actual = bench.vram[y * WIDTH + x]
                if (x, y) not in expected:
                    assert actual == before[y * WIDTH + x], f"polygon {i} drew {x},{y}"
                    continue
                weights, n = expected[x, y]
                if i < 4:
                    assert actual == color15(colors[0]), f"polygon {i} at {x},{y}"
                for shift in (0, 8, 16):
                    corner_channels = [color >> shift & 0xFF for color in colors[n : n + 3]]
                    exact = sum(w * channel for w, channel in zip(weights, corner_channels, strict=True))
                    one = sum(weights)  # A step of 8 bits, on the scale of exact
                    channel = 8 * (actual >> shift // 8 * 5 & 0x1F)
                    # Within one step, before the low three bits are dropped
                    assert (channel - 1) * one <= exact < (channel + 9) * one, f"polygon {i} at {x},{y}"


@cocotb.test()
async def textured_polygons(dut) -> None:
    """An unscaled textured quad is a copy, from the page that the polygon names."""
    bench = Bench(dut)
    await bench.start()
    await bench.whole_screen()
    rng = bench.rng
    await bench.gp0(0xE1000000 | 0x3600)  # Only sprites are flipped, by bits 12 and 13.
    for op in (0x2C, 0x2D, 0x3D, 0x2C):
        page = rng.randrange(8, 14) | rng.randrange(2) << 4 | 2 << 7  # 15-bit texels
        width, height = rng.randrange(9, 60), rng.randrange(9, 40)
        left, top = rng.randrange(400), rng.randrange(400)
        u, v = rng.randrange(100), rng.randrange(100)
        words = [op << 24 | 0x808080]
        for i, (x, y) in enumerate(((0, 0), (width, 0), (0, height), (width, height))):
            if op & 0x10 and i:
                words.append(rng.getrandbits(24))
            words += [at(left + x, top + y), (page << 16 if i == 1 else 0) | v + y << 8 | u + x]
        before = bench.vram.copy()
        await bench.gp0(*words)
        await bench.until(dut.ready)
        for y in range(top - 1, top + height + 1):
            for x in range(left - 1, left + width + 1):
                expected = before[y % HEIGHT * WIDTH + x % WIDTH]
                if left <= x < left + width and top <= y < top + height:
                    row = (page >> 4 & 1) * 256 + v + y - top
                    texel = before[row * WIDTH + (page & 15) * 64 + u + x - left]
                    expected = texel or expected
                actual = bench.vram[y % HEIGHT * WIDTH + x % WIDTH]
                assert actual == expected, f"{op:02x} at {x},{y}: {actual:04x}, expected {expected:04x}"
        # Bits 9 and up of GP0(E1h) stay.
        assert bench.status() & 0x7FF == page | 0x600
