-- ULX3S toplevel: blinky on the eight user LEDs. Hold PWR to reset the counter.

library ieee;
use ieee.std_logic_1164.all;

entity ulx3s_top is
  port (
    clk_25mhz  : in  std_logic;
    btn        : in  std_logic_vector(6 downto 0);  -- btn(0) is PWR, active low; the rest are active high
    led        : out std_logic_vector(7 downto 0);
    wifi_gpio0 : out std_logic   -- keep high so the ESP32 does not reset the board
  );
end entity ulx3s_top;

architecture rtl of ulx3s_top is
  -- Starts at '1' so the design comes out of configuration in reset.
  signal reset_synchronizer : std_logic_vector(1 downto 0) := "11";
begin
  wifi_gpio0 <= '1';

  -- The button is asynchronous to the clock, so synchronise it before using it as a reset.
  process (clk_25mhz)
  begin
    if rising_edge(clk_25mhz) then
      reset_synchronizer <= reset_synchronizer(0) & not btn(0);
    end if;
  end process;

  u_blinky : entity work.blinky
    generic map (
      CLK_HZ  => 25_000_000,
      TICK_HZ => 4
    )
    port map (
      clk => clk_25mhz,
      rst => reset_synchronizer(1),
      led => led
    );
end architecture rtl;
