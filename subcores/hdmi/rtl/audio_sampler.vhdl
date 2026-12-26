library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity audio_sampler is
    generic (
        pixel_clock_frequency: positive := 25_000_000;
        audio_sample_rate: positive := 48_000
    );
    port (
        audio_clock: in std_ulogic;
        audio_left: in std_ulogic_vector(15 downto 0);
        audio_right: in std_ulogic_vector(15 downto 0);
        pixel_clock: in std_ulogic;
        sample_valid: out std_ulogic := '0';
        sample_left: out std_ulogic_vector(15 downto 0) := (others => '0');
        sample_right: out std_ulogic_vector(15 downto 0) := (others => '0')
    );
end audio_sampler;

architecture rtl of audio_sampler is
    -- The log2 of the averaging window: the largest power of two pixel
    -- clocks that fits in the shortest time between samples
    function floor_log2(pixel_clocks: positive) return natural is
        variable bits: natural := 0;
    begin
        while 2 ** (bits + 1) <= pixel_clocks loop
            bits := bits + 1;
        end loop;
        return bits;
    end function;
    constant WINDOW_BITS: natural := floor_log2(pixel_clock_frequency / audio_sample_rate);
    constant WINDOW: positive := 2 ** WINDOW_BITS;

    -- #region Audio clock domain
    signal request: std_ulogic := '0';
    signal held_left: std_ulogic_vector(15 downto 0) := (others => '0');
    signal held_right: std_ulogic_vector(15 downto 0) := (others => '0');
    signal acknowledge_sync: std_ulogic_vector(1 downto 0) := (others => '0');
    -- #endregion

    -- #region Pixel clock domain
    signal request_sync: std_ulogic_vector(1 downto 0) := (others => '0');
    signal acknowledge: std_ulogic := '0';
    signal level_left: signed(15 downto 0) := (others => '0');
    signal level_right: signed(15 downto 0) := (others => '0');
    -- Counts `audio_sample_rate` per pixel clock, wrapping at
    -- `pixel_clock_frequency` when a sample is due
    signal phase: natural range 0 to pixel_clock_frequency - 1 := 0;
    signal sum_left: signed(15 + WINDOW_BITS downto 0) := (others => '0');
    signal sum_right: signed(15 + WINDOW_BITS downto 0) := (others => '0');
    signal window_count: natural range 0 to WINDOW := 0;
    -- #endregion
begin
    copy: process(audio_clock)
    begin
        if rising_edge(audio_clock) then
            acknowledge_sync <= acknowledge & acknowledge_sync(1);
            if acknowledge_sync(0) = request then
                held_left <= audio_left;
                held_right <= audio_right;
                request <= not request;
            end if;
        end if;
    end process copy;

    take: process(pixel_clock)
    begin
        if rising_edge(pixel_clock) then
            request_sync <= request & request_sync(1);
            if request_sync(0) /= acknowledge then
                level_left <= signed(held_left);
                level_right <= signed(held_right);
                acknowledge <= request_sync(0);
            end if;
        end if;
    end process take;

    average: process(pixel_clock)
    begin
        if rising_edge(pixel_clock) then
            if phase >= pixel_clock_frequency - audio_sample_rate then
                phase <= phase + audio_sample_rate - pixel_clock_frequency;
                -- The window is complete: divide by its length, and start
                -- the next with this pixel clock's level
                sample_valid <= '1';
                sample_left <= std_ulogic_vector(sum_left(15 + WINDOW_BITS downto WINDOW_BITS));
                sample_right <= std_ulogic_vector(sum_right(15 + WINDOW_BITS downto WINDOW_BITS));
                sum_left <= resize(level_left, sum_left'length);
                sum_right <= resize(level_right, sum_right'length);
                window_count <= 1;
            else
                phase <= phase + audio_sample_rate;
                sample_valid <= '0';
                if window_count < WINDOW then
                    sum_left <= sum_left + level_left;
                    sum_right <= sum_right + level_right;
                    window_count <= window_count + 1;
                end if;
            end if;
        end if;
    end process average;
end rtl;
