library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- A memory card in slot 1: 1024 frames of 128 bytes, stored as a raw image in
-- 512-byte blocks outside.
--
-- One block is buffered here. A frame that the console writes waits in a
-- staging area until its checksum is known, then goes into its block, and the
-- block is stored at once.
--
-- The store can be slow. A read holds back the /ACK of its seventh byte, as
-- Sony cards do for about 31000 cycles. A write holds back the /ACK before its
-- data until the store is idle. When that takes too long for software,
-- host_wait stops the console's time instead.
entity memcard is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        tick        : in std_logic;
        host_wait   : out std_logic;

        -- The controller port. card_send marks a byte sent in card_tx. For that
        -- byte, the card then says whether it drives card_reply, whether it
        -- will pull /ACK low, and whether it is not ready to do so yet.
        card_select : in std_logic;
        card_send   : in std_logic;
        card_tx     : in unsigned(7 downto 0);
        card_speaks : out std_logic;
        card_reply  : out unsigned(7 downto 0);
        card_answer : out std_logic;
        card_hold   : out std_logic;

        -- The block store. mc_request holds until mc_done. A read fills the
        -- buffer from mc_wd with mc_we. A write takes mc_rd a clock after
        -- mc_index.
        mc_present  : in std_logic;
        mc_request  : out std_logic;
        mc_write    : out std_logic;
        mc_block    : out unsigned(7 downto 0);
        mc_index    : in unsigned(8 downto 0);
        mc_we       : in std_logic;
        mc_wd       : in unsigned(7 downto 0);
        mc_rd       : out unsigned(7 downto 0);
        mc_done     : in std_logic;
        mc_failed   : in std_logic
    );
end entity;

architecture rtl of memcard is
    subtype byte is unsigned(7 downto 0);

    constant card_address   : byte := x"81";
    constant letter_g       : byte := x"47";
    constant letter_n       : byte := x"4e";
    constant letter_r       : byte := x"52";
    constant letter_w       : byte := x"57";

    -- Ticks that software waits for /ACK.
    constant read_limit     : natural := 30000;
    constant write_limit    : natural := 1000;

    -- Where a frame's data starts, counting bytes from the card's address.
    constant read_data      : natural := 10;
    constant write_data     : natural := 6;
    constant frame_bytes    : natural := 128;

    signal sent             : std_logic;
    signal data             : byte;
    signal last             : byte;
    signal check            : byte;
    signal pos              : unsigned(7 downto 0);
    signal active           : std_logic;
    signal reading          : std_logic;
    signal writing          : std_logic;
    signal frame            : unsigned(9 downto 0);
    alias frame_block       : unsigned(7 downto 0) is frame(9 downto 2);
    -- There is no such frame.
    signal bad              : std_logic;
    signal good             : std_logic;
    -- Flags for the console: nothing was written since the card appeared, and
    -- the last write failed.
    signal fresh            : std_logic;
    signal write_error      : std_logic;

    type states is (s_idle, s_load, s_merge, s_store);
    signal state            : states;
    -- mc_block is in the buffer.
    signal loaded           : std_logic;
    signal load_failed      : std_logic;
    -- The staged frame has yet to be stored, at target.
    signal commit           : std_logic;
    signal target           : unsigned(9 downto 0);
    signal step             : unsigned(7 downto 0);
    signal merging          : std_logic;
    signal merge_to         : unsigned(6 downto 0);

    signal cached           : std_logic;
    signal read_hold        : std_logic;
    signal write_hold       : std_logic;
    signal waited           : unsigned(14 downto 0);

    -- The block, then the staged frame at 512.
    type buffer_ram is array(0 to 1023) of byte;
    signal memory           : buffer_ram;
    signal read_addr        : unsigned(9 downto 0);
    signal write_addr       : unsigned(9 downto 0);
    signal write_byte       : byte;
    signal write_en         : std_logic;
