library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.crc32_pkg.all;

-- The host link once the console runs: status and a small picture go out all the
-- time, and sectors come in if the disc is on the host.
--
-- A packet of 80 bytes goes out over and over, least significant byte first:
--    0  "PCD"
--    3  the number of the sector request, or sd_status with the disc on microSD
--    4  the sector's frame, second and minute
--    7  flags: 0 sector wanted, 2 shell, 3 overrun, 5 filter_xa, 7 fast
--    8  the display mode, with blank in bit 7
--    9  the POST code
--   10  the PC
--   14  where the pixels go in the picture
--   16  64 pixels, as RGB332
-- The picture is 160x120, sampled from the screen. It can tear.
--
-- The host answers a request with the 2340 bytes after the sector's sync and
-- their CRC-32. While filter_xa is high it may send only the first 8 bytes of a
-- real-time audio sector, with bit 7 of the mode byte set. A bad CRC or half a
-- second of silence starts a new request, with the next number.
entity disc_link is
    generic (
        -- The longest silence, in clocks. Test benches shorten this.
        patience        : positive := 2**24
    );
    port (
        clk             : in std_logic;
        reset           : in std_logic;

        rx_valid        : in std_logic;
        rx_byte         : in unsigned(7 downto 0);
        tx              : out std_logic;
        fast            : in std_logic;

        -- Sectors for the CD controller, as from sd_disc.vhdl.
        request         : in std_logic;
        msf             : in unsigned(23 downto 0);
        filter_xa       : in std_logic;
        sector_index    : out unsigned(9 downto 0);
        sector_word     : out unsigned(31 downto 0);
        sector_write    : out std_logic;
        sector_done     : out std_logic;

        -- The disc is on microSD, so leave the requests alone.
        sd              : in std_logic;
        sd_status       : in unsigned(7 downto 0);

        video_mode      : in unsigned(6 downto 0);
        blank           : in std_logic;
        post            : in unsigned(7 downto 0);
        pc              : in unsigned(31 downto 0);
        shell           : in std_logic;
        overrun         : in std_logic;

        -- The screen: see scanout.vhdl.
        pixel_clk       : in std_logic;
        h               : in unsigned(9 downto 0);
        v               : in unsigned(9 downto 0);
        active          : in std_logic;
        rgb             : in unsigned(14 downto 0)
    );
end entity;

architecture rtl of disc_link is
    constant sector_bytes   : natural := 2340;
    constant short_bytes    : natural := 8;
    constant crc_bytes      : natural := 4;
    constant mode_byte      : natural := 3;
    constant submode_byte   : natural := 6;

    signal pending          : std_logic;
    signal count            : unsigned(11 downto 0);
    signal length           : unsigned(11 downto 0);
    signal short            : std_logic;
    signal realtime_audio   : std_logic;
    signal previous         : unsigned(23 downto 0);
    signal crc              : unsigned(31 downto 0);
    signal silence          : natural range 0 to patience-1;
    signal request_number   : unsigned(7 downto 0);

    constant picture_pixels : natural := 160*120;
    constant header_bytes   : natural := 16;
    constant packet_bytes   : natural := 80;
    type picture_ram is array(0 to picture_pixels-1) of unsigned(7 downto 0);
    signal picture          : picture_ram;
    signal sample           : unsigned(7 downto 0);
    signal write_pixel      : unsigned(14 downto 0);
    signal read_pixel       : unsigned(14 downto 0);
    signal pixel            : unsigned(7 downto 0);

    signal wanted           : std_logic;
    signal source_status    : unsigned(7 downto 0);
    signal header           : unsigned(8*(header_bytes-1)-1 downto 0);
    signal packet_index     : natural range 0 to packet_bytes-1;
    signal tx_shift         : unsigned(9 downto 0);
    signal tx_bits          : natural range 0 to 9;
    signal tx_countdown     : natural range 0 to 34;
