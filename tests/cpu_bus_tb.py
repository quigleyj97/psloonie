"""cocotb tests for rtl/cpu_bus.vhdl.

Every clock, Bench checks who has the port, what is on it and who gets the
acknowledge against the rules in owner(). The tests also state the outcome of
the cases that matter.
"""

import random
from itertools import product

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly

FLAGS = ("dma_busy", "dma_req", "queued", "fetch", "data_req", "posted")
ACKS = {"dma": "dma_ack", "queue": "queue_ack", "fetch": "fetch_ack", "data": "data_ack"}
# Address, byte enables and data of each source. A queue address is one bit shorter.
FIELDS = {
    "dma": (("dma_ma", 22), ("dma_we", 4), ("dma_mw", 32)),
    "queue": (("queue_addr", 21), ("queue_lanes", 4), ("queue_data", 32)),
    "fetch": (("fetch_addr", 22),),
    "data": (("data_addr", 22), ("data_we", 4), ("data_mw", 32)),
}


def owner(flags: dict[str, int], holder: str | None) -> str | None:
    """Return who has the port, or None if there is no request.

    `holder` is the side, "dma" or "cpu", whose last request is unanswered.
    It keeps the port. Which of the CPU's own requests goes first is not held.
    """
    stores = flags["queued"] or flags["posted"]
    if holder == "dma" or (holder is None and flags["dma_busy"] and not stores):
        return "dma" if flags["dma_req"] else None
    if flags["queued"]:
        return "queue"
    if flags["posted"]:
        return "data"
    if flags["fetch"]:
        return "fetch"
    return "data" if flags["data_req"] else None


class Bench:
    def __init__(self, dut, seed: int = 0) -> None:
        self.dut = dut
        self.rng = random.Random(seed)
        self.holder: str | None = None
        self.fields: dict[str, int] = {}

    async def start(self) -> None:
        Clock(self.dut.clk, 28_572, unit="ps").start()  # 35 MHz
        self.randomize()
        await self.reset()

    def randomize(self) -> None:
        """Give every source a new address and data."""
        self.fields = {
            name: self.rng.getrandbits(width) for fields in FIELDS.values() for name, width in fields
        }

    async def reset(self) -> None:
        await self.step(reset=1)
        self.holder = None

    async def step(self, *, ack: int = 0, reset: int = 0, **flags: int) -> str | None:
        """Advance one clock with only the given flags up, and return who has the port.

        A request is acknowledged if `ack` is set. Inputs change on the falling
        edge, so the outputs checked are those the next rising edge will see.
        """
        dut = self.dut
        inputs = dict.fromkeys(FLAGS, 0) | flags
        assert inputs["data_req"] or not inputs["posted"], "posted describes a data request"
        who = owner(inputs, self.holder)
        ack = int(ack and who is not None)

        await FallingEdge(dut.clk)
        for name, value in (inputs | self.fields).items():
            getattr(dut, name).value = value
        dut.ack.value = ack
        dut.reset.value = reset
        await ReadOnly()
        if reset:
            return None

        context = f"{inputs}, held by {self.holder}"
        assert dut.req.value == (who is not None), f"req={dut.req.value}: {context}"
        for source, signal in ACKS.items():
            got = getattr(dut, signal).value
            assert got == (ack and source == who), f"{signal}={got}, expected {who} to own the port: {context}"
        if who is not None:
            address, *rest = (self.fields[name] for name, _ in FIELDS[who])
            assert dut.ma.value == address, f"wrong address for {who}: {context}"
            if who == "fetch":
                assert dut.we.value == 0, "a fetch must not write"
            else:
                assert [dut.we.value, dut.mw.value] == rest, f"wrong data for {who}: {context}"
        self.holder = None if who is None or ack else "dma" if who == "dma" else "cpu"
        return who


