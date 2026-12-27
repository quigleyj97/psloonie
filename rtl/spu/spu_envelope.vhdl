library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.spu_pkg.all;

-- One 44.1 kHz step of an envelope or volume sweep
--
-- The result comes three clocks after the inputs, which can change every clock.
entity spu_envelope is
    port (
        clk         : in std_logic;

        level       : in s16;
        counter     : in u16;
        -- Pass level and counter through unchanged.
        hold        : in std_logic;
        exponential : in std_logic;
        decreasing  : in std_logic;
        negative    : in std_logic;
        shift       : in unsigned(4 downto 0);
        step        : in unsigned(1 downto 0);

        new_level   : out s16;
        new_counter : out u16
    );
end entity;

architecture rtl of spu_envelope is
    signal step_1       : signed(17 downto 0);
    signal increment_1  : u16;
    signal level_1      : s16;
    signal counter_1    : u16;
    signal scale_1      : std_logic;
    signal down_1       : std_logic;
    signal negative_1   : std_logic;
    signal hold_1       : std_logic;

    signal step_2       : signed(17 downto 0);
    signal sum_2        : u16;
    signal level_2      : s16;
    signal counter_2    : u16;
    signal down_2       : std_logic;
    signal negative_2   : std_logic;
    signal hold_2       : std_logic;
begin
    process(clk)
        variable sh         : integer range 0 to 31;
        variable base       : signed(4 downto 0);
        variable size       : signed(17 downto 0);
        variable increment  : u16;
        variable product    : signed(33 downto 0);
        variable sum        : signed(17 downto 0);
    begin
        if rising_edge(clk) then
            sh := to_integer(shift);
            base := to_signed(7 - to_integer(step), 5);
            if (decreasing xor negative) = '1' then
                base := not base;
            end if;
            size := resize(base, 18);
            increment := x"8000";
            if sh < 11 then
                size := shift_left(size, 11 - sh);
            else
                increment := shift_right(increment, sh - 11);
            end if;
            -- An exponential rise slows to a quarter above 6000h.
            if exponential = '1' and decreasing = '0' and level > 16#6000# then
                if sh < 10 then
                    size := shift_right(size, 2);
                elsif sh = 10 then
                    size := shift_right(size, 1);
                    increment := shift_right(increment, 1);
                else
                    increment := shift_right(increment, 2);
                end if;
            end if;
            if increment = 0 then
                increment := x"0001";
            end if;
            step_1 <= size;
            increment_1 <= increment;
            level_1 <= level;
            counter_1 <= counter;
            scale_1 <= exponential and decreasing;
            down_1 <= decreasing;
            negative_1 <= negative;
            hold_1 <= hold;

            product := step_1 * level_1;
            if scale_1 = '1' then
                step_2 <= resize(shift_right(product, 15), 18);
            else
                step_2 <= step_1;
            end if;
            sum_2 <= counter_1 + increment_1;
            level_2 <= level_1;
            counter_2 <= counter_1;
            down_2 <= down_1;
            negative_2 <= negative_1;
            hold_2 <= hold_1;

            new_level <= level_2;
            new_counter <= counter_2;
            if hold_2 = '0' then
                new_counter <= sum_2;
                if sum_2(15) = '1' then
                    new_counter <= (others => '0');
                    sum := resize(level_2, 18) + step_2;
                    if down_2 = '1' and (sum < 0) /= (negative_2 = '1') then
                        -- A fall stops at zero, from either side.
                        sum := (others => '0');
                    end if;
                    new_level <= clamp16(sum);
                end if;
            end if;
        end if;
    end process;
end architecture;
