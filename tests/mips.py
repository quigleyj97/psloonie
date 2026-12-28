"""A small MIPS I assembler for programs that run on the simulated console."""

from __future__ import annotations

import struct
from collections.abc import Iterator
from contextlib import contextmanager

ROM_BYTES = 512 * 1024
ENTRY = 0x400  # After the exception vectors
SHELL = 0x8003_0000
HANDLER = 0x8000_0080
POST = 0x1F80_2041

ZERO, V0, V1, A0, A1, A2, A3, T0, T1, T2, T3 = 0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
S0, S1, K0, K1, RA = 16, 17, 26, 27, 31
STATUS, CAUSE, EPC = 12, 13, 14

LOADS = {1: 0x24, 2: 0x25, 4: 0x23}
STORES = {1: 0x28, 2: 0x29, 4: 0x2B}
CU2 = 1 << 30


class Program:
    """A ROM image that starts at BFC00000h.

    Loads and jumps are followed by a nop in their delay slot. The
    methods from `write` on use t0 to t3.
    """

    def __init__(self) -> None:
        self.code: list[int] = []
        self.labels: dict[str, int] = {}
        self.fixups: list[tuple[int, str]] = []
        self.data: dict[int, bytes] = {}
        self.new_labels = 0
        self.li(T0, CU2)  # Exceptions go to RAM from here on
        self.mtc0(T0, STATUS)
        with self.handler():
            self.write(POST, 0xEE, 1)
            self.beq(ZERO, ZERO, self.label())

    def emit(self, *words: int) -> None:
        self.code += words

    def imm(self, op: int, rs: int, rt: int, value: int) -> None:
        self.emit(op << 26 | rs << 21 | rt << 16 | value & 0xFFFF)

    def nop(self, count: int = 1) -> None:
        self.emit(*[0] * count)

    def li(self, rt: int, value: int) -> None:
        self.imm(0x0F, 0, rt, value >> 16)
        self.imm(0x0D, rt, rt, value)

    def addiu(self, rt: int, rs: int, value: int) -> None:
        self.imm(0x09, rs, rt, value)

    def op_and(self, rd: int, rs: int, rt: int) -> None:
        self.emit(rs << 21 | rt << 16 | rd << 11 | 0x24)

    def load(self, rt: int, offset: int, base: int, size: int = 4) -> None:
        self.imm(LOADS[size], base, rt, offset)
        self.nop()

    def store(self, rt: int, offset: int, base: int, size: int = 4) -> None:
        self.imm(STORES[size], base, rt, offset)

    def mtc0(self, rt: int, rd: int) -> None:
        self.emit(0x4080_0000 | rt << 16 | rd << 11)
        self.nop(2)

    def mfc0(self, rt: int, rd: int) -> None:
        self.emit(0x4000_0000 | rt << 16 | rd << 11)
        self.nop()

    def new_label(self) -> str:
        """Name a label that `label` places later."""
        self.new_labels += 1
        return f".{self.new_labels}"

    def label(self, name: str | None = None) -> str:
        name = name or self.new_label()
        self.labels[name] = len(self.code)
        return name

    def branch(self, op: int, rs: int, rt: int, target: str) -> None:
        self.fixups.append((len(self.code), target))
        self.imm(op, rs, rt, 0)
        self.nop()

    def beq(self, rs: int, rt: int, target: str) -> None:
        self.branch(4, rs, rt, target)

    def bne(self, rs: int, rt: int, target: str) -> None:
        self.branch(5, rs, rt, target)

    def write(self, address: int, value: int, size: int = 4) -> None:
        self.li(T0, address)
        self.li(T1, value)
        self.store(T1, 0, T0, size)

    def read(self, address: int, size: int = 4) -> None:
        """Load into t2."""
        self.li(T0, address)
        self.load(T2, 0, T0, size)

    def wait(self, address: int, mask: int, value: int, size: int = 4) -> None:
        """Poll until the bits in `mask` are `value`."""
        self.li(T0, address)
        self.li(T1, value)
        self.li(T3, mask)
        top = self.label()
        self.load(T2, 0, T0, size)
        self.op_and(T2, T2, T3)
        self.bne(T2, T1, top)

    def repeat(self, register: int, count: int) -> str:
        """Start a loop, to end with `again`."""
        self.li(register, count)
        return self.label()

    def again(self, register: int, top: str) -> None:
        self.addiu(register, register, -1)
        self.bne(register, ZERO, top)

    def delay(self, loops: int) -> None:
        self.again(T0, self.repeat(T0, loops))

    def copy(self, source: int, target: int, count: int) -> None:
        """Copy words. A target in the I/O area is a port."""
        self.li(T0, source)
        self.li(T1, target)
        top = self.repeat(T3, count)
        self.load(T2, 0, T0)
        self.store(T2, 0, T1)
        self.addiu(T0, T0, 4)
        if target >> 12 != 0x1F801:
            self.addiu(T1, T1, 4)
        self.again(T3, top)

    @contextmanager
    def handler(self) -> Iterator[None]:
        """Install the code emitted inside as the exception handler."""
        skip = self.new_label()
        self.beq(ZERO, ZERO, skip)
        start = len(self.code)
        yield
        count = len(self.code) - start
        self.label(skip)
        self.copy(0xBFC0_0000 + ENTRY + 4 * start, HANDLER, count)

    def place(self, offset: int, data: bytes) -> int:
        """Put data in the ROM, and return its address."""
        self.data[offset] = data
        return 0xBFC0_0000 + offset

    def rom(self) -> bytes:
        """The image. After the program it tells the simulator that it passed."""
        self.write(POST, 7, 1)
        self.li(T0, SHELL)
        self.emit(T0 << 21 | 8, 0)  # jr
        code = list(self.code)
        for at, target in self.fixups:
            code[at] |= self.labels[target] - at - 1 & 0xFFFF
        rom = bytearray(ROM_BYTES)
        jump = struct.pack("<2I", 0x1000_0000 | ENTRY // 4 - 1, 0)
        rom[: len(jump)] = jump
        for offset, data in {ENTRY: struct.pack(f"<{len(code)}I", *code), **self.data}.items():
            assert not any(rom[offset : offset + len(data)]), "the program and its data overlap"
            rom[offset : offset + len(data)] = data
        assert len(rom) == ROM_BYTES
        return bytes(rom)
