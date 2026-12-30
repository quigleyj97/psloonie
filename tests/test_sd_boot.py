"""The console's files on a FAT32 card, as the FPGA finds them without a host."""

import random
from collections.abc import Collection
from pathlib import Path

import pytest
from fat32 import Card, fat_entry
from harness import run_verilog

HERE = Path(__file__).resolve().parent
BIOS, DISC, SAVES = "BIOS    BIN", "DISC    BIN", "MEMCARD1MCR"
RNG = random.Random(1)
ROM = RNG.randbytes(1024)
FORMATTED = b"MC" + bytes(125) + b"\x0e" + RNG.randbytes(128 * 1024 - 128)
SECTOR = b"\0" + b"\xff" * 10 + b"\0" + bytes([0, 2, 0, 2]) + RNG.randbytes(2336)

WRONG_CRC, WRONG_BIOS_CRC, NO_BLOCK, OLD_CARD, DEAF, RESET = (1 << n for n in range(6))
NO_FILE_SYSTEM, NO_BIOS, IN_PIECES = 1, 2, 3


def filled(
    card: Card | None = None,
    bios: bytes | None = ROM,
    disc: bytes | None = SECTOR * 3,
    saves: bytes | None = FORMATTED,
    pieces: Collection[str] = (),
) -> Card:
    """Add the files to a card, except those that are None."""
    card = card or Card()
    for name, data in ((BIOS, bios), (DISC, disc), (SAVES, saves)):
        if data is not None:
            card.add(name, data, gap_after=1 if name in pieces else None)
    return card


def crowded():
    """Entries that only look like the files, and small clusters."""
    card = Card(cluster_blocks=1, fats=1, kind=0x0B, volume=300)
    card.entries += fat_entry("BIOS    BIN", 0, 0, 0x08)
    card.add("\xe5IOS    BIN", b"deleted")
    card.add("BIOS    BIN", bytes(1024), attributes=0x10)
    card.add("BIOS    BAK", bytes(1024))
    card.add("BIOS2   BIN", bytes(1024))
    for i in range(40):
        card.entries += fat_entry("\x41o\0t\0h\0e\0r\0", 0, 0xFFFF_FFFF, 0x0F)
        card.add(f"OTHER{i:03}TXT", b"other")
    card.starts.clear()
    # More clusters than one block of the table has.
    return filled(card, disc=SECTOR * 40)


# Card, faults, problem
CASES = {
    "all": (filled(), 0, 0),
    "bios-only": (filled(disc=None, saves=None), 0, 0),
    "crowded": (crowded(), 0, 0),
    "large-clusters": (filled(Card(cluster_blocks=128)), 0, 0),
    "wrong-crc": (filled(), WRONG_CRC, 0),
    "wrong-bios-crc": (filled(), WRONG_BIOS_CRC, 0),
    "no-block": (filled(), NO_BLOCK, 0),
    "old-card": (filled(), OLD_CARD, 0),
    "deaf": (filled(), DEAF, 0),
    "reset": (filled(), RESET, 0),
    "empty-disc": (filled(disc=b"", saves=None), 0, 0),
    "wrong-size-saves": (filled(saves=FORMATTED[:-1]), 0, 0),
    "unformatted-saves": (filled(saves=bytes(128 * 1024)), 0, 0),
    "other-partition": (filled(Card(kind=0xEE)), 0, NO_FILE_SYSTEM),
    "blank": (None, 0, NO_FILE_SYSTEM),
    "no-bios": (filled(bios=None), 0, NO_BIOS),
    "wrong-size-bios": (filled(bios=ROM + b"\0"), 0, NO_BIOS),
    "bios-in-pieces": (filled(Card(cluster_blocks=1), pieces=[BIOS]), 0, IN_PIECES),
    "disc-in-pieces": (filled(pieces=[DISC]), 0, IN_PIECES),
    "saves-in-pieces": (filled(pieces=[SAVES]), 0, IN_PIECES),
}


@pytest.mark.parametrize("part", range(4))
def test_sd_boot(tmp_path: Path, part: int) -> None:
    lines = []
    for name, (card, faults, problem) in list(CASES.items())[part::4]:
        (tmp_path / name).write_bytes(card.image() if card else bytes(1024))
        starts = dict(card.starts) if card else {}
        if name in ("wrong-size-saves", "unformatted-saves"):
            del starts[SAVES]
        blocks = " ".join(str(starts.get(file, -1)) for file in (BIOS, DISC, SAVES))
        lines.append(f"{name} {faults} {problem} {blocks}\n")
    (tmp_path / "cases").write_text("".join(lines))
    run_verilog(
        toplevel="sd_boot_tb",
        filesets=["rtl"],
        entities=["sd_disc"],
        generics={"sd_disc": {"bios_blocks": 2}},
        verilog_sources=[HERE / "sd_model.sv", HERE / "sd_boot_tb.sv"],
        build_name=f"sd_boot_tb_{part}",
        run_dir=tmp_path,
        plusargs=["+cases=cases"],
    )
