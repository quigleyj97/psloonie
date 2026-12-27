from harness import run_cocotb


def test_queues() -> None:
    run_cocotb(
        toplevel="queues",
        test_module="queues_tb",
        filesets=["rtl"],
    )
