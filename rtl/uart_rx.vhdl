library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Receives bytes at 1 Mbaud, or 3 Mbaud while fast is high, from a 35 MHz clock.
entity uart_rx is
    port (
        clk     : in std_logic;
        reset   : in std_logic;
        fast    : in std_logic;
        rx      : in std_logic;
        valid   : out std_logic;
        octet   : out unsigned(7 downto 0)
    );
end entity;

architecture rtl of uart_rx is
    constant idle       : natural := 0;
    constant start_bit  : natural := 1;
    constant first_bit  : natural := 2;
    constant last_bit   : natural := 9;
    constant stop_bit   : natural := 10;

    signal rx_sync      : std_logic_vector(1 downto 0);
    signal position     : natural range idle to stop_bit;
    signal countdown    : natural range 0 to 34;
begin
    valid <= '1' when position = stop_bit and countdown = 0 and rx_sync(1) = '1' else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            rx_sync <= rx_sync(0) & rx;
            if position = idle then
                -- Sample in the middle of each bit from here on.
                countdown <= 5 when fast = '1' else 17;
                if rx_sync(1) = '0' then
                    position <= start_bit;
                end if;
            elsif countdown /= 0 then
                countdown <= countdown-1;
            else
                if fast = '0' then
                    countdown <= 34;
                elsif position = 2 or position = 5 or position = 8 then
                    -- Three bits take 35 clocks.
                    countdown <= 10;
                else
                    countdown <= 11;
                end if;
                if position = stop_bit or (position = start_bit and rx_sync(1) = '1') then
                    position <= idle;
                else
                    position <= position+1;
                end if;
                if position >= first_bit and position <= last_bit then
                    octet <= rx_sync(1) & octet(7 downto 1);
                end if;
            end if;
            if reset = '1' then
                rx_sync <= "11";
                position <= idle;
            end if;
        end if;
    end process;
end architecture;
