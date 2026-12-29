library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The DMA controller at 1F801080h, without channel 5 (PIO).
--
-- The MDEC channels start a block only when the decoder can take or supply all
-- of it, up to its 64-word FIFOs. They give the bus back between blocks, so
-- that they interleave with each other and the CPU.
entity dma is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        -- One clock of access per CPU transfer.
        access_en   : in std_logic;
        wr          : in std_logic;
        addr        : in unsigned(6 downto 0);
        wd          : in unsigned(31 downto 0);
        rd          : out unsigned(31 downto 0);
        irq         : out std_logic;
        -- The CPU must stay off the bus, the GPU's queue and the MDEC.
        busy        : out std_logic;

        -- The memory. req is held until done
        req         : out std_logic;
        ma          : out unsigned(21 downto 0);
        we          : out std_logic_vector(3 downto 0);
        mw          : out unsigned(31 downto 0);
        done        : in std_logic;
        mr          : in unsigned(31 downto 0);
        line_words  : in unsigned(127 downto 0);
        line_valid  : in std_logic_vector(3 downto 0);
        line_early  : in std_logic;
        reply       : in unsigned(127 downto 0);

        -- GPU. gp_data also goes to the MDEC. gp_room promises space for
        -- several words, and gp_ready for one.
        gp_write    : out std_logic;
        gp_data     : out unsigned(31 downto 0);
        gp_ready    : in std_logic;
        gp_room     : in std_logic;
        gp_read     : out std_logic;
        gp_valid    : in std_logic;
        gp_result   : in unsigned(31 downto 0);

        -- Sound RAM is part of the memory. spu_next moves spu_addr on.
        spu_addr    : in unsigned(18 downto 0);
        spu_next    : out std_logic;

        cd_read     : out std_logic;
        cd_data     : in unsigned(31 downto 0);

        -- The space and the words in the MDEC's FIFOs.
        mdec_free   : in unsigned(6 downto 0);
        mdec_count  : in unsigned(6 downto 0);
        mdec_active : in std_logic;
        mdec_write  : out std_logic;
        mdec_read   : out std_logic;
        mdec_data   : in unsigned(31 downto 0)
    );
end entity;

architecture rtl of dma is
    subtype channel_t is natural range 0 to 6;
    constant ch_mdec_in     : channel_t := 0;
    constant ch_mdec_out    : channel_t := 1;
    constant ch_gpu         : channel_t := 2;
    constant ch_cd          : channel_t := 3;
    constant ch_spu         : channel_t := 4;
    constant ch_otc         : channel_t := 6;
    constant no_channel     : natural := 7;
    constant fifo_words     : natural := 64;

    -- Bits of the channel control register
    constant from_ram       : natural := 0;
    constant decrement      : natural := 1;
    constant sync_slice     : natural := 9;
    constant sync_list      : natural := 10;
    constant enabled        : natural := 24;
    constant trigger        : natural := 28;

    type base_array is array(channel_t) of unsigned(23 downto 0);
    type word_array is array(channel_t) of unsigned(31 downto 0);
    signal base             : base_array;
    signal blocks           : word_array;
    signal control          : word_array;
    signal dpcr             : unsigned(31 downto 0);
    signal dicr             : unsigned(30 downto 0);
    alias bus_error         : std_logic is dicr(15);
    alias irq_enable        : std_logic is dicr(23);
    alias irq_flags         : unsigned(6 downto 0) is dicr(30 downto 24);
    signal n                : natural range 0 to 7;

    type states is (idle, header, ram, gpu, spu, cd, mdec_in, mdec_out, advance, finish);
    signal state            : states;
    -- The transfer under way
    signal ch               : channel_t;
    signal list             : std_logic;
    signal slice            : std_logic;
    signal backwards        : std_logic;
    signal to_device        : std_logic;
    signal ptr              : unsigned(23 downto 0);
    signal link             : unsigned(23 downto 0);
    signal left             : unsigned(15 downto 0);
    signal buffer_word      : unsigned(31 downto 0);
    signal starting         : std_logic;
    -- The transfer moves on after a word: to the next one, the next block, the
    -- next list entry or the end. An empty list entry has no words left.
    signal moving           : std_logic;
    signal words            : unsigned(15 downto 0);
    signal entry            : unsigned(23 downto 0);
    signal entry_done       : std_logic;
    signal block_done       : std_logic;
    signal next_addr        : unsigned(23 downto 0);
    signal otc              : unsigned(31 downto 0);
    -- A linked-list or block GPU transfer that finds the command queue full
    -- gives the bus back to the CPU until the queue has room again, as the
    -- console lets the CPU run while DMA waits for a request between entries.
    signal paused           : std_logic;
    -- A word read while the command queue has plenty of room goes there the
    -- clock after, while the next one is being read.
    signal push             : std_logic;

    signal reader_on        : std_logic;
    signal reader_keep      : std_logic;
    signal reader_have      : std_logic;
    signal reader_word      : unsigned(31 downto 0);
    signal reader_waiting   : std_logic;
    signal reader_req       : std_logic;
    signal reader_addr      : unsigned(20 downto 2);
    signal more             : std_logic;
    signal follow           : std_logic;
    signal ahead            : std_logic;
    signal ahead_addr       : unsigned(20 downto 2);
    signal word_done        : std_logic;
    signal word_in          : unsigned(31 downto 0);

    signal mdec_in_ready    : std_logic;
    signal mdec_out_ready   : std_logic;
    signal pick             : natural range 0 to 7;

    -- How much of the FIFO a block needs. Longer blocks have to wait midway.
    function fifo_need(size : unsigned(15 downto 0)) return unsigned is
    begin
        if size = 0 or size > fifo_words then
            return to_unsigned(fifo_words,7);
        end if;
        return size(6 downto 0);
    end function;