begin
    length <= to_unsigned(short_bytes,12) when short = '1' else to_unsigned(sector_bytes,12);
    sector_index <= count(11 downto 2);
    sector_write <= '1' when pending = '1' and rx_valid = '1' and count(1 downto 0) = 3 and count < length
                        else '0';

    process(all)
    begin
        sector_word <= rx_byte & previous;
        -- The console must not see the mark of a short sector.
        if count = mode_byte then
            sector_word(31) <= '0';
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            sector_done <= '0';
            if pending = '1' then
                if silence = patience-1 then
                    pending <= '0';
                else
                    silence <= silence+1;
                end if;
                if rx_valid = '1' then
                    silence <= 0;
                    count <= count+1;
                    previous <= rx_byte & previous(23 downto 8);
                    if count = mode_byte then
                        short <= rx_byte(7);
                    end if;
                    if count = submode_byte then
                        realtime_audio <= rx_byte(6) and rx_byte(2);
                    end if;
                    if count < length then
                        crc <= crc32_byte(crc,rx_byte);
                    end if;
                    if count = length+crc_bytes-1 then
                        pending <= '0';
                        if rx_byte & previous = not crc
                           and (short = '0' or (filter_xa = '1' and realtime_audio = '1')) then
                            sector_done <= '1';
                        end if;
                    end if;
                end if;
            elsif request = '1' and sd = '0' and sector_done = '0' then
                pending <= '1';
                count <= (others => '0');
                short <= '0';
                crc <= (others => '1');
                silence <= 0;
                request_number <= request_number+1;
            end if;
            if reset = '1' then
                pending <= '0';
                sector_done <= '0';
                request_number <= (others => '0');
            end if;
        end if;
    end process;

    -- One pixel from every 4x4.
    sample <= rgb(4 downto 2) & rgb(9 downto 7) & rgb(14 downto 13) when active = '1' else (others => '0');

    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            if v = 500 then
                write_pixel <= (others => '0');
            elsif h < 640 and v < 480 and h(1 downto 0) = 2 and v(1 downto 0) = 2 then
                write_pixel <= write_pixel+1;
                picture(to_integer(write_pixel)) <= sample;
            end if;
        end if;
    end process;

    wanted <= request when sd = '1' else pending;
    source_status <= sd_status when sd = '1' else request_number;
    tx <= tx_shift(0);

    process(clk)
    begin
        if rising_edge(clk) then
            pixel <= picture(to_integer(read_pixel));
            if tx_countdown /= 0 then
                tx_countdown <= tx_countdown-1;
            else
                if fast = '0' then
                    tx_countdown <= 34;
                elsif tx_bits = 9 or tx_bits = 6 or tx_bits = 3 then
                    -- Three bits take 35 clocks.
                    tx_countdown <= 10;
                else
                    tx_countdown <= 11;
                end if;

                if tx_bits /= 0 then
                    tx_shift <= '1' & tx_shift(9 downto 1);
                    tx_bits <= tx_bits-1;
                else
                    tx_bits <= 9;
                    if packet_index = 0 then
                        tx_shift <= '1' & x"50" & '0';
                        header <= '0' & read_pixel & pc & post & blank & video_mode
                                  & fast & '0' & filter_xa & '0' & overrun & shell & '0'
                                  & wanted & msf & source_status & x"4443";
                    elsif packet_index < header_bytes then
                        tx_shift <= '1' & header(7 downto 0) & '0';
                        header <= shift_right(header,8);
                    else
                        tx_shift <= '1' & pixel & '0';
                        read_pixel <= (others => '0') when read_pixel = picture_pixels-1 else read_pixel+1;
                    end if;
                    packet_index <= 0 when packet_index = packet_bytes-1 else packet_index+1;
                end if;
            end if;
            if reset = '1' then
                tx_shift <= (others => '1');
                tx_bits <= 0;
                tx_countdown <= 0;
                packet_index <= 0;
                read_pixel <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
