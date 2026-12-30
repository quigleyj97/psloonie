library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The console on a ULX3S v3.1.x with an 85F. After each reset it takes the BIOS,
-- the disc and the memory card from microSD: see sd_disc.vhdl. If there is no
-- such card, it waits for one, or for a host that sends the BIOS over US1: see
-- loader.vhdl and disc_link.vhdl.
--
-- LEDs until the BIOS is in memory:
--   7 off, 6 a check failed, 5 SDRAM ready, 4 USB gamepad found, 3-0 progress
--   or, with 6 on: 0 the memory, and 1 to 3 the microSD card (see problem in
--   sd_disc.vhdl)
-- and from then on:
--   7 on, 6 the BIOS started its shell, 5 display on, 4 a line or sound sample
--   was late, 3-0 the POST code, or with a memory card: 1 saving, 0 on
entity ulx3s_top is
    generic (
        -- Test benches shorten the BIOS.
        last_line       : natural range 0 to 32767 := 32767
    );
    port (
        clk_25mhz       : in std_logic;

        -- PWR (low while pressed), then FIRE1, FIRE2, up, down, left and right
        -- (high while pressed).
        btn             : in std_logic_vector(6 downto 0);
        led             : out std_logic_vector(7 downto 0);

        -- The names are from the FTDI's point of view.
        ftdi_txd        : in std_logic;
        ftdi_rxd        : out std_logic;

        -- The ESP32, which shares the microSD card's pins.
        wifi_en         : out std_logic;
        wifi_gpio0      : out std_logic;

        -- microSD, in SPI mode: SCLK, MOSI, MISO and CS.
        sd_clk          : out std_logic;
        sd_cmd          : out std_logic;
        sd_d0           : in std_logic;
        sd_d3           : out std_logic;

        gpdi_dp         : out std_logic_vector(3 downto 0);
        audio_l         : out std_logic_vector(3 downto 0);
        audio_r         : out std_logic_vector(3 downto 0);

        -- US2, for a gamepad.
        usb_fpga_bd_dp  : inout std_logic;
        usb_fpga_bd_dn  : inout std_logic;
        usb_fpga_pu_dp  : out std_logic;
        usb_fpga_pu_dn  : out std_logic;

        sdram_clk       : out std_logic;
        sdram_cke       : out std_logic;
        sdram_csn       : out std_logic;
        sdram_rasn      : out std_logic;
        sdram_casn      : out std_logic;
        sdram_wen       : out std_logic;
        sdram_a         : out std_logic_vector(12 downto 0);
        sdram_ba        : out std_logic_vector(1 downto 0);
        sdram_dqm       : out std_logic_vector(1 downto 0);
        sdram_d         : inout std_logic_vector(15 downto 0)
    );
end entity;

