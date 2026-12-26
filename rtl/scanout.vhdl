library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Reads the displayed part of VRAM and scales it to 640x480p for HDMI.
--
-- Two line buffers of 1024 halfwords: one is shown while the memory fills the
-- other. The memory sends 648 halfwords per line, which is enough for 640
-- pixels of 15 bits or 432 of 24 bits.
entity scanout is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        pixel_clk   : in std_logic;
        pixel_reset : in std_logic;
        mem_clk     : in std_logic;

        -- What to display, on clk. origin is the VRAM row and column of the top
        -- left halfword. mode is the parameter of the GPU's GP1(08h) command.
        origin      : in unsigned(18 downto 0);
        mode        : in unsigned(6 downto 0);
        blank       : in std_logic;
        -- In 480i, the field to show: the one the GPU is not drawing.
        field       : in std_logic;

        -- Line requests, on pixel_clk. scan_toggle changes to request a line
        -- and scan_ack follows once it has been written.
        scan_toggle : out std_logic;
        scan_line   : out unsigned(15 downto 0);
        scan_bank   : out std_logic;
        scan_ack    : in std_logic;

        -- Line buffer write port, on mem_clk.
        scan_we     : in std_logic;
        scan_addr   : in unsigned(10 downto 0);
        scan_data   : in unsigned(15 downto 0);

        -- The pixel at h, v, which count through 800x525. rgb24 is R, G, B with
        -- eight bits each. rgb is the same pixel in VRAM's B, G, R order.
        h           : in unsigned(9 downto 0);
        v           : in unsigned(9 downto 0);
        active      : out std_logic;
        rgb         : out unsigned(14 downto 0);
        rgb24       : out unsigned(23 downto 0);

        -- Set when a line arrives too late, until pixel_reset.
        underrun    : out std_logic
    );
end entity;

architecture rtl of scanout is
    constant h_last     : natural := 799;
    constant v_last     : natural := 524;
    constant v_active   : natural := 480;
    -- Where in a line to request the next one. It is due at h_last.
    constant h_request  : natural := 8;

    -- Both copies hold the same data. A 24-bit pixel spans two halfwords.
    type line_ram is array(0 to 2047) of unsigned(15 downto 0);
    signal ram_a        : line_ram;
    signal ram_b        : line_ram;
    signal addr_a       : unsigned(10 downto 0);
    signal addr_b       : unsigned(10 downto 0);
    signal qa           : unsigned(15 downto 0);
    signal qb           : unsigned(15 downto 0);

    -- The display settings cross to pixel_clk together. bundle is held until
    -- received matches send.
    signal bundle       : unsigned(27 downto 0);
    signal send         : std_logic;
    signal received     : std_logic;
    signal send_sync    : std_logic_vector(1 downto 0);
    signal recv_sync    : std_logic_vector(1 downto 0);
    signal ack_sync     : std_logic_vector(1 downto 0);
    signal display_cfg  : unsigned(27 downto 0);
    alias cfg_column    : unsigned(9 downto 0) is display_cfg(9 downto 0);
    alias cfg_row       : unsigned(8 downto 0) is display_cfg(18 downto 10);
    alias cfg_res_320   : std_logic is display_cfg(19); -- 320 or 640, not 256 or 512
    alias cfg_wide      : std_logic is display_cfg(20); -- 512 or 640
    alias cfg_tall      : std_logic is display_cfg(21);
    alias cfg_deep      : std_logic is display_cfg(23); -- 24-bit
    alias cfg_interlace : std_logic is display_cfg(24);
    alias cfg_res_368   : std_logic is display_cfg(25);
    alias cfg_blank     : std_logic is display_cfg(26);
    alias cfg_field     : std_logic is display_cfg(27);

    -- The next line. Copied at h_last to the registers for the current one.
    signal next_y       : unsigned(9 downto 0);
    signal y            : unsigned(9 downto 0);
    signal bob          : std_logic;
    signal stable       : std_logic;
    signal fresh        : std_logic;
    signal requested    : std_logic;
    signal fill_bank    : std_logic;
    signal next_bank    : std_logic;
    signal next_offset  : unsigned(2 downto 0);
    signal next_wide    : std_logic;
    signal next_stretch : std_logic;
    signal next_deep    : std_logic;

    signal visible      : std_logic;
    signal show_bank    : std_logic;
    signal offset       : unsigned(2 downto 0);
    signal wide         : std_logic;
    signal stretch      : std_logic;
    signal deep         : std_logic;

    signal source_x     : unsigned(9 downto 0);
    signal upcoming_x   : unsigned(9 downto 0);
    signal fifth        : unsigned(2 downto 0);
    signal px           : unsigned(9 downto 0);
    signal x            : unsigned(9 downto 0);
    signal triple       : unsigned(9 downto 0);
    signal odd_px       : std_logic;
    signal r8           : unsigned(7 downto 0);
    signal g8           : unsigned(7 downto 0);
    signal b8           : unsigned(7 downto 0);
