"""A model of VRAM and of the GP0 commands that write it, one packet at a time.

Textures and Gouraud shading are left out. This follows psx-spx's description, so
that it does not repeat mistakes of the RTL.
"""

from __future__ import annotations

from collections.abc import Iterator

WIDTH, HEIGHT = 1024, 512
MASKED = 0x8000


def signed11(value: int) -> int:
    return (value & 0x7FF ^ 0x400) - 0x400


def point(word: int) -> tuple[int, int]:
    """The signed position in a vertex word."""
    return signed11(word), signed11(word >> 16)


def color15(color: int) -> int:
    return color >> 3 & 0x1F | (color >> 11 & 0x1F) << 5 | (color >> 19 & 0x1F) << 10


def blend(back: int, front: int, method: int) -> int:
    result = 0
    for shift in (0, 5, 10):
        b, f = back >> shift & 0x1F, front >> shift & 0x1F
        mixed = ((b + f) // 2, b + f, b - f, b + f // 4)[method]
        result |= min(max(mixed, 0), 0x1F) << shift
    return result


def triangle(a: tuple[int, int], b: tuple[int, int], c: tuple[int, int]) -> Iterator[tuple[int, int]]:
    """The pixels of a triangle: those on a right or bottom edge are not in it."""

    def side(p: tuple[int, int], q: tuple[int, int], x: int, y: int) -> int:
        return (q[0] - p[0]) * (y - p[1]) - (q[1] - p[1]) * (x - p[0])

    if side(a, b, *c) < 0:
        b, c = c, b
    if side(a, b, *c) == 0:
        return
    # Clockwise on the screen: top edges go right, left edges go up.
    edges = [(p, q, q[1] < p[1] or (q[1] == p[1] and q[0] > p[0])) for p, q in ((a, b), (b, c), (c, a))]
    for y in range(min(a[1], b[1], c[1]), max(a[1], b[1], c[1]) + 1):
        for x in range(min(a[0], b[0], c[0]), max(a[0], b[0], c[0]) + 1):
            if all((e := side(p, q, x, y)) > 0 or (e == 0 and owned) for p, q, owned in edges):
                yield x, y


class Gpu:
    def __init__(self, vram: list[int]) -> None:
        self.vram = vram
        self.mode = 0
        self.clip = (0, 0, 0, 0)  # Left, top, right, bottom, all inside
        self.offset = (0, 0)
        self.mask = 0
        self.hidden_only = False  # 480i: GP1(08h) has bits 2 and 5 set
        self.field = 0

    def _shown(self, y: int) -> bool:
        return self.hidden_only and not self.mode >> 10 & 1 and y & 1 == self.field

    def _store(self, x: int, y: int, value: int) -> None:
        """Store a pixel as all but fills do, under the control of GP0(E6h)."""
        at = y % HEIGHT * WIDTH + x % WIDTH
        if not (self.mask & 2 and self.vram[at] & MASKED):
            self.vram[at] = value | (MASKED if self.mask & 1 else 0)

    def _draw(self, x: int, y: int, op: int, color: int) -> None:
        left, top, right, bottom = self.clip
        if not (left <= x <= right and top <= y <= bottom) or self._shown(y):
            return
        value = color15(color)
        if op & 2:
            value = blend(self.vram[y * WIDTH + x], value, self.mode >> 5 & 3)
        self._store(x, y, value)

    def gp0(self, words: list[int]) -> None:
        op = words[0] >> 24
        if op == 0x02:
            self._fill(words)
        elif op >> 5 in (1, 3):
            corners = [(x + self.offset[0], y + self.offset[1]) for x, y in map(point, words[1:])]
            color = words[0] & 0xFFFFFF
            if op >> 5 == 1:
                assert not op & 0x14, "textures and shading are not modeled"
                for i in range(len(corners) - 2):
                    for x, y in triangle(*corners[i : i + 3]):
                        self._draw(x, y, op, color)
            else:
                assert not op & 0x04, "textures are not modeled"
                fixed = (0, 1, 8, 16)[op >> 3 & 3]
                width, height = (fixed, fixed) if fixed else (words[2] & 0x3FF, words[2] >> 16 & 0x1FF)
                for y in range(corners[0][1], corners[0][1] + height):
                    for x in range(corners[0][0], corners[0][0] + width):
                        self._draw(x, y, op, color)
        elif op >> 5 == 4:
            pixels = self.block(words[1], words[3])
            for (x, y), (from_x, from_y) in zip(self.block(words[2], words[3]), pixels, strict=True):
                self._store(x, y, self.vram[from_y * WIDTH + from_x])
        elif op >> 5 == 5:
            for i, (x, y) in enumerate(self.block(words[1], words[2])):
                self._store(x, y, words[3 + i // 2] >> i % 2 * 16 & 0xFFFF)
        elif op == 0xE1:
            self.mode = words[0] & 0x3FFF
        elif op == 0xE3:
            self.clip = (words[0] & 0x3FF, words[0] >> 10 & 0x1FF, *self.clip[2:])
        elif op == 0xE4:
            self.clip = (*self.clip[:2], words[0] & 0x3FF, words[0] >> 10 & 0x1FF)
        elif op == 0xE5:
            self.offset = (signed11(words[0]), signed11(words[0] >> 11))
        elif op == 0xE6:
            self.mask = words[0] & 3
        else:
            raise NotImplementedError(f"GP0({op:02x}h)")

    def _fill(self, words: list[int]) -> None:
        left, top = words[1] & 0x3F0, words[1] >> 16 & 0x1FF
        width, height = (words[2] & 0x3FF) + 0xF & ~0xF, words[2] >> 16 & 0x1FF
        for y in range(top, top + height):
            if not self._shown(y):
                for x in range(left, left + width):
                    self.vram[y % HEIGHT * WIDTH + x % WIDTH] = color15(words[0])

    @staticmethod
    def block(corner: int, size: int) -> list[tuple[int, int]]:
        """The pixels of a transfer, in order. A size of zero is the largest one."""
        left, top = corner & 0x3FF, corner >> 16 & 0x1FF
        width, height = ((size & 0x3FF) - 1) % WIDTH + 1, ((size >> 16 & 0x1FF) - 1) % HEIGHT + 1
        return [((left + x) % WIDTH, (top + y) % HEIGHT) for y in range(height) for x in range(width)]
