library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity queues is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        push        : in std_logic;
        value       : in unsigned(31 downto 0);
        ready       : out std_logic;

        valid       : out std_logic;
        head        : out unsigned(31 downto 0);
        pop         : in std_logic;

        -- At least 32 words are free. A linked-list DMA starts or continues an
        -- entry only then: this stands in for the GPU's DMA request.
        room        : out std_logic
    );
end entity;

architecture rtl of queues is
    type ram_t is array(0 to 255) of unsigned(31 downto 0);
    signal ram          : ram_t;
    signal wr           : unsigned(7 downto 0);
    signal rd           : unsigned(7 downto 0);
    signal next_rd      : unsigned(7 downto 0);
    signal put          : std_logic;
    -- The word at the head is read ahead of time. If it is being written in the
    -- same clock, it bypasses the RAM, whose answer to that is not defined.
    signal data         : unsigned(31 downto 0);
    signal forwarded    : unsigned(31 downto 0);
    signal bypass       : std_logic;
begin
    valid <= '1' when wr /= rd else '0';
    ready <= '1' when wr+1 /= rd else '0';
    room <= '1' when wr-rd < 224 else '0';
    put <= push and ready;
    next_rd <= rd+1 when pop = '1' and valid = '1' else rd;
    head <= forwarded when bypass = '1' else data;

    process(clk)
    begin
        if rising_edge(clk) then
            rd <= next_rd;
            data <= ram(to_integer(next_rd));
            forwarded <= value;
            bypass <= '0';
            if put = '1' then
                ram(to_integer(wr)) <= value;
                wr <= wr+1;
                if wr = next_rd then
                    bypass <= '1';
                end if;
            end if;
            if reset = '1' then
                wr <= (others => '0');
                rd <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
