library ieee;
use ieee.std_logic_1164.all;

entity video_timing is
    generic (
        h_active: positive := 640;
        h_front_porch: natural := 16;
        h_sync: positive := 96;
        h_back_porch: natural := 48;
        v_active: positive := 480;
        v_front_porch: natural := 10;
        v_sync: positive := 2;
        v_back_porch: natural := 33;
        positive_sync: boolean := false
    );
    port (
        pixel_clock: in std_ulogic;
        x: out natural range 0 to h_active + h_front_porch + h_sync + h_back_porch - 1 := 0;
        y: out natural range 0 to v_active + v_front_porch + v_sync + v_back_porch - 1 := 0;
        hsync: out std_ulogic;
        vsync: out std_ulogic;
        data_enable: out std_ulogic
    );
end video_timing;

architecture rtl of video_timing is
    constant H_TOTAL: positive := h_active + h_front_porch + h_sync + h_back_porch;
    constant V_TOTAL: positive := v_active + v_front_porch + v_sync + v_back_porch;
    constant H_SYNC_START: natural := h_active + h_front_porch;
    constant V_SYNC_FIRST: natural := v_active - 1 + v_front_porch;
    constant V_SYNC_LAST: natural := V_SYNC_FIRST + v_sync;

    function active_level(positive_polarity: boolean) return std_ulogic is
    begin
        if positive_polarity then
            return '1';
        else
            return '0';
        end if;
    end function;
    constant SYNC_ACTIVE: std_ulogic := active_level(positive_sync);

    signal x_count: natural range 0 to H_TOTAL - 1 := 0;
    signal y_count: natural range 0 to V_TOTAL - 1 := 0;
begin
    counters: process(pixel_clock)
    begin
        if rising_edge(pixel_clock) then
            if x_count = H_TOTAL - 1 then
                x_count <= 0;
                if y_count = V_TOTAL - 1 then
                    y_count <= 0;
                else
                    y_count <= y_count + 1;
                end if;
            else
                x_count <= x_count + 1;
            end if;
        end if;
    end process counters;

    decode: process(x_count, y_count)
        variable in_hsync: boolean;
        variable in_vsync: boolean;
    begin
        in_hsync := x_count >= H_SYNC_START and x_count < H_SYNC_START + h_sync;
        -- VSYNC starts and ends at the HSYNC leading edge, partway along a
        -- line
        if y_count = V_SYNC_FIRST then
            in_vsync := x_count >= H_SYNC_START;
        elsif y_count = V_SYNC_LAST then
            in_vsync := x_count < H_SYNC_START;
        else
            in_vsync := y_count > V_SYNC_FIRST and y_count < V_SYNC_LAST;
        end if;

        if in_hsync then
            hsync <= SYNC_ACTIVE;
        else
            hsync <= not SYNC_ACTIVE;
        end if;
        if in_vsync then
            vsync <= SYNC_ACTIVE;
        else
            vsync <= not SYNC_ACTIVE;
        end if;
        if x_count < h_active and y_count < v_active then
            data_enable <= '1';
        else
            data_enable <= '0';
        end if;
    end process decode;

    x <= x_count;
    y <= y_count;
end rtl;
