library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- 32 KiB cache with four parallel word banks. Stores can write any bytes
-- in a 16-byte line. Full-word stores allocate unless video is set.
-- Other stores update only cached words.
--
-- The write combiner can start a new line in the same clock it queues
-- the previous one. One line can wait behind the burst on the bus.
-- Read misses bypass queued writes unless one targets the same line.
entity line_cache is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        -- Constant: set on the VRAM cache. Its stores only update words that
        -- are already cached, so drawing does not evict textures, and its
        -- index is hashed (see slot). Otherwise full-word stores claim an entry.
        video       : in std_logic;

        -- A read must hold req and addr until ack.
        req         : in std_logic;
        addr        : in unsigned(21 downto 0);
        -- Any bit set is a store, so all must be zero without req. A store does
        -- not wait for req itself, which arrives too late in the clock.
        we          : in std_logic_vector(15 downto 0);
        wd          : in unsigned(127 downto 0);
        ack         : out std_logic;
        rd          : out unsigned(31 downto 0);

        -- The memory. taken ends a write, done ends a read.
        valid       : out std_logic;
        line        : out unsigned(17 downto 0);
        mask        : out std_logic_vector(15 downto 0);
        payload     : out unsigned(127 downto 0);
        taken       : in std_logic;
        done        : in std_logic;
        reply       : in unsigned(127 downto 0);
        idle        : out std_logic;

        -- On a read hit, line_valid marks each current word in line_words.
        -- All four bits are set on VRAM hits and refill acknowledgements,
        -- even when early arrives before the full line.
        line_words  : out unsigned(127 downto 0);
        line_valid  : out std_logic_vector(3 downto 0);

        -- Refills start at first_word and wrap within the line. Memory may
        -- assert early with two words in reply. The third must follow one
        -- clock later, with all four in reply by done.
        first_word  : out unsigned(1 downto 0);
        early       : in std_logic
    );
end entity;

architecture rtl of line_cache is
    subtype word is unsigned(31 downto 0);
    subtype tag is unsigned(7 downto 0);
    subtype index_t is unsigned(10 downto 0);
    type tag_ram is array(0 to 2047) of tag;
    type word_array is array(0 to 3) of word;
    type tag_array is array(0 to 3) of tag;
    signal words            : word_array;
    signal tags             : tag_array;
    signal block_id         : unsigned(17 downto 0);
    -- The address the tags and words were read with. A read holds its address,
    -- so this stands in for addr, which arrives too late in the clock.
    signal asked            : unsigned(21 downto 0);
    signal asked_id         : unsigned(17 downto 0);
    signal buffered         : unsigned(17 downto 0);
    signal slot             : index_t;
    signal refill_slot      : index_t;
    signal sweep            : index_t;
    signal bank             : integer range 0 to 3;
    signal asked_bank       : integer range 0 to 3;
    signal filling          : std_logic;
    signal init             : std_logic;
    signal reading          : std_logic;
    signal hit              : std_logic;
    signal put              : std_logic;
    signal full             : std_logic;
    signal dirty            : std_logic;
    signal flush            : std_logic;
    signal refill           : std_logic;
    signal miss             : std_logic;
    signal room             : std_logic;
    signal staged           : std_logic;
    signal load_miss        : std_logic;
    signal load_staged      : std_logic;
    signal load_flush       : std_logic;
    signal to_stage         : std_logic;
    signal stage_free       : std_logic;
    signal want             : std_logic;
    signal staged_line      : unsigned(17 downto 0);
    signal staged_mask      : std_logic_vector(15 downto 0);
    signal staged_payload   : unsigned(127 downto 0);
    signal age              : unsigned(3 downto 0);
    signal hits             : std_logic_vector(3 downto 0);
    signal enables          : std_logic_vector(15 downto 0);
    signal buffer_data      : unsigned(127 downto 0);
    -- A store reaches the arrays one clock after its acknowledge, once the
    -- tag read alongside it is known. forward covers a tag still in flight.
    signal late             : std_logic;
    signal store            : std_logic;
    signal late_claim       : std_logic_vector(3 downto 0);
    signal forward          : std_logic_vector(3 downto 0);
    signal late_hit         : std_logic_vector(3 downto 0);
    signal late_slot        : index_t;
    signal late_tag         : tag;
    signal forward_tag      : tag;
    signal late_we          : std_logic_vector(15 downto 0);
    signal late_wd          : unsigned(127 downto 0);
