library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.spu_pkg.all;

-- ADPCM block decoder for the SPU's voices
--
-- Each voice asks for its next block while the current one plays. The decoder
-- takes the waiting voices in turn, and writes 31 samples to the half of the
-- voice's sample buffer that isn't playing: the last three of the block
-- before, for the interpolation, and then the 28 of the block.
entity spu_decoder is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        voice       : in unsigned(4 downto 0);
        -- Decode the block at address, in units of 8 bytes, for voice. This
        -- replaces an earlier request that isn't ready.
        request     : in std_logic;
        address     : in u16;
        half        : in std_logic;
        -- The first block of a sound, with nothing before it.
        first       : in std_logic;
        -- Whether voice's request is done, and the flags of its block.
        ready       : out std_logic;
        flags       : out unsigned(2 downto 0);

        -- Sound RAM, in lines of 16 bytes. mem_req falls after mem_done.
        mem_req     : out std_logic;
        mem_line    : out unsigned(14 downto 0);
        mem_done    : in std_logic;
        mem_reply   : in unsigned(127 downto 0);

        -- The sample buffers: voice, half and entry.
        sample_we   : out std_logic;
        sample_addr : out unsigned(10 downto 0);
        sample      : out s16
    );
end entity;

architecture rtl of spu_decoder is
    constant POS            : integers(0 to 7) := (0, 60, 115, 98, 122, 122, 122, 122);
    constant NEG            : integers(0 to 7) := (0, 0, -52, -55, -60, -60, -60, -60);

    -- Requests: address, half and first.
    type request_ram is array(0 to 31) of unsigned(17 downto 0);
    signal requests         : request_ram;
    signal waiting          : std_logic_vector(31 downto 0);
    signal done             : std_logic_vector(31 downto 0);
    type flags_ram is array(0 to 31) of unsigned(2 downto 0);
    signal block_flags      : flags_ram;

    -- The last three samples each voice decoded, oldest in the high bits.
    type history_ram is array(0 to 31) of signed(47 downto 0);
    signal histories        : history_ram;
    signal history          : signed(47 downto 0);

    type states is (s_scan, s_fetch, s_fetch_next, s_fetch_rest, s_history, s_predict, s_sample, s_done);
    signal state            : states;
    signal current          : unsigned(4 downto 0);
    -- A new request came for the voice being decoded.
    signal replaced         : std_logic;
    signal block_addr       : u16;
    signal block_half       : std_logic;
    signal block_first      : std_logic;
    signal data             : unsigned(127 downto 0);
    signal shift            : integer range 0 to 12;
    signal filter           : integer range 0 to 7;
    signal entry            : unsigned(4 downto 0);
    signal prediction       : signed(23 downto 0);

    alias old               : signed(15 downto 0) is history(15 downto 0);
    alias older             : signed(15 downto 0) is history(31 downto 16);
begin
    ready <= done(to_integer(voice));
    flags <= block_flags(to_integer(voice));

    process(clk)
    begin
        if rising_edge(clk) then
            if request = '1' then
                requests(to_integer(voice)) <= address & half & first;
            end if;
            if state = s_done then
                histories(to_integer(current)) <= history;
                block_flags(to_integer(current)) <= data(10 downto 8);
            end if;
        end if;
    end process;

    process(clk)
        variable shift_code : integer range 0 to 15;
        variable s          : signed(23 downto 0);
    begin
        if rising_edge(clk) then
            sample_we <= '0';
            sample_addr <= current & block_half & entry;
            case state is
                when s_scan =>
                    replaced <= '0';
                    (block_addr, block_half, block_first) <= requests(to_integer(current));
                    entry <= (others => '0');
                    if waiting(to_integer(current)) = '1' then
                        mem_req <= '1';
                        mem_line <= requests(to_integer(current))(17 downto 3);
                        state <= s_fetch;
                    elsif current = 23 then
                        current <= (others => '0');
                    else
                        current <= current + 1;
                    end if;
                when s_fetch =>
                    history <= histories(to_integer(current));
                    if block_first = '1' then
                        history <= (others => '0');
                    end if;
                    if mem_done = '1' then
                        mem_req <= '0';
                        data <= mem_reply;
                        if block_addr(0) = '0' then
                            state <= s_history;
                        else
                            data(63 downto 0) <= mem_reply(127 downto 64);
                            state <= s_fetch_next;
                        end if;
                    end if;
                when s_fetch_next =>
                    mem_req <= '1';
                    mem_line <= block_addr(15 downto 1) + 1;
                    state <= s_fetch_rest;
                when s_fetch_rest =>
                    if mem_done = '1' then
                        mem_req <= '0';
                        data(127 downto 64) <= mem_reply(63 downto 0);
                        state <= s_history;
                    end if;
                when s_history =>
                    shift_code := to_integer(data(3 downto 0));
                    if shift_code > 12 then
                        shift_code := 9;
                    end if;
                    shift <= shift_code;
                    filter <= to_integer(data(6 downto 4));
                    -- Three writes bring the history back to where it was.
                    sample_we <= '1';
                    sample <= history(47 downto 32);
                    history <= history(31 downto 0) & history(47 downto 32);
                    entry <= entry + 1;
                    if entry = 2 then
                        state <= s_predict;
                    end if;
                when s_predict =>
                    prediction <= resize(old * to_signed(POS(filter), 8), 24) +
                                  resize(older * to_signed(NEG(filter), 8), 24);
                    state <= s_sample;
                when s_sample =>
                    s := resize(shift_right(signed(unsigned'(data(19 downto 16) & x"000")), shift), 24) +
                         shift_right(prediction + 32, 6);
                    data(127 downto 16) <= x"0" & data(127 downto 20);
                    sample_we <= '1';
                    sample <= clamp16(s);
                    history <= history(31 downto 0) & clamp16(s);
                    entry <= entry + 1;
                    if entry = 30 then
                        state <= s_done;
                    else
                        state <= s_predict;
                    end if;
                when s_done =>
                    if replaced = '0' then
                        waiting(to_integer(current)) <= '0';
                        done(to_integer(current)) <= '1';
                    end if;
                    if current = 23 then
                        current <= (others => '0');
                    else
                        current <= current + 1;
                    end if;
                    state <= s_scan;
            end case;
            if request = '1' then
                waiting(to_integer(voice)) <= '1';
                done(to_integer(voice)) <= '0';
                if voice = current then
                    replaced <= '1';
                end if;
            end if;
            if reset = '1' then
                state <= s_scan;
                current <= (others => '0');
                waiting <= (others => '0');
                done <= (others => '0');
                mem_req <= '0';
            end if;
        end if;
    end process;
end architecture;
