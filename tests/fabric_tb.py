"""cocotb tests for rtl/fabric.vhdl.

Bench plays the three requesters and the memory controller. Every clock it checks
whose request is offered, that all of it arrives, and who gets each answer.
"""

import random
from dataclasses import dataclass

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, ReadOnly, Timer

REQUESTERS = ("cpu", "gpu", "spu")
WRITE_ALL = 0xFFFF


@dataclass
class Request:
    line: int
    mask: int = 0
    payload: int = 0
    word: int = 0


class Bench:
    def __init__(self, dut, seed: int = 0) -> None:
        self.dut = dut
        self.rng = random.Random(seed)
        self.requests: dict[str, Request] = {}
        self.reading: list[str] = []  # Whose reads are under way, oldest first
        self.turn = "cpu"  # Who goes first when CPU and drawing both ask

    async def start(self) -> None:
        Clock(self.dut.clk, 28_572, unit="ps").start()  # 35 MHz
        await self.reset()

    async def reset(self) -> None:
        self.requests.clear()
        await FallingEdge(self.dut.clk)
        self._drive()
        self.dut.reset.value = 1
        await FallingEdge(self.dut.clk)
        self.dut.reset.value = 0
        self.reading.clear()
        self.turn = "cpu"

    def read(self, requester: str) -> None:
        """Raise a read. It stays up until it is answered."""
        self._raise(requester, mask=0)

    def write(self, requester: str, mask: int = WRITE_ALL) -> None:
        """Raise a write. It stays up until it is taken."""
        self._raise(requester, mask)

    def _raise(self, requester: str, mask: int) -> None:
        assert requester not in self.requests
        self.requests[requester] = Request(
            self.rng.getrandbits(18), mask, self.rng.getrandbits(128), self.rng.getrandbits(2)
        )

    def _drive(self) -> None:
        dut = self.dut
        # A requester that asks for nothing has junk on its other signals.
        junk = Request(0x2AAAA, 0x5555, 0x5555, 1)
        for name in REQUESTERS:
            request = self.requests.get(name, junk)
            getattr(dut, f"{name}_req").value = int(name in self.requests)
            getattr(dut, f"{name}_line").value = request.line
            if name != "spu":
                getattr(dut, f"{name}_mask").value = request.mask
                getattr(dut, f"{name}_payload").value = request.payload
        dut.cpu_word.value = self.requests.get("cpu", junk).word
        dut.accept.value = 0
        dut.done.value = 0
        dut.early.value = 0

    def _next(self) -> str | None:
        """Return whose request should be offered."""
        ready = [name for name in REQUESTERS if name in self.requests and name not in self.reading]
        if "spu" in ready:
            return "spu"
        if len(ready) == 2:
            return self.turn
        return ready[0] if ready else None

    async def step(self, *, accept: int = 0, done: int = 0, early: int = 0) -> str | None:
        """Advance one clock and return whose request was offered.

        With `accept`, the memory controller takes it. `done` and `early`
        answer the oldest read.
        """
        dut = self.dut
        assert self.reading or not (done or early), "the test answers a read that was not made"
        await FallingEdge(dut.clk)
        self._drive()
        offered = self._next()
        dut.accept.value = int(accept and offered is not None)
        dut.done.value = done
        dut.early.value = early
        await ReadOnly()

        assert dut.req.value == (offered is not None), f"req={dut.req.value}, expected {offered}"
        request = self.requests[offered] if offered else None
        if request:
            assert dut.line.value == request.line, f"not the line of {offered}"
            assert dut.mask.value == request.mask, f"not the mask of {offered}"
            assert dut.word.value == (request.word if offered == "cpu" else 0)
            if request.mask:
                assert dut.payload.value == request.payload, f"not the payload of {offered}"

        taken = offered if accept and request and request.mask else None
        answered = self.reading[0] if done else None
        for name in REQUESTERS:
            assert getattr(dut, f"{name}_done").value == (name == answered), f"{name}_done, expected {answered}"
            if name != "spu":
                assert getattr(dut, f"{name}_taken").value == (name == taken), f"{name}_taken, expected {taken}"
        assert dut.cpu_early.value == int(early and self.reading[0] == "cpu")

        if answered:
            self.reading.pop(0)
            del self.requests[answered]
        if accept and offered:
            if taken:
                del self.requests[offered]
            else:
                self.reading.append(offered)
            if offered != "spu":
                self.turn = "gpu" if offered == "cpu" else "cpu"
        return offered


@cocotb.test()
async def offers_in_same_clock(dut) -> None:
    """A request reaches the memory controller in the clock it is raised, and stays until accepted."""
    bench = Bench(dut)
    await bench.start()
    assert await bench.step() is None
    for requester in REQUESTERS:
        bench.read(requester)
        for _ in range(3):
            assert await bench.step() == requester
        assert await bench.step(accept=1) == requester
        assert await bench.step() is None, "offered again while its read is under way"
        await bench.step(done=1)
        assert await bench.step() is None


@cocotb.test()
async def line_reaches_memory_combinationally(dut) -> None:
    """The offer follows the requesters within a clock, without an edge in between."""
    bench = Bench(dut)
    await bench.start()
    for requester, line in (("cpu", 0x12345), ("gpu", 0x23456), ("spu", 0x34567)):
        getattr(dut, f"{requester}_req").value = 1
        getattr(dut, f"{requester}_line").value = line
        await Timer(1, unit="ns")
        assert (dut.req.value, dut.line.value) == (1, line)
        getattr(dut, f"{requester}_req").value = 0
        await Timer(1, unit="ns")
        assert dut.req.value == 0


