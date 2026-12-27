library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Serves CD sectors, and a memory card's blocks, from a microSD card in SPI
-- mode.
--
-- The disc is a raw MODE2/2352 image and the memory card a raw 128 KiB one,
-- each stored contiguously. The host says where with "PSSD" and the block
-- number of the disc, or "PSSM" and the block numbers of the disc and the
-- memory card, least significant byte first.
--
-- On the ULX3S the ESP32 shares the card's pins, so the top level must hold it
-- in reset.
entity sd_disc is
    port (
        clk             : in std_logic;
        reset           : in std_logic;

        -- Bytes from the host.
        rx_valid        : in std_logic;
        rx_byte         : in unsigned(7 downto 0);
        -- The host has yet to say where the images are.
        waiting         : out std_logic;
        -- The microSD card has started up.
        ready           : out std_logic;
        -- Some sector's header was not at the time requested, so this is not a
        -- disc image, or not all of it.
        mismatch        : out std_logic;

        -- Sectors for the CD controller. request holds until sector_done, and
        -- a sector is retried until it succeeds.
        request         : in std_logic;
        msf             : in unsigned(23 downto 0);
        sector_index    : out unsigned(9 downto 0);
        sector_word     : out unsigned(31 downto 0);
        sector_write    : out std_logic;
        sector_done     : out std_logic;

        -- 512-byte blocks for the memory card. mc_present stays low unless the
        -- image starts like a formatted card, so that a stale block number
        -- cannot make a save overwrite something else. mc_request holds until
        -- mc_done, with mc_failed after eight attempts. A read delivers mc_wd
        -- with mc_we, and a write takes mc_rd a clock after mc_index.
        mc_present      : out std_logic;
        mc_request      : in std_logic;
        mc_write        : in std_logic;
        mc_block        : in unsigned(7 downto 0);
        mc_index        : out unsigned(8 downto 0);
        mc_we           : out std_logic;
        mc_wd           : out unsigned(7 downto 0);
        mc_rd           : in unsigned(7 downto 0);
        mc_done         : out std_logic;
        mc_failed       : out std_logic;

        sclk            : out std_logic;
        mosi            : out std_logic;
        miso            : in std_logic;
        cs_n            : out std_logic
    );
end entity;

architecture rtl of sd_disc is
    subtype byte is unsigned(7 downto 0);

    -- With a 35 MHz clock, 398 kHz to start up and then 8.75 MHz.
    constant half_slow      : byte := to_unsigned(43,8);
    constant half_fast      : byte := to_unsigned(1,8);

    constant letter_c       : byte := x"43";
    constant letter_d       : byte := x"44";
    constant letter_m       : byte := x"4d";
    constant letter_p       : byte := x"50";
    constant letter_s       : byte := x"53";

    constant token_data     : byte := x"fe";
    -- The raw image has 2352 bytes per sector. The 12 sync bytes are skipped.
    constant sector_bytes   : natural := 2340;

    -- Limits in bytes, at eight SCLK periods each.
    constant wake_bytes     : natural := 10;
    constant response_bytes : natural := 64;
    constant sector_wait    : natural := 16#0ffff#;
    constant block_wait     : natural := 16#3ffff#;
    -- About a second, as long as the slowest write.
    constant write_wait     : natural := 16#fffff#;

    -- States after a command are entered with its response in r1.
    type states is (s_locate, s_wake, s_command, s_stuff, s_response,
                    s_after_reset, s_after_if_cond, s_if_cond, s_after_app, s_after_op_cond,
                    s_after_ocr, s_ocr, s_ready,
                    s_seconds, s_frames, s_lba, s_address, s_open, s_opened, s_token, s_data,
                    s_stopped, s_busy,
                    s_mc_open, s_mc_opened, s_mc_token, s_mc_read,
                    s_mc_write, s_mc_accept, s_mc_busy, s_mc_status);
    signal state            : states;
    signal after_response   : states;

    -- Byte engine
    signal half             : byte;
    signal start            : std_logic;
    signal issued           : std_logic;
    signal tx               : byte;
    signal rx               : byte;
    signal busy             : std_logic;
    signal done             : std_logic;

    -- Commands
    signal command          : unsigned(55 downto 0);
    signal command_left     : natural range 0 to 7;
    signal r1               : byte;
    -- Bytes until giving up.
    signal poll             : unsigned(19 downto 0);

    -- Start-up
    signal matched          : natural range 0 to 12;
    signal with_card        : std_logic;
    signal disc_start       : unsigned(31 downto 0);
    signal mc_start         : unsigned(31 downto 0);
    signal waking           : std_logic;
    signal idle             : unsigned(4 downto 0);
    signal tries            : unsigned(13 downto 0);
    signal version2         : std_logic;
    -- The card counts blocks instead of bytes.
    signal block_addresses  : std_logic;

    signal block_number     : unsigned(31 downto 0);
    signal block_address    : unsigned(31 downto 0);
    signal bytes            : unsigned(9 downto 0);

    -- Sectors
    signal minutes          : unsigned(6 downto 0);
    signal seconds          : unsigned(6 downto 0);
    signal frames           : unsigned(6 downto 0);
    signal total_seconds    : unsigned(12 downto 0);
    signal lba              : unsigned(19 downto 0);
    signal offset           : unsigned(31 downto 0);
    signal skip             : unsigned(8 downto 0);
    signal got              : unsigned(11 downto 0);
    signal previous         : unsigned(23 downto 0);
    signal complete         : std_logic;

    -- Memory card. The first block is checked before it appears.
    signal checked          : std_logic;
    signal formatted        : std_logic;
    signal storing          : std_logic;
    signal fetching         : std_logic;
    signal accepted         : std_logic;
    signal mc_tries         : unsigned(2 downto 0);

    function to_command(index : natural; argument : unsigned(31 downto 0) := x"00000000";
                        crc : byte := x"01") return unsigned is
    begin
        return x"ff" & "01" & to_unsigned(index,6) & argument & crc;
    end function;

    function from_bcd(b : byte) return unsigned is
    begin
        return resize(b(7 downto 4)*to_unsigned(10,4)+b(3 downto 0),7);
    end function;

    -- Byte n of a formatted memory card's first frame: "MC", zeros and the
    -- checksum.
    function signature(n : natural) return byte is
    begin
        case n is
            when 0 => return letter_m;
            when 1 => return letter_c;
            when 127 => return letter_m xor letter_c;
            when others => return x"00";
        end case;
    end function;
