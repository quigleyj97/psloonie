library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The CD-ROM controller at 1F801800h, with a disc of one Mode 2 track.
--
-- There is one outstanding sector request. A seek or pause can cancel its
-- delivery, but the transport must still finish it. Real-time XA-ADPCM sectors
-- go to the audio decoder instead of the host when Setmode enables that.
entity cdrom is
    port (
        clk             : in std_logic;
        reset           : in std_logic;
        tick            : in std_logic;
        sample_tick     : in std_logic;
        -- A disc is in the drive and the lid is closed.
        present         : in std_logic;

        -- One clock of access_en per CPU transfer, never while deliver is set.
        access_en       : in std_logic;
        wr              : in std_logic;
        addr            : in unsigned(1 downto 0);
        wd              : in unsigned(7 downto 0);
        rd              : out unsigned(7 downto 0);
        irq             : out std_logic;
        deliver         : out std_logic;

        -- The transport. request holds until sector_done, for the sector at
        -- the BCD minute, second and frame in msf. A sector is 585 words, from
        -- the header after the sync pattern. The last one may come with
        -- sector_done.
        request         : out std_logic;
        msf             : out unsigned(23 downto 0);
        sector_index    : in unsigned(9 downto 0);
        sector_word     : in unsigned(31 downto 0);
        sector_write    : in std_logic;
        sector_done     : in std_logic;
        -- Real-time audio sectors do not reach the host, so the transport may
        -- send just their header. They only play if they are whole.
        filter_xa       : out std_logic;
        -- Emulated time must stop, because the transport is late.
        host_wait       : out std_logic;

        -- dma_data is valid two clocks after dma_read.
        dma_data        : out unsigned(31 downto 0);
        dma_read        : in std_logic;

        cd_l            : out signed(15 downto 0);
        cd_r            : out signed(15 downto 0)
    );
end entity;

