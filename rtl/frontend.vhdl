library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The 16 KiB direct-mapped instruction cache and scratchpad read in parallel.
--
-- On a miss, forward the requested word and fill the 16-byte line in the
-- background. Software only flushes 4 KiB, so CPU and DMA stores invalidate
-- the affected word using per-word tags.
--
-- Up to four cached RAM stores can be outstanding. Three fit in the queue
-- and the newest stays in a, w and be. See cpu_bus.vhdl for ordering.
entity frontend is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        tick        : in std_logic;
        stop_cpu    : in std_logic;

        -- On step, the CPU consumes both results and issues the next
        -- requests using physical addresses.
        pc          : in unsigned(31 downto 0);
        da          : in unsigned(31 downto 0);
        dw          : in unsigned(31 downto 0);
        lanes       : in std_logic_vector(3 downto 0);
        rd          : in std_logic;
        cached      : in std_logic;
        isolated    : in std_logic;
        init        : out std_logic;
        step        : out std_logic;
        insn        : out unsigned(31 downto 0);
        load_data   : out unsigned(31 downto 0);

        -- Data request held until complete or queued.
        pending     : out std_logic;
        a           : out unsigned(31 downto 0);
        w           : out unsigned(31 downto 0);
        be          : out std_logic_vector(3 downto 0);
        complete    : in std_logic;
        response    : in unsigned(31 downto 0);

        -- On a miss, fetch_valid marks which words to cache from fetch_line.
        fetch       : out std_logic;
        fetch_addr  : out unsigned(21 downto 0);
        fetch_done  : in std_logic;
        fetch_data  : in unsigned(31 downto 0);
        fetch_line  : in unsigned(127 downto 0);
        fetch_valid : in std_logic_vector(3 downto 0);
        -- With fetch_early, only the first two words are ready at fetch_done.
        -- The third follows one clock later. For the fourth, use fabric.cpu_done
        -- as reply_done. SDRAM latency varies and reply may change next cycle.
        fetch_early : in std_logic;
        reply       : in unsigned(127 downto 0);
        reply_done  : in std_logic;

        -- RAM write acknowledgement. Posted stores also evict on issue.
        invalidate  : in std_logic;
        write_addr  : in unsigned(20 downto 0);

        -- The CPU can advance before this store completes.
        posted      : out std_logic;
        -- Oldest queued store.
        queue_done  : in std_logic;
        queued      : out std_logic;
        queue_addr  : out unsigned(20 downto 0);
        queue_data  : out unsigned(31 downto 0);
        queue_lanes : out std_logic_vector(3 downto 0)
    );
end entity;

architecture rtl of frontend is
    type code_array is array(0 to 4095) of unsigned(31 downto 0);
    type tag_array is array(0 to 4095) of unsigned(8 downto 0);
    type pad_array is array(0 to 255) of unsigned(7 downto 0);
    signal code             : code_array;
    signal tags             : tag_array;
    signal sweep            : unsigned(11 downto 0);
    signal tag              : unsigned(8 downto 0);
    signal instruction      : unsigned(31 downto 0);
    signal refill_data      : unsigned(31 downto 0);
    signal local_data       : unsigned(31 downto 0);
    signal external_data    : unsigned(31 downto 0);
    signal hit              : std_logic;
    signal filled           : std_logic;
    signal scratch          : std_logic;
    signal from_pad         : std_logic;
    signal invalidate_local : std_logic;
    signal tag_addr         : unsigned(11 downto 0);
    signal new_tag          : unsigned(8 downto 0);
    signal cold             : std_logic;
    signal local_addr       : unsigned(11 downto 0);
    -- The snoop tag is available one clock after the store.
    signal snoop            : std_logic;
    signal snoop_hit        : std_logic;
    signal same_line        : std_logic;
    signal snoop_addr       : unsigned(20 downto 2);
    signal evict_addr       : unsigned(20 downto 2);
    signal snoop_tag        : unsigned(8 downto 0);
    signal fill_words       : unsigned(127 downto 0);
    signal fill_valid       : std_logic_vector(3 downto 0);
    signal fill_line        : unsigned(21 downto 4);
    signal fill_word        : unsigned(1 downto 0);
    signal next_word        : unsigned(1 downto 0);
    signal fill_left        : unsigned(2 downto 0);
    signal arriving         : std_logic;
    signal copying          : std_logic;
    signal fill_source      : unsigned(127 downto 0);
    signal port_busy        : std_logic;
    signal put              : std_logic;
    signal put_data         : unsigned(31 downto 0);
    type stored is record
        addr    : unsigned(20 downto 0);
        data    : unsigned(31 downto 0);
        lanes   : std_logic_vector(3 downto 0);
    end record;
    type stores is array(0 to 2) of stored;
    signal queue            : stores;
    signal waiting          : unsigned(1 downto 0);
    signal a_cached         : std_logic;
    signal entered          : std_logic;
    signal stale            : std_logic;