begin
    process(clk)
    begin
        if rising_edge(clk) then
            recv_sync <= recv_sync(0) & received;
            if recv_sync(1) = send then
                bundle <= field & blank & mode & origin;
                send <= not send;
            end if;
            if reset = '1' then
                send <= '0';
                recv_sync <= "00";
                bundle <= (others => '1');
            end if;
        end if;
    end process;

    process(mem_clk)
    begin
        if rising_edge(mem_clk) then
            if scan_we = '1' then
                ram_a(to_integer(scan_addr)) <= scan_data;
                ram_b(to_integer(scan_addr)) <= scan_data;
            end if;
        end if;
    end process;

    -- The buffers take a clock to read, so address them one pixel ahead. The
    -- last clock of a line reads the first pixel of the next.
    --
    -- 512 and 256 pixels are stretched to 640 by showing one in every four
    -- twice. Narrow modes show each pixel twice on top of that.
    upcoming_x <= source_x when stretch = '1' and fifth = 0 else source_x+1;
    px <= upcoming_x when wide = '1' else shift_right(upcoming_x,1);
    x <= px + offset;
    -- 24-bit pixel p is bytes 3p to 3p+2 of the line.
    triple <= px + shift_right(px,1) + offset;
    addr_a <= next_bank & resize(next_offset,10) when h = h_last else
              show_bank & triple when deep = '1' else
              show_bank & x;
    addr_b <= addr_a(10) & (addr_a(9 downto 0) + 1);

    r8 <= qa(4 downto 0) & qa(4 downto 2) when deep = '0' else
          qa(7 downto 0) when odd_px = '0' else
          qa(15 downto 8);
    g8 <= qa(9 downto 5) & qa(9 downto 7) when deep = '0' else
          qa(15 downto 8) when odd_px = '0' else
          qb(7 downto 0);
    b8 <= qa(14 downto 10) & qa(14 downto 12) when deep = '0' else
          qb(7 downto 0) when odd_px = '0' else
          qb(15 downto 8);
    rgb24 <= r8 & g8 & b8;
    rgb <= b8(7 downto 3) & g8(7 downto 3) & r8(7 downto 3);
    active <= visible;

    next_y <= (others => '0') when v = v_last else v+1;
    bob <= cfg_interlace and cfg_tall;
    -- The parity of the lines on which rows of the stable field start.
    stable <= bob and (cfg_field xor cfg_row(0));
    fresh <= '1' when next_y(0) = stable or next_y = 0 else '0';
    y <= shift_right(next_y,1) when bob = '0' else
         to_unsigned(1,10) when next_y = 0 and stable = '1' else
         next_y;

    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            send_sync <= send_sync(0) & send;
            ack_sync <= ack_sync(0) & scan_ack;
            if received /= send_sync(1) then
                display_cfg <= bundle;
                received <= send_sync(1);
            end if;

            qa <= ram_a(to_integer(addr_a));
            qb <= ram_b(to_integer(addr_b));
            odd_px <= px(0);
            source_x <= upcoming_x;
            if fifth = 4 then
                fifth <= (others => '0');
            else
                fifth <= fifth+1;
            end if;

            if h = h_request then
                -- Keep showing the same row, unless a new one starts.
                next_bank <= show_bank;
                if fresh = '1' or next_y >= v_active then
                    requested <= '0';
                    if next_y < v_active and cfg_blank = '0' and scan_toggle = ack_sync(1) then
                        requested <= '1';
                        scan_toggle <= not scan_toggle;
                        scan_line <= (cfg_row + y(8 downto 0)) & cfg_column(9 downto 3);
                        scan_bank <= not fill_bank;
                        fill_bank <= not fill_bank;
                        next_bank <= not fill_bank;
                        next_offset <= cfg_column(2 downto 0);
                        next_wide <= cfg_wide;
                        next_stretch <= not (cfg_res_320 or cfg_res_368);
                        next_deep <= cfg_deep;
                    end if;
                end if;
            end if;

            if h = h_last then
                source_x <= (others => '0');
                fifth <= (others => '0');
                odd_px <= '0';
                visible <= requested;
                show_bank <= next_bank;
                offset <= next_offset;
                wide <= next_wide;
                stretch <= next_stretch;
                deep <= next_deep;
                if scan_toggle /= ack_sync(1) then
                    visible <= '0';
                    underrun <= '1';
                end if;
            end if;

            if pixel_reset = '1' then
                visible <= '0';
                requested <= '0';
                scan_toggle <= '0';
                received <= '0';
                fill_bank <= '0';
                show_bank <= '0';
                next_bank <= '0';
                send_sync <= "00";
                ack_sync <= "00";
                display_cfg <= (others => '1');
                underrun <= '0';
            end if;
        end if;
    end process;
end architecture;
