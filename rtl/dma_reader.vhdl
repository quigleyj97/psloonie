library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dma_reader is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        on_en       : in std_logic;
        keep        : in std_logic;
        addr        : in unsigned(20 downto 2);
        have        : out std_logic;
        word        : out unsigned(31 downto 0);
        ahead       : in std_logic;
        ahead_addr  : in unsigned(20 downto 2);
        -- A request from an earlier clock is still waiting for done.
        waiting     : out std_logic;
        req         : out std_logic;
        req_addr    : out unsigned(20 downto 2);
        done        : in std_logic;
        line_words  : in unsigned(127 downto 0);
        line_valid  : in std_logic_vector(3 downto 0);
        line_early  : in std_logic;
        reply       : in unsigned(127 downto 0)
    );
end entity;

architecture rtl of dma_reader is
    subtype slot_t is natural range 0 to 1;
    type tag_array is array(slot_t) of unsigned(20 downto 4);
    type valid_array is array(slot_t) of std_logic_vector(3 downto 0);
    type line_array is array(slot_t) of unsigned(127 downto 0);
    signal tags         : tag_array;
    signal valids       : valid_array;
    signal lines        : line_array;

    -- After an early answer, the third word follows a clock later and the
    -- fourth a clock after that. Until then, words are taken from reply.
    signal arriving     : unsigned(1 downto 0);
    signal newest       : slot_t;
    signal last_word    : unsigned(1 downto 0);

    signal asked        : std_logic;
    signal asked_addr   : unsigned(20 downto 2);
    signal unwanted     : std_logic;

    signal match        : std_logic_vector(1 downto 0);
    signal ahead_match  : std_logic_vector(1 downto 0);
    signal there        : std_logic;
    signal ahead_there  : std_logic;
    signal slot         : slot_t;
    signal fill         : slot_t;
    signal from_reply   : std_logic;
    signal missing      : std_logic;
    signal line         : unsigned(127 downto 0);
begin
    -- The cache may hold only some words of a line, so look for the word.
    lookup : for i in slot_t generate
        match(i) <= '1' when tags(i) = addr(20 downto 4)
                         and valids(i)(to_integer(addr(3 downto 2))) = '1'
                        else '0';
        ahead_match(i) <= '1' when tags(i) = ahead_addr(20 downto 4)
                               and valids(i)(to_integer(ahead_addr(3 downto 2))) = '1'
                              else '0';
    end generate;
    there <= or match;
    ahead_there <= or ahead_match;
    slot <= 1 when match(1) = '1' else 0;
    -- Replace the line that is not in use.
    fill <= 1 when match(0) = '1' else 0;

    from_reply <= '1' when arriving /= 0 and newest = slot else '0';
    missing <= '1' when arriving = 2 and newest = slot and last_word = addr(3 downto 2) else '0';
    have <= on_en and there and not missing;
    line <= reply when from_reply = '1' else lines(slot);
    with addr(3 downto 2) select word <=
        line(31 downto 0) when "00",
        line(63 downto 32) when "01",
        line(95 downto 64) when "10",
        line(127 downto 96) when others;

    waiting <= asked;
    -- One request at a time, and none while a line is still coming in.
    req <= '1' when asked = '1'
                or (on_en = '1' and arriving = 0
                    and (there = '0' or (ahead = '1' and ahead_there = '0')))
               else '0';
    req_addr <= asked_addr when asked = '1' else
                ahead_addr when there = '1' else
                addr;

    process(clk)
    begin
        if rising_edge(clk) then
            asked <= req and not done;
            if asked = '0' then
                asked_addr <= req_addr;
            end if;
            unwanted <= asked and not done and (unwanted or not keep);

            if arriving /= 0 then
                arriving <= arriving-1;
            end if;
            if arriving = 1 then
                lines(newest) <= reply;
            end if;
            if req = '1' and done = '1' and unwanted = '0' then
                tags(fill) <= req_addr(20 downto 4);
                lines(fill) <= line_words;
                newest <= fill;
                last_word <= req_addr(3 downto 2)-1;
                if line_early = '1' then
                    valids(fill) <= "1111";
                    arriving <= "10";
                else
                    valids(fill) <= line_valid;
                    arriving <= "00";
                end if;
            end if;

            if reset = '1' or keep = '0' then
                valids <= (others => "0000");
                arriving <= "00";
            end if;
            if reset = '1' then
                asked <= '0';
                unwanted <= '0';
            end if;
        end if;
    end process;
end architecture;
