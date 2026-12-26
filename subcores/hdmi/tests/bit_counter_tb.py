import cocotb
from cocotb.triggers import Timer


@cocotb.test()
async def verify_every_byte(dut):
    for value in range(256):
        dut.input_data.value = value
        await Timer(1, unit="ns")
        assert dut.count.value == value.bit_count(), f"{value:#04x}"