@cocotb.test()
async def every_combination(dut) -> None:
    """All combinations of requests, with the port free and held by either side."""
    bench = Bench(dut)
    await bench.start()
    for holder, ack, *values in product((None, "cpu", "dma"), (0, 1), *[(0, 1)] * len(FLAGS)):
        flags = dict(zip(FLAGS, values, strict=True))
        if flags["posted"] and not flags["data_req"]:
            continue
        await bench.reset()
        if holder == "cpu":
            await bench.step(fetch=1)
        elif holder == "dma":
            await bench.step(dma_busy=1, dma_req=1)
        assert bench.holder == holder
        bench.randomize()
        await bench.step(ack=ack, **flags)


@cocotb.test()
async def stores_go_first(dut) -> None:
    """DMA and a fetch wait for the queued stores and the one that may still join them."""
    bench = Bench(dut)
    await bench.start()
    waiting = {"dma_busy": 1, "dma_req": 1, "fetch": 1}
    for _ in range(3):
        assert await bench.step(**waiting, queued=1, data_req=1, posted=1) == "queue"
        assert await bench.step(**waiting, queued=1, data_req=1, posted=1, ack=1) == "queue"
        bench.randomize()
    assert await bench.step(**waiting, data_req=1, posted=1) == "data"
    assert await bench.step(**waiting, data_req=1, posted=1, ack=1) == "data"
    assert await bench.step(**waiting, ack=1) == "dma"
    assert await bench.step(fetch=1, ack=1) == "fetch"


@cocotb.test()
async def store_joins_queue_midway(dut) -> None:
    """A store on the port may move to the queue. The request stays up, unchanged."""
    bench = Bench(dut)
    await bench.start()
    bench.fields["data_addr"] = bench.fields["queue_addr"]
    bench.fields["data_we"] = bench.fields["queue_lanes"]
    bench.fields["data_mw"] = bench.fields["queue_data"]
    assert await bench.step(data_req=1, posted=1) == "data"
    before = [dut.ma.value, dut.we.value, dut.mw.value]
    bench.fields["data_addr"] ^= 0x1234  # The CPU's next access takes its place.
    assert await bench.step(queued=1, data_req=1, dma_busy=1, dma_req=1) == "queue"
    assert [dut.ma.value, dut.we.value, dut.mw.value] == before
    assert await bench.step(queued=1, data_req=1, dma_busy=1, dma_req=1, ack=1) == "queue"


@cocotb.test()
async def request_keeps_port(dut) -> None:
    """Neither DMA nor the CPU takes the port over before the other's acknowledge."""
    bench = Bench(dut)
    await bench.start()
    assert await bench.step(fetch=1) == "fetch"
    for _ in range(5):
        assert await bench.step(fetch=1, dma_busy=1, dma_req=1) == "fetch"
    assert await bench.step(fetch=1, dma_busy=1, dma_req=1, ack=1) == "fetch"

    assert await bench.step(dma_busy=1, dma_req=1, data_req=1) == "dma"
    for _ in range(5):
        assert await bench.step(dma_req=1, data_req=1) == "dma"  # dma_busy fell
    assert await bench.step(dma_req=1, data_req=1, ack=1) == "dma"
    assert await bench.step(dma_req=1, data_req=1, ack=1) == "data"


@cocotb.test()
async def reset_releases_port(dut) -> None:
    """A request under way at reset does not hold the port after it."""
    bench = Bench(dut)
    await bench.start()
    assert await bench.step(dma_busy=1, dma_req=1) == "dma"
    await bench.step(dma_busy=1, dma_req=1, reset=1)
    bench.holder = None
    assert await bench.step(dma_req=1, fetch=1) == "fetch"


@cocotb.test()
async def random_requests(dut) -> None:
    """Random requests and acknowledges, with new addresses and data every clock."""
    bench = Bench(dut, seed=1)
    await bench.start()
    counts = dict.fromkeys((None, *ACKS), 0)
    for _ in range(10_000):
        flags = {name: bench.rng.getrandbits(1) for name in FLAGS}
        flags["posted"] &= flags["data_req"]
        bench.randomize()
        counts[await bench.step(ack=bench.rng.random() < 0.4, **flags)] += 1
    assert min(counts.values()) > 100, f"too little of something: {counts}"
