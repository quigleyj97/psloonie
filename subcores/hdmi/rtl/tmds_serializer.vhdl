library ieee;
use ieee.std_logic_1164.all;

entity tmds_serializer is
    port (
        pixel_clock: in std_ulogic;
        shift_clock: in std_ulogic;
        characters: in std_ulogic_vector(29 downto 0);
        lane_bits: out std_ulogic_vector(7 downto 0)
    );
end tmds_serializer;

architecture rtl of tmds_serializer is
    constant CLOCK_CHARACTER: std_ulogic_vector(9 downto 0) := "0000011111";
    signal pixel_toggle: std_ulogic := '0';
    signal toggle_sync: std_ulogic_vector(2 downto 0) := (others => '0');
    signal load: std_ulogic;
    signal shift_register: std_ulogic_vector(39 downto 0) := (others => '0');
begin
    toggle: process(pixel_clock)
    begin
        if rising_edge(pixel_clock) then
            pixel_toggle <= not pixel_toggle;
        end if;
    end process toggle;

    load <= toggle_sync(1) xor toggle_sync(0);

    shift: process(shift_clock)
    begin
        if rising_edge(shift_clock) then
            toggle_sync <= pixel_toggle & toggle_sync(2 downto 1);
            if load = '1' then
                shift_register <= CLOCK_CHARACTER & characters;
            else
                for lane in 0 to 3 loop
                    shift_register(10 * lane + 9 downto 10 * lane) <=
                        "00" & shift_register(10 * lane + 9 downto 10 * lane + 2);
                end loop;
            end if;
        end if;
    end process shift;

    outputs: process(shift_register)
    begin
        for lane in 0 to 3 loop
            lane_bits(2 * lane + 1 downto 2 * lane) <= shift_register(10 * lane + 1 downto 10 * lane);
        end loop;
    end process outputs;
end rtl;