begin
    posted <= '1' when pending = '1'
                   and a_cached = '1'
                   and be /= "0000"
                   and a(31 downto 23) = 0
                  else '0';
    queued <= '1' when waiting /= 0 else '0';
    queue_addr <= queue(0).addr;
    queue_data <= queue(0).data;
    queue_lanes <= queue(0).lanes;

    process(clk)
        variable n : unsigned(1 downto 0);
    begin
        if rising_edge(clk) then
            n := waiting;
            if queue_done = '1' then
                queue(0) <= queue(1);
                queue(1) <= queue(2);
                n := n-1;
            end if;
            if step = '1' and posted = '1' and complete = '0' then
                queue(to_integer(n)) <= (a(20 downto 0),w,be);
                n := n+1;
            end if;
            waiting <= n;
            if reset = '1' then
                waiting <= "00";
            end if;
        end if;
    end process;

    -- stale flags a tag read during a store. cold covers the eviction cycle.
    stale <= '1' when snoop = '1'
                  and fetch_addr(21) = '0'
                  and snoop_addr = fetch_addr(20 downto 2)
                 else '0';
    hit <= '1' when cold = '0'
                and stale = '0'
                and tag = ('1' & fetch_addr(21 downto 14))
               else '0';
    step <= tick and not (init or stop_cpu) and (hit or filled) and
            (not pending or (posted and not (waiting(1) and waiting(0))));

    -- Keep tag RAM off the bus mux's timing path.
    process(clk)
    begin
        if rising_edge(clk) then
            if init = '1' or reset = '1' or fetch_done = '1' then
                fetch <= '0';
            elsif (pending = '0' or posted = '1') and hit = '0' and filled = '0' then
                fetch <= '1';
            end if;
        end if;
    end process;

    insn <= refill_data when filled = '1' else instruction;
    scratch <= '1' when da(31 downto 10) = 16#7e000#
                    and cached = '1'
                    and isolated = '0'
                   else '0';
    load_data <= local_data when from_pad = '1' else external_data;

    -- DMA waits for posted stores, so both can share the snoop port.
    evict_addr <= a(20 downto 2) when entered = '1' and posted = '1' else
                  write_addr(20 downto 2);
    -- Treat the last refill line as a hit. snoop_tag misses concurrent fills.
    same_line <= '1' when ('0' & snoop_addr(20 downto 4)) = fill_line else '0';
    snoop_hit <= '1' when snoop = '1'
                      and (same_line = '1' or snoop_tag = ("10" & snoop_addr(20 downto 14)))
                     else '0';

    -- Evictions take priority on the shared write port.
    -- Fill from the next instruction and wrap to the missed word last.
    -- At fill_left = 2, wait for reply_done to copy the last word to arrive.
    port_busy <= init or snoop_hit or invalidate_local;
    next_word <= fetch_addr(3 downto 2)+1;
    copying <= '1' when fill_left /= 0
                    and port_busy = '0'
                    and not (fill_left = 2 and arriving = '1' and reply_done = '0')
                   else '0';
    put <= not port_busy and fetch_valid(to_integer(next_word)) when fetch_done = '1' else
           copying and fill_valid(to_integer(fill_word));
    fill_source <= reply when arriving = '1' else fill_words;
    put_data <= fetch_line(32*to_integer(next_word)+31 downto 32*to_integer(next_word)) when fetch_done = '1' else
                fill_source(32*to_integer(fill_word)+31 downto 32*to_integer(fill_word));
    new_tag <= (others => '0') when port_busy = '1' else
               '1' & fetch_addr(21 downto 14) when fetch_done = '1' else
               '1' & fill_line(21 downto 14);
    tag_addr <= sweep when init = '1' else
                snoop_addr(13 downto 2) when snoop_hit = '1' else
                local_addr when invalidate_local = '1' else
                fetch_addr(13 downto 4) & next_word when fetch_done = '1' else
                fill_line(13 downto 4) & fill_word;

    bytes : for i in 0 to 3 generate
        signal pad : pad_array;
    begin
        process(clk)
        begin
            if rising_edge(clk) then
                if step = '1' then
                    local_data(i*8+7 downto i*8) <= pad(to_integer(da(9 downto 2)));
                    if scratch = '1' and lanes(i) = '1' then
                        pad(to_integer(da(9 downto 2))) <= dw(i*8+7 downto i*8);
                    end if;
                end if;
            end if;
        end process;
    end generate;

    process(clk)
    begin
        if rising_edge(clk) then
            if step = '1' then
                tag <= tags(to_integer(pc(13 downto 2)));
                instruction <= code(to_integer(pc(13 downto 2)));
            end if;
            snoop_tag <= tags(to_integer(evict_addr(13 downto 2)));
            if port_busy = '1' or put = '1' then
                tags(to_integer(tag_addr)) <= new_tag;
            end if;
            if put = '1' then
                code(to_integer(tag_addr)) <= put_data;
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            snoop <= invalidate or (entered and posted);
            snoop_addr <= evict_addr;
            if arriving = '1' and reply_done = '1' then
                fill_words <= reply;
                arriving <= '0';
            end if;
            if fetch_done = '1' then
                fill_words <= fetch_line;
                fill_valid <= fetch_valid;
                fill_line <= fetch_addr(21 downto 4);
                arriving <= fetch_early;
                if port_busy = '1' then
                    fill_word <= next_word;
                    fill_left <= "100";
                else
                    fill_word <= next_word+1;
                    fill_left <= "011";
                end if;
            elsif snoop_hit = '1' then
                fill_left <= "000"; -- Discard potentially stale words.
            elsif copying = '1' then
                fill_word <= fill_word+1;
                fill_left <= fill_left-1;
            end if;
            if reset = '1' then
                snoop <= '0';
                fill_left <= "000";
                arriving <= '0';
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            invalidate_local <= '0';
            entered <= step and not reset;
            if reset = '1' or init = '1' then
                cold <= '1';
                init <= '1';
                sweep <= sweep+1;
                if reset = '1' then
                    sweep <= (others => '0');
                elsif sweep = 4095 then
                    init <= '0';
                end if;
                fetch_addr <= to_unsigned(16#380000#,22);
                pending <= '0';
                filled <= '0';
                from_pad <= '0';
                external_data <= (others => '0');
            elsif step = '1' then
                filled <= '0';
                pending <= '0';
                -- Force a miss on eviction. pc arrives too late to compare.
                cold <= snoop_hit;
                if pc(31 downto 19) = 16#3f8# then
                    fetch_addr <= "111" & pc(18 downto 0);
                else
                    fetch_addr <= '0' & pc(20 downto 0);
                end if;
                a <= da;
                w <= dw;
                be <= lanes;
                a_cached <= cached;
                from_pad <= scratch;
                if isolated = '1' then
                    external_data <= (others => '0');
                    local_addr <= da(13 downto 2);
                    if lanes /= "0000" then
                        invalidate_local <= '1';
                    end if;
                elsif scratch = '0' and (rd = '1' or lanes /= "0000") then
                    pending <= '1';
                end if;
            else
                if complete = '1' then
                    pending <= '0';
                    external_data <= response;
                end if;
                if stale = '1' then
                    cold <= '1';
                end if;
                if fetch_done = '1' then
                    filled <= '1';
                    refill_data <= fetch_data;
                end if;
            end if;
        end if;
    end process;
end architecture;