@cocotb.test()
async def any_mask_is_a_write(dut) -> None:
    """A single byte makes a write, which is over once accepted: the next follows at once."""
    bench = Bench(dut)
    await bench.start()
    for requester in ("cpu", "gpu"):
        for mask in [WRITE_ALL, *(1 << i for i in range(16))]:
            bench.write(requester, mask)
            assert await bench.step(accept=1) == requester
            assert not bench.requests
    assert await bench.step() is None


@cocotb.test()
async def cpu_and_drawing_take_turns(dut) -> None:
    """While both keep asking they alternate, whoever went first, and nobody waits for nothing."""
    bench = Bench(dut)
    await bench.start()
    for first, second in (("cpu", "gpu"), ("gpu", "cpu")):
        await bench.reset()
        order = []
        bench.write(first)
        order.append(await bench.step(accept=1))
        for _ in range(10):
            for requester in ("cpu", "gpu"):
                if requester not in bench.requests:
                    bench.write(requester)
            order.append(await bench.step(accept=1))
        assert order == [first, second] * 5 + [first]

    # Alone, either can go on without a break.
    for requester in ("cpu", "gpu"):
        bench.requests.clear()
        for _ in range(5):
            bench.write(requester)
            assert await bench.step(accept=1) == requester


@cocotb.test()
async def sound_goes_first(dut) -> None:
    """Sound passes both others, and does not change whose turn it is between them."""
    bench = Bench(dut)
    await bench.start()
    bench.write("cpu")
    await bench.step(accept=1)
    bench.write("cpu")
    bench.write("gpu")
    assert await bench.step() == "gpu"
    bench.read("spu")
    assert await bench.step(accept=1) == "spu"
    assert await bench.step(accept=1) == "gpu"
    assert await bench.step(accept=1) == "cpu"
    await bench.step(done=1)


@cocotb.test()
async def reads_overlap(dut) -> None:
    """Three reads can be under way. Each answer goes to its requester, in the order of the accepts."""
    bench = Bench(dut)
    await bench.start()
    orders = (("cpu", "gpu", "spu"), ("gpu", "spu", "cpu"), ("spu", "cpu", "gpu"), ("spu", "gpu", "cpu"))
    for order in orders:
        for requester in order:
            bench.read(requester)
            assert await bench.step(accept=1) == requester
        assert bench.reading == list(order)
        assert await bench.step() is None
        for _ in order:
            await bench.step(early=1)  # step checks that only a CPU read passes this on
            await bench.step(done=1)
        assert not bench.reading


@cocotb.test()
async def accept_along_with_done(dut) -> None:
    """A read accepted in the clock another ends takes the right place in line."""
    bench = Bench(dut)
    await bench.start()
    # One read under way
    bench.read("cpu")
    await bench.step(accept=1)
    bench.read("gpu")
    assert await bench.step(accept=1, done=1) == "gpu"
    assert bench.reading == ["gpu"]
    # Two under way
    bench.read("cpu")
    await bench.step(accept=1)
    bench.read("spu")
    assert await bench.step(accept=1, done=1) == "spu"
    assert bench.reading == ["cpu", "spu"]
    # The requester that is answered can read again in the next clock.
    await bench.step(done=1)
    bench.read("cpu")
    assert await bench.step(accept=1) == "cpu"
    await bench.step(done=1)
    await bench.step(done=1)
    assert await bench.step() is None


@cocotb.test()
async def reset_forgets_reads(dut) -> None:
    """After a reset with reads under way, every requester can read again, starting with the CPU."""
    bench = Bench(dut)
    await bench.start()
    for requester in ("gpu", "spu", "cpu"):
        bench.read(requester)
        await bench.step(accept=1)
    await bench.reset()
    for requester in REQUESTERS:
        bench.read(requester)
    assert [await bench.step(accept=1) for _ in REQUESTERS] == ["spu", "cpu", "gpu"]
    for _ in REQUESTERS:
        await bench.step(done=1)


@cocotb.test()
async def random_traffic(dut) -> None:
    """All requesters at random, against a controller that accepts and answers at random."""
    bench = Bench(dut, seed=1)
    await bench.start()
    rng = bench.rng
    accepted = dict.fromkeys(REQUESTERS, 0)
    deepest = 0
    for clock in range(20_000):
        busy = 0.9 if clock // 1000 % 2 else 0.2
        for requester in REQUESTERS:
            if requester not in bench.requests and rng.random() < busy:
                if requester == "spu" or rng.random() < 0.5:
                    bench.read(requester)
                else:
                    bench.write(requester, rng.choice([WRITE_ALL, rng.randrange(1, WRITE_ALL)]))
        accept = rng.random() < 0.5
        done = bool(bench.reading) and rng.random() < 0.3
        early = bool(bench.reading) and not done and rng.random() < 0.3
        offered = await bench.step(accept=accept, done=done, early=early)
        if accept and offered:
            accepted[offered] += 1
        deepest = max(deepest, len(bench.reading))
    assert min(accepted.values()) > 1000, f"too little traffic: {accepted}"
    assert deepest == 3