begin
    spi : entity work.sd_spi
        port map (
            clk     => clk,
            reset   => reset,
            half    => half,
            start   => start,
            tx      => tx,
            busy    => busy,
            done    => done,
            rx      => rx,
            sclk    => sclk,
            mosi    => mosi,
            miso    => miso
        );

    waiting <= '1' when state = s_locate else '0';
    block_address <= block_number when block_addresses = '1' else shift_left(block_number,9);
    mc_wd <= rx;
    -- In a read, bytes has moved past the one being delivered.
    mc_index <= bytes(8 downto 0) when storing = '1' else bytes(8 downto 0)-1;

    process(clk)
        variable match  : boolean;

        procedure exchange(b : byte := x"ff") is
        begin
            if issued = '0' and busy = '0' and start = '0' then
                tx <= b;
                start <= '1';
                issued <= '1';
            end if;
        end procedure;

        procedure send(c : unsigned(55 downto 0); next_state : states) is
        begin
            command <= c;
            command_left <= 7;
            after_response <= next_state;
            state <= s_command;
        end procedure;

        -- A card that was reading when the FPGA was reloaded is still sending
        -- data, which would bury the response to CMD0. So CMD12 comes first.
        procedure stop_and_reset is
        begin
            waking <= '1';
            send(to_command(12),s_stopped);
        end procedure;

        -- Deselect the card and start again from the beginning.
        procedure wake is
        begin
            state <= s_wake;
            poll <= to_unsigned(wake_bytes,20);
            cs_n <= '1';
            half <= half_slow;
        end procedure;

        procedure mc_finish(ok : boolean) is
        begin
            state <= s_ready;
            mc_tries <= mc_tries+1;
            if ok or mc_tries = 7 then
                mc_tries <= (others => '0');
                if checked = '1' then
                    mc_done <= '1';
                    mc_failed <= '0' when ok else '1';
                else
                    checked <= '1';
                    mc_present <= formatted when ok else '0';
                end if;
            end if;
        end procedure;
    begin
        if rising_edge(clk) then
            start <= '0';
            sector_write <= '0';
            sector_done <= '0';
            mc_we <= '0';
            mc_done <= '0';
            if done = '1' then
                issued <= '0';
                poll <= poll-1;
            end if;

            case state is
                when s_locate =>
                    if rx_valid = '1' then
                        match := true;
                        matched <= matched+1;
                        case matched is
                            when 0 =>
                                match := rx_byte = letter_p;
                            when 1 | 2 =>
                                match := rx_byte = letter_s;
                            when 3 =>
                                match := rx_byte = letter_d or rx_byte = letter_m;
                                with_card <= '1' when rx_byte = letter_m else '0';
                            when 4 to 7 =>
                                disc_start <= rx_byte & disc_start(31 downto 8);
                            when others =>
                                mc_start <= rx_byte & mc_start(31 downto 8);
                        end case;
                        if not match then
                            matched <= 1 when rx_byte = letter_p else 0;
                        end if;
                        if (matched = 7 and with_card = '0') or matched = 11 then
                            wake;
                        end if;
                    end if;

                when s_wake =>
                    exchange;
                    if done = '1' and poll = 1 then
                        cs_n <= '0';
                        tries <= (others => '0');
                        stop_and_reset;
                    end if;

                when s_command =>
                    exchange(command(55 downto 48));
                    if done = '1' then
                        command <= shift_left(command,8);
                        command_left <= command_left-1;
                        if command_left = 1 then
                            poll <= to_unsigned(response_bytes,20);
                            state <= s_stuff when after_response = s_stopped else s_response;
                        end if;
                    end if;
                when s_stuff =>
                    -- CMD12 has a byte of anything before its response.
                    exchange;
                    if done = '1' then
                        poll <= poll;
                        state <= s_response;
                    end if;
                when s_response =>
                    exchange;
                    if done = '1' and (rx /= x"ff" or poll = 1) then
                        r1 <= rx;
                        state <= after_response;
                    end if;

                when s_after_reset =>
                    if r1 = x"01" then
                        send(to_command(8,x"000001aa",x"87"),s_after_if_cond);
                    else
                        tries <= tries+1;
                        if tries(1 downto 0) = 3 then
                            wake;
                        else
                            stop_and_reset;
                        end if;
                    end if;
                when s_after_if_cond =>
                    tries <= (others => '0');
                    poll <= to_unsigned(4,20);
                    if r1 = x"01" then
                        version2 <= '1';
                        state <= s_if_cond;
                    else
                        version2 <= '0';
                        send(to_command(55),s_after_app);
                    end if;
                when s_if_cond =>
                    exchange;
                    if done = '1' and poll = 1 then
                        send(to_command(55),s_after_app);
                    end if;
                when s_after_app =>
                    send(to_command(41,(30 => version2, others => '0')),s_after_op_cond);
                when s_after_op_cond =>
                    if r1 = x"00" then
                        send(to_command(58),s_after_ocr);
                    else
                        tries <= tries+1;
                        if r1 /= x"01" or (and tries) = '1' then
                            wake;
                        else
                            send(to_command(55),s_after_app);
                        end if;
                    end if;
                when s_after_ocr =>
                    poll <= to_unsigned(4,20);
                    state <= s_ocr;
                when s_ocr =>
                    exchange;
                    if done = '1' then
                        if poll = 4 then
                            block_addresses <= version2 and rx(6);
                        end if;
                        if poll = 1 then
                            half <= half_fast;
                            if block_addresses = '1' then
                                state <= s_ready;
                            else
                                send(to_command(16,to_unsigned(512,32)),s_ready);
                            end if;
                        end if;
                    end if;

                when s_ready =>
                    ready <= '1';
                    if request = '1' and sector_done = '0' then
                        minutes <= from_bcd(msf(23 downto 16));
                        seconds <= from_bcd(msf(15 downto 8));
                        frames <= from_bcd(msf(7 downto 0));
                        state <= s_seconds;
                    elsif with_card = '1' and checked = '0' then
                        storing <= '0';
                        block_number <= mc_start;
                        state <= s_mc_open;
                    elsif mc_request = '1' and mc_done = '0' and mc_present = '1' then
                        storing <= mc_write;
                        block_number <= mc_start+mc_block;
                        state <= s_mc_open;
                    end if;

                -- The position in the image takes a few clocks, to keep the
                -- multiplications short. The image starts at 00:02:00.
                when s_seconds =>
                    total_seconds <= minutes*to_unsigned(60,6)+seconds;
                    state <= s_frames;
                when s_frames =>
                    lba <= total_seconds*to_unsigned(75,7)+frames-150;
                    state <= s_lba;
                when s_lba =>
                    offset <= lba*to_unsigned(2352,12)+12;
                    state <= s_address;
                when s_address =>
                    block_number <= disc_start+offset(31 downto 9);
                    skip <= offset(8 downto 0);
                    got <= (others => '0');
                    complete <= '0';
                    state <= s_open;
                when s_open =>
                    send(to_command(18,block_address),s_opened);
                when s_opened =>
                    if r1 = x"00" then
                        poll <= to_unsigned(sector_wait,20);
                        state <= s_token;
                    else
                        -- The card may be reading even so.
                        send(to_command(12),s_stopped);
                    end if;
                when s_token =>
                    exchange;
                    if done = '1' then
                        if rx = token_data then
                            bytes <= (others => '0');
                            state <= s_data;
                        elsif rx /= x"ff" or poll = 1 then
                            send(to_command(12),s_stopped);
                        end if;
                    end if;
                when s_data =>
                    exchange;
                    if done = '1' then
                        bytes <= bytes+1;
                        if bytes < 512 then
                            if skip /= 0 then
                                skip <= skip-1;
                            else
                                got <= got+1;
                                previous <= rx & previous(23 downto 8);
                                if got(1 downto 0) = 3 then
                                    sector_word <= rx & previous;
                                    sector_index <= got(11 downto 2);
                                    sector_write <= '1';
                                end if;
                                if (got = 0 and rx /= msf(23 downto 16))
                                   or (got = 1 and rx /= msf(15 downto 8))
                                   or (got = 2 and rx /= msf(7 downto 0)) then
                                    mismatch <= '1';
                                end if;
                                if got = sector_bytes-1 then
                                    complete <= '1';
                                    send(to_command(12),s_stopped);
                                end if;
                            end if;
                        elsif bytes = 513 then
                            -- After the CRC.
                            poll <= to_unsigned(sector_wait,20);
                            state <= s_token;
                        end if;
                    end if;

                when s_stopped =>
                    poll <= to_unsigned(sector_wait,20);
                    idle <= (others => '0');
                    state <= s_busy;
                when s_busy =>
                    exchange;
                    if done = '1' then
                        idle <= idle+1;
                        if rx /= x"ff" then
                            idle <= (others => '0');
                        end if;
                        -- While waking, the card may not have stopped, and FFh
                        -- is common in its data.
                        if (rx = x"ff" and (waking = '0' or idle = 15)) or poll = 1 then
                            if waking = '1' then
                                waking <= '0';
                                send(to_command(0,crc => x"95"),s_after_reset);
                            else
                                sector_done <= complete;
                                state <= s_ready;
                            end if;
                        end if;
                    end if;

                when s_mc_open =>
                    formatted <= '1';
                    if storing = '1' then
                        -- Bytes -2 and -1 are a gap and the token.
                        bytes <= to_unsigned(1022,10);
                        send(to_command(24,block_address),s_mc_opened);
                    else
                        bytes <= (others => '0');
                        send(to_command(17,block_address),s_mc_opened);
                    end if;
                when s_mc_opened =>
                    poll <= to_unsigned(block_wait,20);
                    if r1 /= x"00" then
                        mc_finish(false);
                    elsif storing = '1' then
                        state <= s_mc_write;
                    else
                        state <= s_mc_token;
                    end if;
                when s_mc_token =>
                    exchange;
                    if done = '1' then
                        if rx = token_data then
                            state <= s_mc_read;
                        elsif rx /= x"ff" or poll = 1 then
                            mc_finish(false);
                        end if;
                    end if;
                when s_mc_read =>
                    exchange;
                    if done = '1' then
                        bytes <= bytes+1;
                        if bytes < 512 then
                            mc_we <= checked;
                        end if;
                        if bytes < 128 and rx /= signature(to_integer(bytes(6 downto 0))) then
                            formatted <= '0';
                        end if;
                        if bytes = 513 then
                            mc_finish(true);
                        end if;
                    end if;
                when s_mc_write =>
                    fetching <= done;
                    if fetching = '0' then
                        if bytes = 1023 then
                            exchange(token_data);
                        elsif bytes < 512 then
                            exchange(mc_rd);
                        else
                            exchange;
                        end if;
                    end if;
                    if done = '1' then
                        bytes <= bytes+1;
                        if bytes = 513 then
                            poll <= to_unsigned(response_bytes,20);
                            state <= s_mc_accept;
                        end if;
                    end if;
                when s_mc_accept =>
                    exchange;
                    if done = '1' and (rx /= x"ff" or poll = 1) then
                        -- Refused or not, wait until the card is ready.
                        accepted <= '1' when rx(4 downto 0) = "00101" else '0';
                        poll <= to_unsigned(write_wait,20);
                        state <= s_mc_busy;
                    end if;
                when s_mc_busy =>
                    exchange;
                    if done = '1' then
                        if rx = x"ff" and accepted = '1' then
                            send(to_command(13),s_mc_status);
                        elsif rx = x"ff" or poll = 1 then
                            mc_finish(false);
                        end if;
                    end if;
                when s_mc_status =>
                    exchange;
                    if done = '1' then
                        mc_finish(r1 = x"00" and rx = x"00");
                    end if;
            end case;

            if reset = '1' then
                state <= s_locate;
                matched <= 0;
                with_card <= '0';
                ready <= '0';
                mismatch <= '0';
                half <= half_slow;
                start <= '0';
                issued <= '0';
                waking <= '0';
                version2 <= '0';
                block_addresses <= '0';
                checked <= '0';
                fetching <= '0';
                mc_tries <= (others => '0');
                mc_present <= '0';
                mc_failed <= '0';
                cs_n <= '1';
            end if;
        end if;
    end process;
end architecture;
