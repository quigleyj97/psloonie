library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- 640x480p HDMI output with 48 kHz stereo sound, on the ECP5's DDR outputs.
-- Needs a 25 MHz pixel clock and a 125 MHz shift clock in phase with it.
entity video is
    port (
        pixel_clk   : in std_logic;
        shift_clk   : in std_logic;

        -- The pixel at h, v. color is R, G, B with eight bits each. It shows
        -- as black while active is low, without interrupting the signal.
        h           : out unsigned(9 downto 0);
        v           : out unsigned(9 downto 0);
        active      : in std_logic;
        color       : in unsigned(23 downto 0);

        -- Signed samples. Silent during audio_reset.
        audio_clk   : in std_logic;
        audio_reset : in std_logic;
        left        : in unsigned(15 downto 0);
        right       : in unsigned(15 downto 0);

        -- Blue, green, red, clock
        gpdi_dp     : out std_logic_vector(3 downto 0)
    );
end entity;

architecture rtl of video is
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

    signal x            : natural range 0 to 799;
    signal y            : natural range 0 to 524;
    signal pixel        : unsigned(23 downto 0);
    signal audio_left   : unsigned(15 downto 0);
    signal audio_right  : unsigned(15 downto 0);
    signal lane_bits    : std_logic_vector(7 downto 0);
begin
    h <= to_unsigned(x,10);
    v <= to_unsigned(y,10);
    pixel <= color when active = '1' else (others => '0');
    -- The sampler has no reset, so it also takes samples during audio_reset.
    audio_left <= left when audio_reset = '0' else (others => '0');
    audio_right <= right when audio_reset = '0' else (others => '0');

    encoder : entity work.hdmi_controller
        port map (
            pixel_clock => pixel_clk,
            shift_clock => shift_clk,
            video_data  => std_logic_vector(pixel),
            x           => x,
            y           => y,
            audio_clock => audio_clk,
            audio_left  => std_logic_vector(audio_left),
            audio_right => std_logic_vector(audio_right),
            lane_bits   => lane_bits
        );

    lanes : for i in 0 to 3 generate
        serializer : component ODDRX1F
            port map (
                SCLK    => shift_clk,
                RST     => '0',
                D0      => lane_bits(2*i),
                D1      => lane_bits(2*i+1),
                Q       => gpdi_dp(i)
            );
    end generate;
end architecture;
