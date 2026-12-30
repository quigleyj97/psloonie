"""Build small microSD card images with a FAT32 partition, for the test benches."""

import struct
from dataclasses import dataclass, field

BLOCK = 512
END = 0x0FFF_FFFF


def fat_entry(name, first=0, size=0, attributes=0x20):
    assert len(name) == 11
    return struct.pack("<11sB8xH4xHI", name.encode("latin-1"), attributes, first >> 16, first & 0xFFFF, size)


@dataclass
class Card:
    """A card whose files are added one after another. `starts` has their first blocks.

    The FAT is far smaller than the standard allows, to keep the image small.
    """

    cluster_blocks: int = 8
    fats: int = 2
    volume: int = 5
    kind: int = 0x0C
    fat_blocks: int = 6
    root: int = 2
    clusters: dict = field(default_factory=dict)
    links: dict = field(default_factory=dict)
    entries: bytes = b""
    next_cluster: int = 3
    starts: dict = field(default_factory=dict)

    @property
    def data_start(self):
        return self.volume + 32 + self.fats * self.fat_blocks

    def allocate(self, data, gap_after=None):
        """Store data from the next free cluster on, optionally with a gap after some of its clusters."""
        size = self.cluster_blocks * BLOCK
        chain = []
        for at in range(0, len(data), size):
            if at // size == gap_after:
                self.next_cluster += 1
            chain.append(self.next_cluster)
            self.clusters[self.next_cluster] = data[at : at + size].ljust(size, b"\0")
            self.next_cluster += 1
        self.links.update(zip(chain, [*chain[1:], END]))
        return chain[0]

    def add(self, name, data, gap_after=None, attributes=0x20):
        first = 0
        if data:
            first = self.allocate(data, gap_after)
            self.starts[name] = self.data_start + (first - 2) * self.cluster_blocks
        self.entries += fat_entry(name, first, len(data), attributes)

    def image(self):
        # The root directory follows its chain, with a gap between any two clusters.
        size = self.cluster_blocks * BLOCK
        parts = [self.entries[at : at + size] for at in range(0, len(self.entries) + 32, size)]
        chain = [self.root]
        for _ in parts[1:]:
            self.next_cluster += 1
            chain.append(self.next_cluster)
            self.next_cluster += 1
        self.links.update(zip(chain, [*chain[1:], END]))
        self.clusters.update((c, part.ljust(size, b"\0")) for c, part in zip(chain, parts))

        table = bytearray(self.fat_blocks * BLOCK)
        struct.pack_into("<2I", table, 0, 0x0FFF_FFF8, END)
        for cluster, link in self.links.items():
            # The top four bits are reserved, and mean nothing.
            struct.pack_into("<I", table, 4 * cluster, link | 0xA000_0000)

        boot = bytearray(BLOCK)
        struct.pack_into("<HBHB", boot, 11, BLOCK, self.cluster_blocks, 32, self.fats)
        struct.pack_into("<I", boot, 36, self.fat_blocks)
        struct.pack_into("<I", boot, 44, self.root)
        partition = bytearray(BLOCK)
        struct.pack_into("<B3xI", partition, 450, self.kind, self.volume)
        partition[510:] = boot[510:] = b"\x55\xaa"

        end = self.data_start + (max(self.clusters) - 1) * self.cluster_blocks
        image = bytearray(end * BLOCK)

        def put(block, data):
            image[block * BLOCK : block * BLOCK + len(data)] = data

        put(0, partition)
        put(self.volume, boot)
        for n in range(self.fats):
            put(self.volume + 32 + n * self.fat_blocks, table)
        for cluster, data in self.clusters.items():
            put(self.data_start + (cluster - 2) * self.cluster_blocks, data)
        return bytes(image)