begin
    cached <= '1' when loaded = '1' and commit = '0' and mc_block = frame_block else '0';
    read_hold <= '1' when active = '1' and reading = '1' and pos = 7 and bad = '0' and cached = '0' else '0';
    -- The last frame may still be staged, or a read that the console abandoned
    -- may still be filling the buffer.
    write_hold <= '1' when active = '1' and writing = '1' and pos = write_data
                           and (commit = '1' or state /= s_idle)
                      else '0';
    card_hold <= read_hold or write_hold;

    process(all)
    begin
        write_en <= '0';
        write_addr <= "100" & resize(pos-write_data,7);
        write_byte <= data;
        if state = s_load then
            write_en <= mc_we;
            write_addr <= '0' & mc_index;
            write_byte <= mc_wd;
        elsif merging = '1' then
            write_en <= '1';
            write_addr <= '0' & target(1 downto 0) & merge_to;
            write_byte <= mc_rd;
        elsif sent = '1' and active = '1' and writing = '1' and card_hold = '0'
              and pos >= write_data and pos < write_data+frame_bytes then
            write_en <= '1';
        end if;

        case state is
            when s_store =>
                read_addr <= '0' & mc_index;
            when s_merge =>
                read_addr <= "100" & step(6 downto 0);
            when others =>
                read_addr <= '0' & frame(1 downto 0) & resize(pos-read_data,7);
        end case;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if write_en = '1' then
                memory(to_integer(write_addr)) <= write_byte;
            end if;
            mc_rd <= memory(to_integer(read_addr));
        end if;
    end process;

    process(clk)
        procedure finish is
        begin
            active <= '0';
            card_answer <= '0';
        end procedure;

        procedure load(block_number : unsigned(7 downto 0)) is
        begin
            state <= s_load;
            loaded <= '0';
            mc_block <= block_number;
            mc_request <= '1';
            mc_write <= '0';
        end procedure;
    begin
        if rising_edge(clk) then
            sent <= card_send and card_select;
            if card_send = '1' then
                data <= card_tx;
            end if;

            if sent = '1' then
                if pos /= 255 then
                    pos <= pos+1;
                end if;
                last <= data;
                card_speaks <= active;
                card_reply <= last;
                card_answer <= active;
                if pos = 0 then
                    active <= '0';
                    card_answer <= '0';
                    if mc_present = '1' and data = card_address then
                        active <= '1';
                        card_answer <= '1';
                    end if;
                elsif card_hold = '1' then
                    -- The console did not wait for /ACK. Its data is not here yet,
                    -- or has nowhere to go.
                    card_speaks <= '0';
                    finish;
                elsif active = '1' then
                    case to_integer(pos) is
                        when 1 =>
                            card_reply <= "0000" & fresh & write_error & "00";
                            reading <= '1' when data = letter_r else '0';
                            writing <= '1' when data = letter_w else '0';
                            if data = letter_r or data = letter_w then
                                write_error <= '0';
                            else
                                finish;
                            end if;
                        when 2 =>
                            card_reply <= x"5a";
                        when 3 =>
                            card_reply <= x"5d";
                        when 4 =>
                            card_reply <= x"00";
                            frame(9 downto 8) <= data(1 downto 0);
                            bad <= or data(7 downto 2);
                            check <= data;
                        when 5 =>
                            frame(7 downto 0) <= data;
                            check <= check xor data;
                            load_failed <= '0';
                        when others =>
                            null;
                    end case;
                    if reading = '1' then
                        case to_integer(pos) is
                            when 0 to 5 =>
                                null;
                            when 6 =>
                                card_reply <= x"5c";
                            when 7 =>
                                card_reply <= x"5d";
                            when 8 =>
                                card_reply <= x"ff" when bad = '1' else resize(frame(9 downto 8),8);
                            when 9 =>
                                card_reply <= frame(7 downto 0);
                                if bad = '1' then
                                    card_reply <= x"ff";
                                    finish;
                                end if;
                            when read_data+frame_bytes =>
                                card_reply <= check;
                            when read_data+frame_bytes+1 =>
                                card_reply <= letter_g;
                                finish;
                            when others =>
                                card_reply <= mc_rd;
                                check <= check xor mc_rd;
                        end case;
                    elsif writing = '1' then
                        case to_integer(pos) is
                            when 0 to 5 =>
                                null;
                            when write_data+frame_bytes =>
                                good <= '1' when data = check else '0';
                            when write_data+frame_bytes+1 =>
                                card_reply <= x"5c";
                            when write_data+frame_bytes+2 =>
                                card_reply <= x"5d";
                            when write_data+frame_bytes+3 =>
                                finish;
                                if bad = '1' then
                                    card_reply <= x"ff";
                                elsif good = '0' then
                                    card_reply <= letter_n;
                                else
                                    card_reply <= letter_g;
                                    commit <= '1';
                                    target <= frame;
                                    fresh <= '0';
                                end if;
                            when others =>
                                check <= check xor data;
                        end case;
                    end if;
                end if;
            end if;
            if card_select = '0' then
                pos <= (others => '0');
                card_speaks <= '0';
                finish;
            end if;

            merging <= '0';
            merge_to <= step(6 downto 0);
            case state is
                when s_idle =>
                    step <= (others => '0');
                    if commit = '1' then
                        if loaded = '1' and mc_block = target(9 downto 2) then
                            state <= s_merge;
                        else
                            load(target(9 downto 2));
                        end if;
                    elsif read_hold = '1' then
                        if load_failed = '1' then
                            finish;
                        else
                            load(frame_block);
                        end if;
                    end if;
                when s_load =>
                    if mc_done = '1' then
                        state <= s_idle;
                        mc_request <= '0';
                        loaded <= not mc_failed;
                        if mc_failed = '1' then
                            load_failed <= '1';
                            if commit = '1' then
                                commit <= '0';
                                write_error <= '1';
                            end if;
                        end if;
                    end if;
                when s_merge =>
                    -- Each byte is written a clock after it is read.
                    merging <= '1' when step < frame_bytes else '0';
                    step <= step+1;
                    if step = frame_bytes+1 then
                        state <= s_store;
                        mc_request <= '1';
                        mc_write <= '1';
                    end if;
                when s_store =>
                    if mc_done = '1' then
                        state <= s_idle;
                        mc_request <= '0';
                        commit <= '0';
                        if mc_failed = '1' then
                            -- What the card holds now is not known.
                            loaded <= '0';
                            write_error <= '1';
                        end if;
                    end if;
            end case;

            if reset = '1' then
                sent <= '0';
                pos <= (others => '0');
                active <= '0';
                card_speaks <= '0';
                card_answer <= '0';
                fresh <= '1';
                write_error <= '0';
                state <= s_idle;
                merging <= '0';
                loaded <= '0';
                load_failed <= '0';
                commit <= '0';
                mc_request <= '0';
                mc_write <= '0';
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if card_hold = '0' then
                waited <= (others => '0');
            elsif tick = '1' and host_wait = '0' then
                waited <= waited+1;
            end if;
            host_wait <= '0';
            if (read_hold = '1' and waited >= read_limit) or (write_hold = '1' and waited >= write_limit) then
                host_wait <= '1';
            end if;
            if reset = '1' then
                waited <= (others => '0');
                host_wait <= '0';
            end if;
        end if;
    end process;
end architecture;