architecture rtl of cdrom is
    subtype byte is unsigned(7 downto 0);
    type byte_array is array(natural range <>) of byte;

    constant cmd_setloc     : byte := x"02";
    constant cmd_readn      : byte := x"06";
    constant cmd_motor_on   : byte := x"07";
    constant cmd_stop       : byte := x"08";
    constant cmd_pause      : byte := x"09";
    constant cmd_init       : byte := x"0a";
    constant cmd_mute       : byte := x"0b";
    constant cmd_demute     : byte := x"0c";
    constant cmd_setfilter  : byte := x"0d";
    constant cmd_setmode    : byte := x"0e";
    constant cmd_getparam   : byte := x"0f";
    constant cmd_getlocl    : byte := x"10";
    constant cmd_getlocp    : byte := x"11";
    constant cmd_setsession : byte := x"12";
    constant cmd_gettn      : byte := x"13";
    constant cmd_gettd      : byte := x"14";
    constant cmd_seekl      : byte := x"15";
    constant cmd_seekp      : byte := x"16";
    constant cmd_test       : byte := x"19";
    constant cmd_getid      : byte := x"1a";
    constant cmd_reads      : byte := x"1b";
    constant cmd_reset      : byte := x"1c";
    constant cmd_readtoc    : byte := x"1e";

    constant int_data_ready : unsigned(4 downto 0) := "00001";
    constant int_complete   : unsigned(4 downto 0) := "00010";
    constant int_ack        : unsigned(4 downto 0) := "00011";
    constant int_error      : unsigned(4 downto 0) := "00101";

    constant sector_ticks   : natural := 451584;
    constant response_ticks : natural := 12000;
    constant complete_ticks : natural := 30000;
    -- A quarter of a sector at double speed.
    constant max_late       : natural := sector_ticks/8-1;
    constant mode_default   : byte := x"20";
    constant disc_start     : unsigned(23 downto 0) := x"000200";
    constant volume_default : byte_array(0 to 3) := (x"80", x"00", x"80", x"00");

    function inc_bcd(b : byte) return byte is
    begin
        if b(3 downto 0) = 9 then
            return b+7;
        end if;
        return b+1;
    end function;

    function dec_bcd(b : byte) return byte is
    begin
        if b(3 downto 0) = 0 then
            return b-7;
        end if;
        return b-1;
    end function;

    function next_sector(p : unsigned(23 downto 0)) return unsigned is
    begin
        if p(7 downto 0) /= x"74" then
            return p(23 downto 8) & inc_bcd(p(7 downto 0));
        elsif p(15 downto 8) /= x"59" then
            return p(23 downto 16) & inc_bcd(p(15 downto 8)) & x"00";
        end if;
        return inc_bcd(p(23 downto 16)) & x"0000";
    end function;

    -- Track 1 starts at 00:02:00.
    function track_time(p : unsigned(23 downto 0)) return unsigned is
    begin
        if p(15 downto 8) >= x"02" then
            return p(23 downto 16) & dec_bcd(dec_bcd(p(15 downto 8))) & p(7 downto 0);
        elsif p(23 downto 16) /= 0 then
            return dec_bcd(p(23 downto 16)) & (p(15 downto 8) + x"58") & p(7 downto 0);
        end if;
        return x"000000";
    end function;

    function needs_disc(command : byte) return boolean is
    begin
        case command is
            when cmd_readn | cmd_reads | cmd_seekl | cmd_seekp | cmd_gettn | cmd_gettd | cmd_getid =>
                return true;
            when others =>
                return false;
        end case;
    end function;

    -- Responses start in the low byte, and with the minute.
    function minute_first(p : unsigned(23 downto 0)) return unsigned is
    begin
        return p(7 downto 0) & p(15 downto 8) & p(23 downto 16);
    end function;

    -- Host interface
    signal bank             : unsigned(1 downto 0);
    signal port_addr        : unsigned(3 downto 0);
    signal mask             : unsigned(4 downto 0);
    signal flags            : unsigned(4 downto 0);
    signal result           : unsigned(63 downto 0);
    signal remaining        : natural range 0 to 8;
    signal params           : byte_array(0 to 2);
    signal param_count      : natural range 0 to 3;

    -- Commands. delay counts down to the next response, but only once the
    -- host has taken the previous one.
    signal command          : byte;
    signal delay            : unsigned(14 downto 0);
    signal second           : std_logic;
    signal status           : byte;
    signal mode             : byte;
    alias mode_filter       : std_logic is mode(3);
    alias mode_whole        : std_logic is mode(5);
    alias mode_xa           : std_logic is mode(6);
    alias mode_double       : std_logic is mode(7);

    -- Drive
    signal reading          : std_logic;
    signal cancelled        : std_logic;
    -- A sector is ready, and full if all its words arrived.
    signal buffered         : std_logic;
    signal full             : std_logic;
    signal period           : unsigned(18 downto 0);
    signal full_period      : unsigned(18 downto 0);
    -- Ticks a ready sector waited for the host to take its interrupt. The next
    -- period is that much shorter, so that XA audio keeps the drive's sector
    -- rate on average.
    signal late             : unsigned(15 downto 0);
    signal target           : unsigned(23 downto 0);
    signal position         : unsigned(23 downto 0);
    -- Setloc only stores its position. The next read or seek goes there, so a
    -- sector of a read still running cannot overwrite it.
    signal locate           : unsigned(23 downto 0);
    signal located          : std_logic;
    signal header           : unsigned(63 downto 0);
    signal incoming         : unsigned(63 downto 0);
    alias incoming_file     : byte is incoming(39 downto 32);
    alias incoming_channel  : byte is incoming(47 downto 40);
    alias incoming_audio    : std_logic is incoming(50);
    alias incoming_realtime : std_logic is incoming(54);
    alias incoming_coding   : byte is incoming(63 downto 56);

    -- Sector buffer. The host reads slot while the other one fills.
    type sector_ram is array(0 to 2047) of unsigned(31 downto 0);
    signal sectors          : sector_ram;
    signal slot             : std_logic;
    signal available        : std_logic;
    signal offset           : unsigned(11 downto 0);
    signal limit            : unsigned(11 downto 0);
    signal data             : unsigned(31 downto 0);
    signal data_ready       : std_logic;

    -- XA audio
    signal filter_file      : byte;
    signal filter_channel   : byte;
    signal rt_audio         : std_logic;
    signal to_xa            : std_logic;
    signal xa_match         : std_logic;
    signal xa_start         : std_logic;
    signal xa_flush         : std_logic;
    signal xa_busy          : std_logic;
    signal xa_coding        : byte;
    signal xa_slot          : std_logic;
    signal xa_addr          : unsigned(9 downto 0);
    signal xa_word          : unsigned(31 downto 0);
    signal volume           : byte_array(0 to 3);
    signal volume_next      : byte_array(0 to 3);
    signal adp_mute         : std_logic;
    signal muted            : std_logic;
    signal silent           : std_logic;
