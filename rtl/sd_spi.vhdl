library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Exchanges bytes with an SD card in SPI mode 0. The card shifts MISO after a
-- falling edge of SCLK, so it is sampled a full half period later, as SCLK
-- rises.
entity sd_spi is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        -- Half a period of SCLK takes half+1 clocks.
        half        : in unsigned(7 downto 0);
        -- start is ignored while busy. rx is valid from done to the next start.
        start       : in std_logic;
        tx          : in unsigned(7 downto 0);
        busy        : out std_logic;
        done        : out std_logic;
        rx          : out unsigned(7 downto 0);

        sclk        : out std_logic;
        mosi        : out std_logic;
        miso        : in std_logic
    );
end entity;

architecture rtl of sd_spi is
    signal shift    : unsigned(7 downto 0);
    signal count    : unsigned(7 downto 0);
    signal bits     : unsigned(2 downto 0);
begin
    mosi <= shift(7);

    process(clk)
    begin
        if rising_edge(clk) then
            done <= '0';
            if busy = '0' then
                if start = '1' then
                    busy <= '1';
                    shift <= tx;
                    bits <= (others => '0');
                    count <= half;
                end if;
            elsif count /= 0 then
                count <= count-1;
            else
                count <= half;
                sclk <= not sclk;
                if sclk = '0' then
                    rx <= rx(6 downto 0) & miso;
                else
                    shift <= shift(6 downto 0) & '1';
                    bits <= bits+1;
                    if bits = 7 then
                        busy <= '0';
                        done <= '1';
                    end if;
                end if;
            end if;
            if reset = '1' then
                busy <= '0';
                done <= '0';
                sclk <= '0';
                shift <= (others => '1');
            end if;
        end if;
    end process;
end architecture;