begin
    n <= to_integer(addr(6 downto 4));
    irq <= bus_error or (irq_enable and or irq_flags);

    process(all)
    begin
        if n = 7 then
            case addr(3 downto 2) is
                when "00" => rd <= dpcr;
                when "01" => rd <= irq & dicr;
                when "10" => rd <= x"7ffac68b";
                when others => rd <= x"00fffff7";
            end case;
        else
            case addr(3 downto 2) is
                when "00" => rd <= x"00" & base(n);
                when "01" => rd <= blocks(n);
                when others => rd <= control(n);
            end case;
        end if;
    end process;

    busy <= '1' when (state /= idle and paused = '0') or push = '1' else '0';
    next_addr <= ptr-4 when backwards = '1' else ptr+4;
    otc <= x"00ffffff" when left = 1 else x"00" & next_addr;

    -- To the GPU, words come out of the reader. Its lines are only good while
    -- the CPU stands still. After a pause or between channels it starts afresh.
    reader_on <= '1' when ch = ch_gpu
                      and to_device = '1'
                      and (state = header or state = ram)
                     else '0';
    reader_keep <= '1' when ch = ch_gpu
                        and to_device = '1'
                        and state /= idle
                        and paused = '0'
                       else '0';
    -- The line after this one if the transfer goes on there, else the next
    -- list entry. Nothing is read that the transfer will not use.
    more <= '1' when state = ram
                 and backwards = '0'
                 and left > 4-to_integer(ptr(3 downto 2))
                else '0';
    follow <= '1' when state = ram
                   and list = '1'
                   and more = '0'
                   and link(23) = '0'
                  else '0';
    ahead <= more or follow;
    ahead_addr <= (ptr(20 downto 4)+1) & "00" when more = '1' else link(20 downto 2);
    reader : entity work.dma_reader
        port map (
            clk         => clk,
            reset       => reset,
            on_en       => reader_on,
            keep        => reader_keep,
            addr        => ptr(20 downto 2),
            have        => reader_have,
            word        => reader_word,
            ahead       => ahead,
            ahead_addr  => ahead_addr,
            waiting     => reader_waiting,
            req         => reader_req,
            req_addr    => reader_addr,
            done        => done,
            line_words  => line_words,
            line_valid  => line_valid,
            line_early  => line_early,
            reply       => reply
        );
    word_done <= reader_have when reader_on = '1' else done and not reader_req;
    word_in <= reader_word when reader_on = '1' else mr;

    req <= '1' when reader_req = '1'
                or (reader_on = '0' and (state = header or state = ram or state = spu))
               else '0';
    ma <= '0' & reader_addr & "00" when reader_req = '1' else
          "110" & spu_addr when state = spu else
          '0' & ptr(20 downto 2) & "00";
    -- The reader starts nothing in these states, but may still be waiting for a
    -- line. reader_req would say the same later in the clock, and we goes on to
    -- the cache's acknowledge.
    we <= "1111" when reader_waiting = '0'
                  and ((state = ram and to_device = '0') or (state = spu and to_device = '1'))
                 else "0000";
    mw <= otc when ch = ch_otc else buffer_word;

    gp_write <= '1' when push = '1' or (state = gpu and to_device = '1') else '0';
    gp_read <= '1' when state = gpu and to_device = '0' else '0';
    gp_data <= buffer_word;
    cd_read <= '1' when state = cd else '0';
    spu_next <= '1' when state = spu and word_done = '1' else '0';
    mdec_write <= '1' when state = mdec_in and mdec_free /= 0 else '0';
    mdec_read <= '1' when state = mdec_out and mdec_count /= 0 else '0';

    mdec_in_ready <= '1' when mdec_free >= fifo_need(blocks(ch_mdec_in)(15 downto 0)) else '0';
    mdec_out_ready <= '1' when mdec_count >= fifo_need(blocks(ch_mdec_out)(15 downto 0))
                            or (mdec_count /= 0 and mdec_active = '0')
                          else '0';

    -- The next channel to run: the lowest priority number wins, then the
    -- highest channel.
    process(all)
        variable best   : unsigned(2 downto 0);
        variable ready  : std_logic;
    begin
        pick <= no_channel;
        best := "111";
        for i in channel_t loop
            case i is
                when ch_mdec_in =>
                    ready := control(i)(from_ram) and mdec_in_ready;
                when ch_mdec_out =>
                    ready := not control(i)(from_ram) and mdec_out_ready;
                when ch_gpu =>
                    ready := not control(i)(sync_list) or not control(i)(from_ram) or gp_room;
                when ch_cd =>
                    ready := not control(i)(from_ram);
                when ch_spu | ch_otc =>
                    ready := '1';
                when others =>
                    ready := '0';
            end case;
            if ready = '1'
               and dpcr(4*i+3) = '1'
               and control(i)(enabled) = '1'
               and (control(i)(trigger) or control(i)(sync_list) or control(i)(sync_slice)) = '1'
               and dpcr(4*i+2 downto 4*i) <= best then
                best := dpcr(4*i+2 downto 4*i);
                pick <= i;
            end if;
        end loop;
    end process;

    starting <= '1' when state = idle and pick /= no_channel and access_en = '0' else '0';
    moving <= '1' when state = advance
                   or (state = header and word_done = '1' and word_in(31 downto 24) = 0)
                   or (state = ram and word_done = '1' and to_device = '1'
                       and ch = ch_gpu and gp_room = '1')
                  else '0';
    words <= x"0000" when state = header else left;
    entry <= word_in(23 downto 0) when state = header else link;
    entry_done <= '1' when moving = '1' and list = '1' and words <= 1 else '0';
    block_done <= '1' when moving = '1' and list = '0' and words = 1 else '0';

    -- Each channel has registers of its own. If they were arrays written with a
    -- variable index, synthesis would not find their clock enables, and would
    -- need over 1000 more LUTs.
    channels : for i in channel_t generate
        signal madr         : unsigned(23 downto 0);
        signal bcr          : unsigned(31 downto 0);
        signal chcr         : unsigned(31 downto 0);
    begin
        base(i) <= madr;
        blocks(i) <= bcr;
        control(i) <= chcr;

        process(clk)
        begin
            if rising_edge(clk) then
                if access_en = '1' and wr = '1' and n = i then
                    case addr(3 downto 2) is
                        when "00" =>
                            madr <= wd(23 downto 0);
                        when "01" =>
                            bcr <= wd;
                        when others =>
                            chcr <= wd;
                            if i = ch_otc then
                                chcr <= (wd and x"51000000") or x"00000002";
                            end if;
                    end case;
                end if;
                if starting = '1' and pick = i then
                    chcr(trigger) <= '0';
                end if;
                if state = finish and ch = i then
                    chcr(enabled) <= '0';
                end if;
                if entry_done = '1' and ch = i then
                    madr <= entry;
                end if;
                if block_done = '1' and slice = '1' and ch = i then
                    madr <= next_addr;
                    bcr(31 downto 16) <= bcr(31 downto 16)-1;
                end if;
                if reset = '1' then
                    madr <= (others => '0');
                    bcr <= (others => '0');
                    chcr <= (others => '0');
                    if i = ch_otc then
                        chcr <= x"00000002";
                    end if;
                end if;
            end if;
        end process;
    end generate;

    process(clk)
    begin
        if rising_edge(clk) then
            push <= '0';
            if access_en = '1' and wr = '1' and n = 7 then
                case addr(3 downto 2) is
                    when "00" =>
                        dpcr <= wd;
                    when "01" =>
                        -- Writing a one to a flag clears it.
                        dicr <= (irq_flags and not wd(30 downto 24)) & wd(23 downto 15)
                                & x"00" & wd(6 downto 0);
                    when others =>
                        null;
                end case;
            end if;

            case state is
                when idle =>
                    if starting = '1' then
                        ch <= pick;
                        ptr <= base(pick)(23 downto 2) & "00";
                        left <= blocks(pick)(15 downto 0);
                        list <= control(pick)(sync_list);
                        slice <= control(pick)(sync_slice);
                        backwards <= control(pick)(decrement);
                        to_device <= control(pick)(from_ram);
                        if control(pick)(sync_list) = '1' then
                            state <= header;
                        elsif control(pick)(from_ram) = '1' or pick = ch_otc then
                            state <= ram;
                        else
                            case pick is
                                when ch_mdec_out => state <= mdec_out;
                                when ch_gpu => state <= gpu;
                                when ch_cd => state <= cd;
                                when others => state <= spu;
                            end case;
                        end if;
                    end if;
                when header =>
                    if word_done = '1' then
                        link <= word_in(23 downto 0);
                        left <= x"00" & word_in(31 downto 24);
                        ptr <= ptr+4;
                        state <= ram;
                    end if;
                when ram =>
                    if word_done = '1' then
                        buffer_word <= word_in;
                        if to_device = '0' then
                            state <= advance;
                        elsif ch = ch_gpu and gp_room = '1' then
                            push <= '1';
                        else
                            case ch is
                                when ch_mdec_in => state <= mdec_in;
                                when ch_gpu => state <= gpu;
                                when others => state <= spu;
                            end case;
                        end if;
                    end if;
                when mdec_in =>
                    if mdec_free /= 0 then
                        state <= advance;
                    end if;
                when mdec_out =>
                    if mdec_count /= 0 then
                        buffer_word <= mdec_data;
                        state <= ram;
                    end if;
                when cd =>
                    buffer_word <= cd_data;
                    state <= ram;
                when gpu =>
                    -- The word goes to the queue the clock it has room, paused or
                    -- not. The transfer then takes the bus back as a new one would.
                    if to_device = '1' and gp_ready = '0' then
                        paused <= list or slice;
                    elsif to_device = '1' or gp_valid = '1' then
                        paused <= '0';
                        buffer_word <= gp_result;
                        if to_device = '1' then
                            state <= advance;
                        else
                            state <= ram;
                        end if;
                    end if;
                when spu =>
                    if word_done = '1' then
                        buffer_word <= mr;
                        if to_device = '1' then
                            state <= advance;
                        else
                            state <= ram;
                        end if;
                    end if;
                when advance =>
                    null;
                when finish =>
                    if irq_enable = '1' and dicr(16+ch) = '1' then
                        dicr(24+ch) <= '1';
                    end if;
                    state <= idle;
            end case;

            if moving = '1' then
                ptr <= next_addr;
                left <= words-1;
                if to_device = '1' or ch = ch_otc then
                    state <= ram;
                else
                    case ch is
                        when ch_mdec_out => state <= mdec_out;
                        when ch_gpu => state <= gpu;
                        when ch_cd => state <= cd;
                        when others => state <= spu;
                    end case;
                end if;
                if entry_done = '1' then
                    ptr <= entry;
                    if entry(23) = '1' then
                        state <= finish;
                        if entry /= x"ffffff" then
                            bus_error <= '1';
                        end if;
                    -- Between entries the GPU list gives way, as on the console,
                    -- when the queue is short of room or another channel is
                    -- waiting. MADR holds the next entry, so it resumes there.
                    elsif ch = ch_gpu and (gp_room = '0' or (pick /= no_channel and pick /= ch_gpu)) then
                        state <= idle;
                    else
                        state <= header;
                    end if;
                end if;
                if block_done = '1' then
                    left <= blocks(ch)(15 downto 0);
                    if slice = '0' or blocks(ch)(31 downto 16) = 1 then
                        state <= finish;
                    -- MDEC channels wait for the next request between blocks.
                    elsif ch = ch_mdec_in or ch = ch_mdec_out then
                        state <= idle;
                    end if;
                end if;
            end if;

            if reset = '1' then
                dpcr <= x"07654321";
                dicr <= (others => '0');
                state <= idle;
                paused <= '0';
                push <= '0';
            end if;
        end if;
    end process;
end architecture;
