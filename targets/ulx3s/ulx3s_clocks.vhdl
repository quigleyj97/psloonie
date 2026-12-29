library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The clocks of the ULX3S, from its 25 MHz oscillator.
entity ulx3s_clocks is
    port (
        clk_25mhz   : in std_logic;

        -- 35 MHz for the console and 105 MHz for the SDRAM controller, in phase.
        clk         : out std_logic;
        mem_clk     : out std_logic;
        -- 105 MHz for the SDRAM chip, ahead of mem_clk.
        chip_clk    : out std_logic;
        -- 25 MHz and 125 MHz for HDMI, in phase.
        pixel_clk   : out std_logic;
        shift_clk   : out std_logic;

        -- On clk. All clocks are ready to use.
        locked      : out std_logic
    );
end entity;

architecture rtl of ulx3s_clocks is
    -- Lattice primitive. The divisors count from 1 and CPHASE from 0.
    component EHXPLLL
        generic (
            PLLRST_ENA          : string := "DISABLED";
            INTFB_WAKE          : string := "DISABLED";
            STDBY_ENABLE        : string := "DISABLED";
            DPHASE_SOURCE       : string := "DISABLED";
            OUTDIVIDER_MUXA     : string := "DIVA";
            OUTDIVIDER_MUXB     : string := "DIVB";
            OUTDIVIDER_MUXC     : string := "DIVC";
            OUTDIVIDER_MUXD     : string := "DIVD";
            FEEDBK_PATH         : string := "CLKOP";
            CLKI_DIV            : integer;
            CLKFB_DIV           : integer;
            CLKOP_ENABLE        : string := "ENABLED";
            CLKOP_DIV           : integer;
            CLKOP_CPHASE        : integer;
            CLKOP_FPHASE        : integer := 0;
            CLKOS_ENABLE        : string := "ENABLED";
            CLKOS_DIV           : integer;
            CLKOS_CPHASE        : integer;
            CLKOS_FPHASE        : integer := 0;
            CLKOS3_ENABLE       : string := "DISABLED";
            CLKOS3_DIV          : integer := 1;
            CLKOS3_CPHASE       : integer := 0;
            CLKOS3_FPHASE       : integer := 0
        );
        port (
            RST                 : in std_logic;
            STDBY               : in std_logic;
            CLKI                : in std_logic;
            CLKFB               : in std_logic;
            PHASESEL0           : in std_logic;
            PHASESEL1           : in std_logic;
            PHASEDIR            : in std_logic;
            PHASESTEP           : in std_logic;
            PHASELOADREG        : in std_logic;
            PLLWAKESYNC         : in std_logic;
            ENCLKOP             : in std_logic;
            CLKOP               : out std_logic;
            CLKOS               : out std_logic;
            CLKOS3              : out std_logic;
            LOCK                : out std_logic
        );
    end component;

    -- The analog settings of ecppll. Without them nextpnr sets these to zero.
    attribute ICP_CURRENT           : string;
    attribute LPF_RESISTOR          : string;
    attribute MFG_ENABLE_FILTEROPAMP: string;
    attribute MFG_GMCREF_SEL        : string;
    attribute ICP_CURRENT of console_pll : label is "12";
    attribute LPF_RESISTOR of console_pll : label is "8";
    attribute MFG_ENABLE_FILTEROPAMP of console_pll : label is "1";
    attribute MFG_GMCREF_SEL of console_pll : label is "2";
    attribute ICP_CURRENT of video_pll : label is "12";
    attribute LPF_RESISTOR of video_pll : label is "8";
    attribute MFG_ENABLE_FILTEROPAMP of video_pll : label is "1";
    attribute MFG_GMCREF_SEL of video_pll : label is "2";

    -- How far chip_clk goes ahead, in eighths of the 630 MHz VCO's period: 3.2 ns.
    -- This was the middle of the range in which reads worked on a v3.1.8 board,
    -- with the read data taken on the controller's first edge (tap 0).
    constant phase_steps    : natural := 16;
    signal steps_left       : natural range 0 to phase_steps := phase_steps;
    signal step_timer       : natural range 0 to 31 := 0;
    signal phase_step       : std_logic := '0';

    signal console_lock     : std_logic;
    signal video_lock       : std_logic;
    signal lock_sync        : std_logic_vector(1 downto 0) := "00";
begin
    console_pll : component EHXPLLL
        generic map (
            DPHASE_SOURCE   => "ENABLED",
            CLKI_DIV        => 5,
            CLKFB_DIV       => 21,
            CLKOP_DIV       => 6,
            CLKOP_CPHASE    => 2,
            CLKOS_DIV       => 18,
            CLKOS_CPHASE    => 2,
            CLKOS3_ENABLE   => "ENABLED",
            CLKOS3_DIV      => 6,
            CLKOS3_CPHASE   => 2
        )
        port map (
            RST             => '0',
            STDBY           => '0',
            CLKI            => clk_25mhz,
            CLKFB           => mem_clk,
            -- Steps move CLKOS3, ahead.
            PHASESEL0       => '0',
            PHASESEL1       => '1',
            PHASEDIR        => '1',
            PHASESTEP       => phase_step,
            PHASELOADREG    => '0',
            PLLWAKESYNC     => '0',
            ENCLKOP         => '0',
            CLKOP           => mem_clk,
            CLKOS           => clk,
            CLKOS3          => chip_clk,
            LOCK            => console_lock
        );

    video_pll : component EHXPLLL
        generic map (
            CLKI_DIV        => 1,
            CLKFB_DIV       => 5,
            CLKOP_DIV       => 5,
            CLKOP_CPHASE    => 2,
            CLKOS_DIV       => 25,
            CLKOS_CPHASE    => 2
        )
        port map (
            RST             => '0',
            STDBY           => '0',
            CLKI            => clk_25mhz,
            CLKFB           => shift_clk,
            PHASESEL0       => '0',
            PHASESEL1       => '0',
            PHASEDIR        => '1',
            PHASESTEP       => '1',
            PHASELOADREG    => '1',
            PLLWAKESYNC     => '0',
            ENCLKOP         => '0',
            CLKOP           => shift_clk,
            CLKOS           => pixel_clk,
            CLKOS3          => open,
            LOCK            => video_lock
        );

    process(clk)
    begin
        if rising_edge(clk) then
            lock_sync <= lock_sync(0) & (console_lock and video_lock);
            if step_timer /= 0 then
                step_timer <= step_timer-1;
            elsif lock_sync(1) = '1' and steps_left /= 0 then
                step_timer <= 31;
                steps_left <= steps_left-1;
            end if;
            -- The falling edge makes the step.
            phase_step <= '1' when step_timer >= 8 and step_timer < 24 else '0';
            locked <= '1' when lock_sync(1) = '1' and steps_left = 0 and step_timer = 0 else '0';
        end if;
    end process;
end architecture;