architecture rtl of ulx3s_top is
    -- Lattice primitive: sends D0, then D1, in each clock.
    component ODDRX1F
        port (
            SCLK    : in std_logic;
            RST     : in std_logic;
            D0      : in std_logic;
            D1      : in std_logic;
            Q       : out std_logic
        );
    end component;

    constant key_power      : natural := 0;
    constant key_fire1      : natural := 1;
    constant key_fire2      : natural := 2;
    constant key_up         : natural := 3;
    constant key_down       : natural := 4;
    constant key_left       : natural := 5;
    constant key_right      : natural := 6;

    constant pad_start      : natural := 3;
    constant pad_up         : natural := 4;
    constant pad_right      : natural := 5;
    constant pad_down       : natural := 6;
    constant pad_left       : natural := 7;
    constant pad_circle     : natural := 13;
    constant pad_cross      : natural := 14;

    -- Clocks and resets. The resets hold from configuration.
    signal clk              : std_logic;
    signal mem_clk          : std_logic;
    signal chip_clk         : std_logic;
    signal pixel_clk        : std_logic;
    signal shift_clk        : std_logic;
    signal locked           : std_logic;
    signal reset_pipe       : std_logic_vector(3 downto 0) := (others => '1');
    signal mem_reset_pipe   : std_logic_vector(3 downto 0) := (others => '1');
    signal pixel_reset_pipe : std_logic_vector(3 downto 0) := (others => '1');
    signal usb_reset_pipe   : std_logic_vector(3 downto 0) := (others => '1');
    signal reset            : std_logic := '1';
    signal mem_reset        : std_logic := '1';
    signal pixel_reset      : std_logic := '1';
    signal usb_reset        : std_logic := '1';
    signal loader_reset     : std_logic;
    signal console_reset    : std_logic;

    -- Buttons
    signal btn_meta         : std_logic_vector(6 downto 0);
    signal keys             : std_logic_vector(6 downto 0);
    signal start_keys       : std_logic;
    signal key_buttons      : unsigned(15 downto 0);
    signal usb_dp           : std_logic;
    signal usb_dn           : std_logic;
    signal usb_oe           : std_logic;
    signal usb_connected    : std_logic;
    signal usb_pressed      : unsigned(15 downto 0);
    signal usb_meta         : unsigned(15 downto 0);
    signal usb_buttons      : unsigned(15 downto 0);
    signal buttons          : unsigned(15 downto 0);

    -- The host
    signal rx_valid         : std_logic;
    signal rx_byte          : unsigned(7 downto 0);
    signal fast             : std_logic;
    signal fast_rx          : std_logic;
    signal loaded           : std_logic;
    signal load_failed      : std_logic;
    signal load_progress    : unsigned(3 downto 0);
    signal disc             : std_logic;
    signal disc_on_sd       : std_logic;
    signal link_reset       : std_logic;
    signal card_reset       : std_logic;
    signal hosted           : std_logic;
    signal standalone       : std_logic;
    signal bios_start       : std_logic;
    signal bios_valid       : std_logic;
    signal bios_byte        : unsigned(7 downto 0);
    signal bios_ready       : std_logic;
    signal bios_good        : std_logic;
    signal disc_found       : std_logic;
    signal card_problem     : unsigned(1 downto 0);
    signal boot_failed      : std_logic;
    signal boot_leds        : unsigned(3 downto 0);
    signal sd_status        : unsigned(7 downto 0);

    -- The memory, for the loader until the BIOS is there and then the console.
    signal initialized      : std_logic;
    signal req              : std_logic;
    signal line             : unsigned(17 downto 0);
    signal mask             : std_logic_vector(15 downto 0);
    signal payload          : unsigned(127 downto 0);
    signal word             : unsigned(1 downto 0);
    signal accept           : std_logic;
    signal early            : std_logic;
    signal done             : std_logic;
    signal reply            : unsigned(127 downto 0);
    signal load_req         : std_logic;
    signal load_line        : unsigned(17 downto 0);
    signal load_mask        : std_logic_vector(15 downto 0);
    signal load_payload     : unsigned(127 downto 0);
    signal console_req      : std_logic;
    signal console_line     : unsigned(17 downto 0);
    signal console_mask     : std_logic_vector(15 downto 0);
    signal console_payload  : unsigned(127 downto 0);
    signal console_word     : unsigned(1 downto 0);
    signal ram_pins         : std_logic_vector(2 downto 0);
    signal ram_a            : unsigned(12 downto 0);
    signal ram_ba           : unsigned(1 downto 0);
    signal ram_oe           : std_logic;
    signal ram_out          : unsigned(15 downto 0);

    -- Screen
    signal scan_toggle      : std_logic;
    signal scan_line        : unsigned(15 downto 0);
    signal scan_bank        : std_logic;
    signal scan_ack         : std_logic;
    signal scan_we          : std_logic;
    signal scan_addr        : unsigned(10 downto 0);
    signal scan_data        : unsigned(15 downto 0);
    signal display          : unsigned(18 downto 0);
    signal video_mode       : unsigned(6 downto 0);
    signal blank            : std_logic;
    signal scan_blank       : std_logic;
    signal field            : std_logic;
    signal h                : unsigned(9 downto 0);
    signal v                : unsigned(9 downto 0);
    signal active           : std_logic;
    signal rgb              : unsigned(14 downto 0);
    signal rgb24            : unsigned(23 downto 0);
    signal underrun         : std_logic;

    -- Sound
    signal sound_l          : signed(15 downto 0);
    signal sound_r          : signed(15 downto 0);
    signal dac_l            : unsigned(16 downto 0);
    signal dac_r            : unsigned(16 downto 0);

    -- Disc and memory card
    signal filter_xa        : std_logic;
    signal sector_req       : std_logic;
    signal sector_msf       : unsigned(23 downto 0);
    signal sector_index     : unsigned(9 downto 0);
    signal sector_word      : unsigned(31 downto 0);
    signal sector_write     : std_logic;
    signal sector_done      : std_logic;
    signal link_index       : unsigned(9 downto 0);
    signal link_word        : unsigned(31 downto 0);
    signal link_write       : std_logic;
    signal link_done        : std_logic;
    signal card_index       : unsigned(9 downto 0);
    signal card_word        : unsigned(31 downto 0);
    signal card_write       : std_logic;
    signal card_done        : std_logic;
    signal card_waiting     : std_logic;
    signal card_ready       : std_logic;
    signal card_mismatch    : std_logic;
    signal mc_present       : std_logic;
    signal mc_request       : std_logic;
    signal mc_write         : std_logic;
    signal mc_block         : unsigned(7 downto 0);
    signal mc_index         : unsigned(8 downto 0);
    signal mc_we            : std_logic;
    signal mc_wd            : unsigned(7 downto 0);
    signal mc_rd            : unsigned(7 downto 0);
    signal mc_done          : std_logic;
    signal mc_failed        : std_logic;

    -- Status
    signal post             : unsigned(7 downto 0);
    signal step             : std_logic;
    signal pc               : unsigned(31 downto 0);
    signal shell            : std_logic;
    signal overrun          : std_logic;
    signal late             : std_logic;
    signal saving           : std_logic;
    signal saving_timer     : unsigned(23 downto 0);
    signal low_leds         : std_logic_vector(3 downto 0);

    -- The next state of a four-bit DAC with first-order noise shaping. The
    -- upper bits are the output, and the lower ones its error.
    function dac_step(dac : unsigned(16 downto 0); sample : signed(15 downto 0)) return unsigned is
    begin
        return resize(dac(11 downto 0),17) + unsigned(not sample(15) & sample(14 downto 0));
    end function;

    function dac_output(dac : unsigned(16 downto 0)) return std_logic_vector is
    begin
        if dac(16) = '1' then
            return "1111";
        end if;
        return std_logic_vector(dac(15 downto 12));
    end function;
