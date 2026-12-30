"""Write the image of a formatted PlayStation memory card without saves.

    python3 scripts/blank_memcard.py blank.mcr

The image is a raw 128 KiB one, which emulators also use.
"""

import argparse
from pathlib import Path

FRAME_BYTES = 128
BLOCK_BYTES = 64 * FRAME_BYTES


def frame(data: bytes) -> bytes:
    """Pad data to a frame, which ends with the exclusive or of its other bytes."""
    check = 0
    for value in data:
        check ^= value
    return data.ljust(FRAME_BYTES - 1, b"\0") + bytes([check])


def blank_memcard() -> bytes:
    """Return 16 blocks. The first one is the directory, and the others are free."""
    header = frame(b"MC")
    free = frame(b"\xa0" + bytes(7) + b"\xff\xff")
    # The list of bad sectors, without any.
    unused = frame(b"\xff\xff\xff\xff" + bytes(4) + b"\xff\xff")
    # The last frame is for testing writes, and has a copy of the header.
    directory = (header + free * 15 + unused * 20).ljust(BLOCK_BYTES - FRAME_BYTES, b"\0") + header
    return directory + bytes(15 * BLOCK_BYTES)


def main() -> None:
    parser = argparse.ArgumentParser(description="Write the image of a blank PlayStation memory card.")
    parser.add_argument("file", type=Path)
    parser.parse_args().file.write_bytes(blank_memcard())


if __name__ == "__main__":
    main()
