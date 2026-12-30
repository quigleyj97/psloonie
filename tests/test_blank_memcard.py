"""The script that makes a blank memory card."""

import sys
from functools import reduce
from operator import xor

import blank_memcard


def test_blank(tmp_path, monkeypatch):
    path = tmp_path / "MEMCARD1.MCR"
    monkeypatch.setattr(sys, "argv", ["blank_memcard.py", str(path)])
    blank_memcard.main()
    data = path.read_bytes()
    assert len(data) == 128 * 1024

    frames = [data[at : at + 128] for at in range(0, len(data), 128)]
    assert all(reduce(xor, frame) == 0 for frame in frames)
    # The FPGA only accepts a card that starts like this: see signature in sd_disc.vhdl.
    assert frames[0] == b"MC" + bytes(125) + b"\x0e"
    assert frames[63] == frames[0]
    # Each block is free, has no size, and is not followed by another one.
    assert all(frame[:10] == b"\xa0" + bytes(7) + b"\xff\xff" for frame in frames[1:16])
    assert all(frame[:10] == b"\xff" * 4 + bytes(4) + b"\xff\xff" for frame in frames[16:36])
    assert not any(b"".join(frames[36:63] + frames[64:]))
