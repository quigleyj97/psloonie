library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Time divider to create the CPU frequency from the core base frequency
-- This mainly exists to support pausing the CPU during delays in data
-- fetching that aren't true to hardware.
-- 35 MHz * 3024 / 3125 = 33.8688 MHz.
entity timebase is
    port (
        clk                 : in std_logic;
        reset               : in std_logic;
        host_wait           : in std_logic;
        tick                : out std_logic;
        sample_tick         : out std_logic
    );
end entity;

architecture rtl of timebase is
    signal phase : unsigned(11 downto 0);
    signal divider : unsigned(9 downto 0);
begin
    tick <= '1' when host_wait = '0' and phase >= 101 else '0';
    sample_tick <= '1' when tick = '1' and divider = 767 else '0';
    process(clk)
    begin
        if rising_edge(clk) then
            if reset = '1' then
                phase <= (others => '0');
                divider <= (others => '0');
            elsif host_wait = '1' then
                null;
            elsif tick = '1' then
                phase <= phase - 101;
                if divider = 767 then
                    divider <= (others => '0');
                else
                    divider <= divider + 1;
                end if;
            else
                phase <= phase + 3024;
            end if;
        end if;
    end process;
end architecture;
