-- An 8-bit counter shown on the LEDs, advancing TICK_HZ times per second.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity blinky is
  generic (
    CLK_HZ  : positive := 25_000_000;
    TICK_HZ : positive := 4
  );
  port (
    clk : in  std_logic;
    rst : in  std_logic;  -- synchronous, active high
    led : out std_logic_vector(7 downto 0)
  );
end entity blinky;

architecture rtl of blinky is
  constant CYCLES_PER_TICK : positive := CLK_HZ / TICK_HZ;

  signal prescaler : natural range 0 to CYCLES_PER_TICK - 1 := 0;
  signal count     : unsigned(7 downto 0) := (others => '0');
begin
  process (clk)
  begin
    if rising_edge(clk) then
      if rst = '1' then
        prescaler <= 0;
        count     <= (others => '0');
      elsif prescaler = CYCLES_PER_TICK - 1 then
        prescaler <= 0;
        count     <= count + 1;
      else
        prescaler <= prescaler + 1;
      end if;
    end if;
  end process;

  led <= std_logic_vector(count);
end architecture rtl;