begin
    port_addr <= bank & addr;
    irq <= or (mask and flags);
    status <= x"10" when present = '0' else
              x"22" when reading = '1' else
              x"02";
    data_ready <= '1' when offset < limit else '0';
    dma_data <= data;
    full_period <= to_unsigned(sector_ticks/2-1,19) when mode_double = '1' else
                   to_unsigned(sector_ticks-1,19);

    rt_audio <= incoming_realtime and incoming_audio;
    filter_xa <= mode_xa or mode_filter;
    to_xa <= filter_xa and rt_audio;
    xa_match <= '1' when mode_filter = '0'
                         or (incoming_file = filter_file and incoming_channel = filter_channel)
                    else '0';

    process(all)
    begin
        case addr is
            when "00" =>
                rd <= "00010" & '0' & bank;
                rd(7) <= or delay and not second;
                rd(6) <= data_ready;
                rd(5) <= '1' when remaining /= 0 else '0';
                rd(3) <= '1' when param_count = 0 else '0';
            when "01" =>
                rd <= result(7 downto 0);
            when "10" =>
                rd <= resize(shift_right(data,8*to_integer(offset(1 downto 0))),8);
            when others =>
                rd <= "111" & mask;
                if bank(0) = '1' then
                    rd <= "111" & flags;
                end if;
        end case;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if sector_write = '1' and request = '1' then
                sectors(to_integer(not slot & sector_index)) <= sector_word;
            end if;
            data <= sectors(to_integer(slot & offset(11 downto 2)));
            xa_word <= sectors(to_integer(xa_slot & xa_addr));
        end if;
    end process;

    process(clk)
        procedure respond(bytes : natural; response : unsigned) is
        begin
            result <= resize(response,64);
            remaining <= bytes;
        end procedure;
    begin
        if rising_edge(clk) then
            -- Clearing interrupts and reading responses come first, so that
            -- they cannot undo a response that arrives in the same clock.
            if access_en = '1' and wr = '1' and port_addr = 7 then
                flags <= flags and not wd(4 downto 0);
            end if;
            if access_en = '1' and wr = '0' and addr = 1 and remaining /= 0 then
                result <= shift_right(result,8);
                remaining <= remaining-1;
            end if;

            host_wait <= '0';
            if reading = '1' and period = 0 and request = '1' and cancelled = '0' and sector_done = '0' then
                host_wait <= '1';
            end if;
            if tick = '1' then
                if period /= 0 then
                    period <= period-1;
                elsif buffered = '1' and late /= max_late then
                    late <= late+1;
                end if;
            end if;

            -- The decoder reads its sector from the slot that would fill next.
            if reading = '1' and request = '0' and buffered = '0' and xa_busy = '0' then
                request <= '1';
                msf <= target;
                cancelled <= '0';
                full <= '0';
            end if;
            if request = '1' and sector_write = '1' then
                if sector_index = 0 then
                    incoming(31 downto 0) <= sector_word;
                end if;
                if sector_index = 1 then
                    incoming(63 downto 32) <= sector_word;
                end if;
                if sector_index = 584 then
                    full <= '1';
                end if;
            end if;
            if request = '1' and sector_done = '1' then
                request <= '0';
                buffered <= not cancelled;
            end if;

            -- Decide a clock early, while no access is changing the same
            -- registers. The bus then holds accesses back during deliver.
            deliver <= '0';
            if buffered = '1' and period = 0 and access_en = '0' and deliver = '0' then
                if to_xa = '1' or (flags = 0 and delay = 0) then
                    deliver <= '1';
                end if;
            end if;
            xa_start <= '0';
            xa_flush <= '0';
            if deliver = '1' then
                buffered <= '0';
                header <= incoming;
                position <= msf;
                target <= next_sector(msf);
                period <= full_period-late;
                late <= (others => '0');
                if mode_xa = '1' and rt_audio = '1' and xa_match = '1' and full = '1' then
                    xa_start <= '1';
                    xa_slot <= not slot;
                    xa_coding <= incoming_coding;
                end if;
                if to_xa = '0' then
                    slot <= not slot;
                    available <= '1';
                    limit <= (others => '0');
                    respond(1,status);
                    flags <= int_data_ready;
                end if;
            end if;
            if dma_read = '1' and data_ready = '1' then
                offset <= offset+4;
            end if;

            if tick = '1' and delay /= 0 and flags = 0 then
                delay <= delay-1;
                if delay = 1 then
                    second <= '0';
                    param_count <= 0;
                    respond(1,status);
                    flags <= int_ack;
                    if present = '0' and needs_disc(command) then
                        respond(2,x"8011");
                        flags <= int_error;
                    elsif second = '1' then
                        flags <= int_complete;
                        if command = cmd_getid then
                            respond(8,x"4145435300200002"); -- Licensed, "SCEA"
                        end if;
                    else
                        case command is
                            when cmd_setloc =>
                                locate <= params(0) & params(1) & params(2);
                                located <= '1';
                            when cmd_readn | cmd_reads =>
                                -- The first sector leaves the host time to
                                -- handle this response.
                                reading <= '1';
                                period <= full_period;
                                late <= (others => '0');
                            when cmd_motor_on | cmd_stop | cmd_pause | cmd_init | cmd_setsession |
                                 cmd_seekl | cmd_seekp | cmd_getid | cmd_readtoc =>
                                second <= '1';
                                delay <= to_unsigned(complete_ticks,15);
                                if command = cmd_init then
                                    mode <= mode_default;
                                end if;
                                if command = cmd_seekl or command = cmd_seekp then
                                    position <= target;
                                    if located = '1' then
                                        target <= locate;
                                        position <= locate;
                                    end if;
                                    located <= '0';
                                end if;
                            when cmd_mute =>
                                muted <= '1';
                            when cmd_demute =>
                                muted <= '0';
                            when cmd_setfilter =>
                                filter_file <= params(0);
                                filter_channel <= params(1);
                            when cmd_setmode =>
                                mode <= params(0);
                            when cmd_getparam =>
                                respond(5,filter_channel & filter_file & x"00" & mode & status);
                            when cmd_getlocl =>
                                respond(8,header);
                            when cmd_getlocp =>
                                respond(8,minute_first(position) & minute_first(track_time(position)) & x"0101");
                            when cmd_gettn =>
                                respond(3,x"0101" & status);
                            when cmd_gettd =>
                                respond(3,x"0200" & status);
                            when cmd_test =>
                                case params(0) is
                                    when x"05" =>
                                        -- SCEx counters. Anti-modchip checks
                                        -- expect that no strings were read.
                                        respond(2,x"0000");
                                    when x"20" =>
                                        respond(4,x"c1160595"); -- 16 May 1995, vC1
                                    when x"22" =>
                                        respond(7,x"432f5520726f66"); -- "for U/C"
                                    when others =>
                                        null;
                                end case;
                            when others =>
                                null;
                        end case;
                    end if;
                end if;
            end if;

            if access_en = '1' and wr = '1' then
                if addr = 0 then
                    bank <= wd(1 downto 0);
                end if;
                case port_addr is
                    when x"1" =>
                        command <= wd;
                        delay <= to_unsigned(response_ticks,15);
                        second <= '0';
                        case wd is
                            when cmd_stop | cmd_pause | cmd_init | cmd_seekl | cmd_seekp | cmd_reset =>
                                reading <= '0';
                                buffered <= '0';
                                cancelled <= '1';
                                xa_flush <= '1';
                            when cmd_readn | cmd_reads =>
                                xa_flush <= '1';
                                -- Nothing more from the old position may be
                                -- delivered, even before the response.
                                if located = '1' then
                                    target <= locate;
                                    located <= '0';
                                    buffered <= '0';
                                    cancelled <= '1';
                                    period <= full_period;
                                    late <= (others => '0');
                                end if;
                            when others =>
                                null;
                        end case;
                    when x"2" =>
                        if param_count < 3 then
                            params(param_count) <= wd;
                            param_count <= param_count+1;
                        end if;
                    when x"3" =>
                        if wd(7) = '0' then
                            limit <= (others => '0');
                        elsif data_ready = '0' and available = '1' then
                            available <= '0';
                            if mode_whole = '1' then
                                offset <= to_unsigned(0,12);
                                limit <= to_unsigned(2340,12);
                            else
                                offset <= to_unsigned(12,12);
                                limit <= to_unsigned(12+2048,12);
                            end if;
                        end if;
                    when x"6" =>
                        mask <= wd(4 downto 0);
                    when x"7" =>
                        if wd(6) = '1' then
                            param_count <= 0;
                        end if;
                    when others =>
                        null;
                end case;
            elsif access_en = '1' and addr = 2 and data_ready = '1' then
                offset <= offset+1;
            end if;

            if reset = '1' then
                bank <= (others => '0');
                mask <= (others => '0');
                flags <= (others => '0');
                result <= (others => '0');
                remaining <= 0;
                param_count <= 0;
                delay <= (others => '0');
                second <= '0';
                mode <= mode_default;
                reading <= '0';
                request <= '0';
                cancelled <= '0';
                buffered <= '0';
                full <= '0';
                deliver <= '0';
                host_wait <= '0';
                period <= (others => '0');
                late <= (others => '0');
                target <= disc_start;
                position <= disc_start;
                located <= '0';
                slot <= '0';
                available <= '0';
                offset <= (others => '0');
                limit <= (others => '0');
                filter_file <= (others => '0');
                filter_channel <= (others => '0');
                muted <= '0';
            end if;
        end if;
    end process;

    -- New volumes apply together, once ADPCTL.5 is written.
    process(clk)
    begin
        if rising_edge(clk) then
            if access_en = '1' and wr = '1' then
                case port_addr is
                    when x"a" =>
                        volume_next(0) <= wd;
                    when x"b" =>
                        volume_next(1) <= wd;
                    when x"d" =>
                        volume_next(2) <= wd;
                    when x"e" =>
                        volume_next(3) <= wd;
                    when x"f" =>
                        adp_mute <= wd(0);
                        if wd(5) = '1' then
                            volume <= volume_next;
                        end if;
                    when others =>
                        null;
                end case;
            end if;
            if reset = '1' then
                volume <= volume_default;
                volume_next <= volume_default;
                adp_mute <= '0';
            end if;
        end if;
    end process;

    silent <= adp_mute or muted;
    audio : entity work.xa
        port map (
            clk         => clk,
            reset       => reset,
            sample_tick => sample_tick,
            start       => xa_start,
            flush       => xa_flush,
            coding      => xa_coding,
            busy        => xa_busy,
            rd_addr     => xa_addr,
            rd_data     => xa_word,
            mute        => silent,
            atv0        => volume(0),
            atv1        => volume(1),
            atv2        => volume(2),
            atv3        => volume(3),
            out_l       => cd_l,
            out_r       => cd_r
        );
end architecture;
