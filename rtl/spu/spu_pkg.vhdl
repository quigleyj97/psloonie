library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package spu_pkg is
    subtype s16 is signed(15 downto 0);
    subtype u16 is unsigned(15 downto 0);
    type s16_array is array(natural range <>) of s16;
    type u16_array is array(natural range <>) of u16;
    type integers is array(natural range <>) of integer;

    function clamp16(a : signed) return s16;

    -- A product with a volume, where 8000h is 1.
    function scaled(product : signed(31 downto 0)) return signed;
end package;

package body spu_pkg is
    function clamp16(a : signed) return s16 is
        alias aa        : signed(a'length-1 downto 0) is a;
        variable fits   : boolean := true;
    begin
        for i in aa'left - 1 downto 15 loop
            if aa(i) /= aa(aa'left) then
                fits := false;
            end if;
        end loop;
        if fits then
            return aa(15 downto 0);
        end if;
        if aa(aa'left) = '0' then
            return to_signed(32767, 16);
        end if;
        return to_signed(-32768, 16);
    end function;

    function scaled(product : signed(31 downto 0)) return signed is
    begin
        return resize(shift_right(product, 15), 20);
    end function;
end package body;