begin
    clocks : entity work.ulx3s_clocks
        port map (
            clk_25mhz   => clk_25mhz,
            clk         => clk,
            mem_clk     => mem_clk,
            chip_clk    => chip_clk,
            pixel_clk   => pixel_clk,
            shift_clk   => shift_clk,
            locked      => locked
        );

    process(clk)
    begin
        if rising_edge(clk) then
            btn_meta <= btn;
            keys <= btn_meta;
            -- PWR waits for a save's block to finish. Otherwise the card could
            -- take the next commands as data.
            reset_pipe <= reset_pipe(2 downto 0)
                          & (not locked or (not keys(key_power) and not (mc_request and mc_write)));
            reset <= or reset_pipe;
        end if;
    end process;

    process(mem_clk)
    begin
        if rising_edge(mem_clk) then
            mem_reset_pipe <= mem_reset_pipe(2 downto 0) & reset;
            mem_reset <= or mem_reset_pipe;
        end if;
    end process;

    process(pixel_clk)
    begin
        if rising_edge(pixel_clk) then
            pixel_reset_pipe <= pixel_reset_pipe(2 downto 0) & reset;
            pixel_reset <= or pixel_reset_pipe;
            -- PWR leaves the gamepad running.
            usb_reset_pipe <= usb_reset_pipe(2 downto 0) & not locked;
            usb_reset <= or usb_reset_pipe;
        end if;
    end process;

    -- Hold the ESP32 in reset. GPIO0 is high for a normal start after that.
    wifi_en <= '0';
    wifi_gpio0 <= '1';

    -- Both resistors pull down, as a USB host's do.
    usb_fpga_pu_dp <= '0';
    usb_fpga_pu_dn <= '0';
    usb_fpga_bd_dp <= usb_dp when usb_oe = '1' else 'Z';
    usb_fpga_bd_dn <= usb_dn when usb_oe = '1' else 'Z';

    gamepad : entity work.usb_pad
        port map (
            clk             => pixel_clk,
            reset           => usb_reset,
            dp_in           => usb_fpga_bd_dp,
            dn_in           => usb_fpga_bd_dn,
            dp_out          => usb_dp,
            dn_out          => usb_dn,
            output_enable   => usb_oe,
            connected       => usb_connected,
            pressed         => usb_pressed
        );

    -- Buttons may change a clock apart, which does not matter here.
    process(clk)
    begin
        if rising_edge(clk) then
            usb_meta <= usb_pressed;
            usb_buttons <= usb_meta;
        end if;
    end process;

    -- Both FIRE buttons together are Start, to play without a gamepad.
    start_keys <= disc and keys(key_fire1) and keys(key_fire2);
    key_buttons <= (
        pad_start   => start_keys,
        pad_up      => keys(key_up),
        pad_right   => keys(key_right),
        pad_down    => keys(key_down),
        pad_left    => keys(key_left),
        pad_circle  => keys(key_fire2) and not start_keys,
        pad_cross   => keys(key_fire1) and not start_keys,
        others      => '0'
    );
    buttons <= not (key_buttons or usb_buttons);

    fast_rx <= fast and loaded;

    receiver : entity work.uart_rx
        port map (
            clk     => clk,
            reset   => reset,
            fast    => fast_rx,
            rx      => ftdi_txd,
            valid   => rx_valid,
            octet   => rx_byte
        );

    loader_reset <= reset or not initialized;

    boot : entity work.loader
        generic map (
            last_line   => last_line
        )
        port map (
            clk         => clk,
            reset       => loader_reset,
            rx_valid    => rx_valid,
            rx_byte     => rx_byte,
            card_start  => bios_start,
            card_valid  => bios_valid,
            card_byte   => bios_byte,
            card_ready  => bios_ready,
            card_good   => bios_good,
            card_disc   => disc_found,
            hosted      => hosted,
            req         => load_req,
            line        => load_line,
            mask        => load_mask,
            payload     => load_payload,
            accept      => accept,
            done        => done,
            reply       => reply,
            loaded      => loaded,
            failed      => load_failed,
            progress    => load_progress,
            disc        => disc,
            sd          => disc_on_sd,
            fast        => fast
        );

    req <= console_req when loaded = '1' else load_req;
    line <= console_line when loaded = '1' else load_line;
    mask <= console_mask when loaded = '1' else load_mask;
    payload <= console_payload when loaded = '1' else load_payload;
    word <= console_word when loaded = '1' else "00";

    ram : entity work.sdram_controller
        port map (
            clk         => clk,
            reset       => reset,
            mem_clk     => mem_clk,
            mem_reset   => mem_reset,
            initialized => initialized,
            req         => req,
            accept      => accept,
            line        => line,
            mask        => mask,
            payload     => payload,
            word        => word,
            early       => early,
            done        => done,
            reply       => reply,
            scan_toggle => scan_toggle,
            scan_line   => scan_line,
            scan_bank   => scan_bank,
            scan_ack    => scan_ack,
            scan_we     => scan_we,
            scan_addr   => scan_addr,
            scan_data   => scan_data,
            pins        => ram_pins,
            ba          => ram_ba,
            a           => ram_a,
            dqm         => sdram_dqm,
            oe          => ram_oe,
            dq_out      => ram_out,
            dq_in       => unsigned(sdram_d),
            tap         => "00"
        );

    sdram_cke <= '1';
    sdram_csn <= '0';
    (sdram_rasn, sdram_casn, sdram_wen) <= ram_pins;
    sdram_a <= std_logic_vector(ram_a);
    sdram_ba <= std_logic_vector(ram_ba);
    sdram_d <= std_logic_vector(ram_out) when ram_oe = '1' else (others => 'Z');

    chip_clock : component ODDRX1F
        port map (
            SCLK    => chip_clk,
            RST     => '0',
            D0      => '1',
            D1      => '0',
            Q       => sdram_clk
        );

    console_reset <= reset or not loaded;

    console : entity work.psx
        port map (
            clk             => clk,
            reset           => console_reset,
            buttons         => buttons,
            req             => console_req,
            line            => console_line,
            mask            => console_mask,
            payload         => console_payload,
            word            => console_word,
            accept          => accept,
            early           => early,
            done            => done,
            reply           => reply,
            display         => display,
            video_mode      => video_mode,
            blank           => blank,
            field           => field,
            audio_l         => sound_l,
            audio_r         => sound_r,
            disc_present    => disc,
            filter_xa       => filter_xa,
            sector_req      => sector_req,
            sector_msf      => sector_msf,
            sector_index    => sector_index,
            sector_word     => sector_word,
            sector_write    => sector_write,
            sector_done     => sector_done,
            mc_present      => mc_present,
            mc_request      => mc_request,
            mc_write        => mc_write,
            mc_block        => mc_block,
            mc_index        => mc_index,
            mc_we           => mc_we,
            mc_wd           => mc_wd,
            mc_rd           => mc_rd,
            mc_done         => mc_done,
            mc_failed       => mc_failed,
            post            => post,
            step            => step,
            pc              => pc,
            overrun         => overrun
        );

    scan_blank <= blank or not loaded;

    screen : entity work.scanout
        port map (
            clk         => clk,
            reset       => reset,
            pixel_clk   => pixel_clk,
            pixel_reset => pixel_reset,
            mem_clk     => mem_clk,
            origin      => display,
            mode        => video_mode,
            blank       => scan_blank,
            field       => field,
            scan_toggle => scan_toggle,
            scan_line   => scan_line,
            scan_bank   => scan_bank,
            scan_ack    => scan_ack,
            scan_we     => scan_we,
            scan_addr   => scan_addr,
            scan_data   => scan_data,
            h           => h,
            v           => v,
            active      => active,
            rgb         => rgb,
            rgb24       => rgb24,
            underrun    => underrun
        );

    hdmi : entity work.video
        port map (
            pixel_clk   => pixel_clk,
            shift_clk   => shift_clk,
            h           => h,
            v           => v,
            active      => active,
            color       => rgb24,
            audio_clk   => clk,
            audio_reset => console_reset,
            left        => unsigned(sound_l),
            right       => unsigned(sound_r),
            gpdi_dp     => gpdi_dp
        );

    process(clk)
    begin
        if rising_edge(clk) then
            dac_l <= dac_step(dac_l,sound_l);
            dac_r <= dac_step(dac_r,sound_r);
        end if;
    end process;
    audio_l <= dac_output(dac_l);
    audio_r <= dac_output(dac_r);

    -- Packets go out unless the host asked for a console without a disc.
    link_reset <= not (loaded and (disc or disc_on_sd));
    -- The card starts by itself. If the host is first, it stops, and starts
    -- again if the disc is on it.
    standalone <= not hosted;
    card_reset <= loader_reset or (hosted and (link_reset or not disc_on_sd));

    link : entity work.disc_link
        port map (
            clk             => clk,
            reset           => link_reset,
            rx_valid        => rx_valid,
            rx_byte         => rx_byte,
            tx              => ftdi_rxd,
            fast            => fast,
            request         => sector_req,
            msf             => sector_msf,
            filter_xa       => filter_xa,
            sector_index    => link_index,
            sector_word     => link_word,
            sector_write    => link_write,
            sector_done     => link_done,
            sd              => disc_on_sd,
            sd_status       => sd_status,
            video_mode      => video_mode,
            blank           => blank,
            post            => post,
            pc              => pc,
            shell           => shell,
            overrun         => late,
            pixel_clk       => pixel_clk,
            h               => h,
            v               => v,
            active          => active,
            rgb             => rgb
        );

    card : entity work.sd_disc
        generic map (
            bios_blocks     => (last_line+1)/32
        )
        port map (
            clk             => clk,
            reset           => card_reset,
            standalone      => standalone,
            bios_start      => bios_start,
            bios_valid      => bios_valid,
            bios_byte       => bios_byte,
            bios_ready      => bios_ready,
            bios_good       => bios_good,
            disc_found      => disc_found,
            problem         => card_problem,
            rx_valid        => rx_valid,
            rx_byte         => rx_byte,
            waiting         => card_waiting,
            ready           => card_ready,
            mismatch        => card_mismatch,
            request         => sector_req,
            msf             => sector_msf,
            sector_index    => card_index,
            sector_word     => card_word,
            sector_write    => card_write,
            sector_done     => card_done,
            mc_present      => mc_present,
            mc_request      => mc_request,
            mc_write        => mc_write,
            mc_block        => mc_block,
            mc_index        => mc_index,
            mc_we           => mc_we,
            mc_wd           => mc_wd,
            mc_rd           => mc_rd,
            mc_done         => mc_done,
            mc_failed       => mc_failed,
            sclk            => sd_clk,
            mosi            => sd_cmd,
            miso            => sd_d0,
            cs_n            => sd_d3
        );

    -- The host reads the card's start from bit 1, and shows bit 4 as "ready".
    sd_status <= (
        7       => card_mismatch,
        4       => card_ready,
        3       => mc_present,
        2       => card_waiting,
        1       => card_ready,
        others  => '0'
    );

    sector_index <= card_index when disc_on_sd = '1' else link_index;
    sector_word <= card_word when disc_on_sd = '1' else link_word;
    sector_write <= card_write when disc_on_sd = '1' else link_write;
    sector_done <= card_done when disc_on_sd = '1' else link_done;

    late <= overrun or underrun;
    saving <= '1' when saving_timer /= 0 else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if step = '1' and pc = x"00030000" then
                shell <= '1';
            end if;
            -- Long enough to see: half a second after the last block.
            if saving_timer /= 0 then
                saving_timer <= saving_timer-1;
            end if;
            if mc_request = '1' and mc_write = '1' then
                saving_timer <= (others => '1');
            end if;
            if console_reset = '1' then
                shell <= '0';
                saving_timer <= (others => '0');
            end if;
        end if;
    end process;

    boot_failed <= '1' when load_failed = '1' or card_problem /= 0 else '0';
    boot_leds <= "00" & card_problem when boot_failed = '1' else load_progress;
    low_leds <= "00" & saving & '1' when mc_present = '1' else std_logic_vector(post(3 downto 0));
    led <= '1' & shell & not blank & late & low_leds when loaded = '1' else
           '0' & boot_failed & initialized & usb_connected & std_logic_vector(boot_leds);
end architecture;
