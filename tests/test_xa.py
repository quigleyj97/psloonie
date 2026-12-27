import random
from pathlib import Path

import xa_model
from harness import run_verilog

HERE = Path(__file__).resolve().parent


def sector(rng, coding):
    data = bytearray(2340)
    data[4:8] = data[8:12] = bytes([1, 1, 0x64, coding])
    for group in range(18):
        base = 12 + 128 * group
        headers = bytes(rng.randrange(4) << 4 | rng.choice((0, 1, 2, 4, 8, 12, 13)) for _ in range(8))
        data[base:base + 4] = headers[:4]
        data[base + 4:base + 12] = headers
        data[base + 12:base + 16] = headers[4:]
        data[base + 16:base + 128] = bytes(rng.randrange(256) for _ in range(112))
    return bytes(data)


def scenario(seed, ticks):
    rng = random.Random(seed)
    codings = [0x01, 0x00, 0x05, 0x04, 0x01, 0x11, 0x00, 0x01]
    sectors = [sector(rng, c) for c in codings]
    stim = []
    tick = 3
    for i, coding in enumerate(codings):
        stim.append((tick, "S", i, coding, 0, 0, 0))
        tick += rng.randrange(400, 2500)
    stim.append((ticks // 3, "V", 0x7f, 0, 0x7f, 0, 0))
    stim.append((ticks // 2, "V", 0x3f, 0x3f, 0x3f, 0x3f, 0))
    stim.append((ticks // 2 + 500, "V", 0xff, 0x80, 0xff, 0x80, 0))
    stim.append((2 * ticks // 3, "V", 0x80, 0, 0x80, 0, 1))
    stim.append((2 * ticks // 3 + 300, "V", 0x80, 0, 0x80, 0, 0))
    stim.append((2 * ticks // 3 + 900, "F", 0, 0, 0, 0, 0))
    stim.sort(key=lambda x: x[0])
    return sectors, codings, stim


def model_run(sectors, stim, ticks):
    xa = xa_model.Xa()
    out = []
    i = 0
    for tick in range(ticks):
        while i < len(stim) and stim[i][0] == tick:
            _, op, a, b, c, d, e = stim[i]
            if op == "S":
                xa.decode(sectors[a], b)
            elif op == "F":
                xa.flush()
            else:
                xa.atv, xa.mute = (a, b, c, d), bool(e)
            i += 1
        out.append(xa.tick())
    return out


def test_xa_matches_model(tmp_path: Path) -> None:
    ticks = 12000
    sectors, _, stim = scenario(1, ticks)
    with open(tmp_path / "sectors.hex", "w") as f:
        for data in sectors:
            for w in range(585):
                f.write(data[4 * w:4 * w + 4][::-1].hex() + "\n")
    with open(tmp_path / "stim.txt", "w") as f:
        for row in stim:
            f.write(" ".join(str(x) for x in row) + "\n")
    run_verilog(
        toplevel="xa_tb",
        filesets=["rtl"],
        entities=["xa"],
        verilog_sources=[HERE / "xa_tb.sv"],
        run_dir=tmp_path,
        plusargs=[f"+ticks={ticks}"],
    )
    rows = [tuple(int(x) for x in line.split())
            for line in (tmp_path / "out.txt").read_text().splitlines()]
    expected = model_run(sectors, stim, ticks)
    assert len(rows) == ticks
    for tick, (got, want) in enumerate(zip(rows, expected)):
        assert got == want, f"tick {tick}: rtl {got} model {want}"
    assert sum(1 for left, _ in expected if left) > ticks // 2
