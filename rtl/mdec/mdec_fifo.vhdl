library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- A FIFO of 64 words that shows the oldest one at `head`
entity mdec_fifo is
    generic (
        width       : positive
    );
    port (
        clk         : in std_logic;
        clear       : in std_logic;

        -- Only while used is below 64.
        push        : in std_logic;
        value       : in unsigned(width-1 downto 0);

        -- Only while valid.
        pop         : in std_logic;
        head        : out unsigned(width-1 downto 0);
        valid       : out std_logic;

        used        : out unsigned(6 downto 0)
    );
end entity;

architecture rtl of mdec_fifo is
    type ram_t is array(0 to 63) of unsigned(width-1 downto 0);
    signal ram          : ram_t;
    signal wr           : unsigned(5 downto 0);
    signal rd           : unsigned(5 downto 0);
    -- The words in the RAM, which are those behind the head.
    signal stored       : unsigned(6 downto 0);
    signal load         : std_logic;
begin
    load <= '1' when stored /= 0 and (valid = '0' or pop = '1') else '0';
    used <= stored+1 when valid = '1' else stored;

    process(clk)
    begin
        if rising_edge(clk) then
            if push = '1' then
                ram(to_integer(wr)) <= value;
            end if;
            if load = '1' then
                head <= ram(to_integer(rd));
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if push = '1' then
                wr <= wr+1;
            end if;
            if load = '1' then
                rd <= rd+1;
                valid <= '1';
            elsif pop = '1' then
                valid <= '0';
            end if;
            if push = '1' and load = '0' then
                stored <= stored+1;
            elsif push = '0' and load = '1' then
                stored <= stored-1;
            end if;
            if clear = '1' then
                wr <= (others => '0');
                rd <= (others => '0');
                stored <= (others => '0');
                valid <= '0';
            end if;
        end if;
    end process;
end architecture;