begin
    store <= '1' when we /= x"0000" else '0';
    block_id <= addr(21 downto 4);
    asked_id <= asked(21 downto 4);
    -- VRAM rows are 2 KiB apart, so with a plain index rows 16 apart would
    -- share an entry and evict each other. Fold the row's upper bits in.
    slot <= sweep when init = '1' else
            addr(14 downto 4) when video = '0' else
            addr(14 downto 11) & (addr(10 downto 7) xor addr(18 downto 15)) & addr(6 downto 4);
    -- The requester may have moved on, so a refill goes by the line on the bus.
    refill_slot <= line(10 downto 0) when video = '0' else
                   line(10 downto 7) & (line(6 downto 3) xor line(14 downto 11)) & line(2 downto 0);
    bank <= to_integer(addr(3 downto 2));
    asked_bank <= to_integer(asked(3 downto 2));
    hit <= hits(asked_bank);
    line_valid <= "1111" when early = '1' or refill = '1' else hits;
    dirty <= '1' when enables /= x"0000" else '0';
    full <= '1' when enables = x"ffff" else '0';
    refill <= done;
    miss <= reading and not hit;

    -- The bus register takes, in order of preference: a read miss that no
    -- queued write overlaps, the queued line, or the combiner's line.
    load_miss <= '1' when valid = '0'
                      and miss = '1'
                      and not (staged = '1' and staged_line = asked_id)
                      and not (dirty = '1' and buffered = asked_id)
                     else '0';
    load_staged <= not valid and staged and not load_miss;
    stage_free <= not staged or load_staged;
    -- The combiner's line leaves when it is full, old, overlaps a read miss
    -- or a store starts another line.
    want <= '1' when dirty = '1'
                 and (full = '1'
                      or age = 15
                      or (miss = '1' and asked_id = buffered)
                      or (store = '1' and block_id /= buffered))
                else '0';
    load_flush <= want and not valid and not staged and not load_miss;
    to_stage <= want and not load_flush and stage_free;
    flush <= load_flush or to_stage;
    -- A store to another line can start: the combiner is empty, or its line has
    -- somewhere to go. This is flush without the read misses, which cannot come
    -- with a store and would put the tags on the acknowledge's path.
    room <= not dirty or not staged or not valid;
    -- After an early word nothing else starts until the line is stored:
    -- its tags are not there yet, and the refill would undo a store to it.
    put <= '1' when store = '1'
                and init = '0'
                and filling = '0'
                and (room = '1' or block_id = buffered)
               else '0';
    idle <= not (dirty or valid or staged or reading or init or late);
    ack <= put or (reading and hit) or early or (refill and not filling);
    rd <= reply(32*bank+31 downto 32*bank) when early = '1' or refill = '1' else
          words(asked_bank);
    line_words <= reply when early = '1' or refill = '1' else
                  words(3) & words(2) & words(1) & words(0);

    banks : for i in 0 to 3 generate
        signal meta         : tag_ram;
        signal update_word  : std_logic;
        signal update_tag   : std_logic;
        signal new_tag      : tag;
        signal new_data     : word;
        signal lanes        : std_logic_vector(3 downto 0);
        signal wslot        : index_t;
    begin
        hits(i) <= '1' when tags(i) = ('1' & asked(21 downto 15)) else '0';
        late_hit(i) <= '1' when late_claim(i) = '1'
                             or (forward(i) = '1' and forward_tag = late_tag)
                             or (forward(i) = '0' and tags(i) = late_tag)
                           else '0';
        new_data <= reply(i*32+31 downto i*32) when refill = '1' else
                    late_wd(i*32+31 downto i*32);
        update_word <= refill or (late and late_hit(i));
        update_tag <= init or refill or (late and late_claim(i));
        lanes <= "1111" when refill = '1' else late_we(i*4+3 downto i*4);
        wslot <= late_slot when late = '1' else
                 refill_slot when refill = '1' else
                 slot;
        new_tag <= x"00" when init = '1' else
                   late_tag when late = '1' else
                   '1' & line(17 downto 11);

        process(clk)
        begin
            if rising_edge(clk) then
                tags(i) <= meta(to_integer(slot));
                if update_tag = '1' then
                    meta(to_integer(wslot)) <= new_tag;
                end if;
            end if;
        end process;

        lane : for b in 0 to 3 generate
            type byte_ram is array(0 to 2047) of unsigned(7 downto 0);
            signal data : byte_ram;
        begin
            process(clk)
            begin
                if rising_edge(clk) then
                    words(i)(b*8+7 downto b*8) <= data(to_integer(slot));
                    if update_word = '1' and lanes(b) = '1' then
                        data(to_integer(wslot)) <= new_data(b*8+7 downto b*8);
                    end if;
                end if;
            end process;
        end generate;
    end generate;

    process(clk)
    begin
        if rising_edge(clk) then
            assert reset = '1' or req = '1' or store = '0' report "store without a request" severity failure;
            if init = '1' then
                sweep <= sweep+1;
                if sweep = 2047 then
                    init <= '0';
                end if;
            end if;
            reading <= req and not ack and not init and not late and not filling;
            filling <= (filling or early) and not done;
            asked <= addr;
            late <= put;
            late_slot <= slot;
            late_tag <= '1' & addr(21 downto 15);
            late_we <= we;
            late_wd <= wd;
            forward_tag <= late_tag;
            for i in 0 to 3 loop
                late_claim(i) <= '0';
                forward(i) <= '0';
                if video = '0' and we(i*4+3 downto i*4) = "1111" then
                    late_claim(i) <= '1';
                end if;
                if late = '1' and late_claim(i) = '1' and late_slot = slot then
                    forward(i) <= '1';
                end if;
            end loop;
            if store = '1' then
                reading <= '0';
            end if;
            if taken = '1' or done = '1' then
                valid <= '0';
            end if;
            if age /= 15 then
                age <= age+1;
            end if;
            if load_miss = '1' then
                valid <= '1';
                line <= asked_id;
                mask <= x"0000";
                first_word <= asked(3 downto 2);
            elsif load_staged = '1' then
                valid <= '1';
                line <= staged_line;
                mask <= staged_mask;
                payload <= staged_payload;
                first_word <= "00";
                staged <= '0';
            elsif load_flush = '1' then
                valid <= '1';
                line <= buffered;
                mask <= enables;
                payload <= buffer_data;
                first_word <= "00";
            end if;
            if to_stage = '1' then
                staged <= '1';
                staged_line <= buffered;
                staged_mask <= enables;
                staged_payload <= buffer_data;
            end if;
            if flush = '1' then
                enables <= x"0000";
            end if;
            if put = '1' then
                age <= (others => '0');
                buffered <= block_id;
                for i in 0 to 15 loop
                    if we(i) = '1' then
                        enables(i) <= '1';
                        buffer_data(i*8+7 downto i*8) <= wd(i*8+7 downto i*8);
                    end if;
                end loop;
            end if;
            if reset = '1' then
                init <= '1';
                sweep <= (others => '0');
                valid <= '0';
                staged <= '0';
                filling <= '0';
                enables <= x"0000";
                reading <= '0';
                age <= (others => '0');
                late <= '0';
                forward <= "0000";
            end if;
        end if;
    end process;
end architecture;
