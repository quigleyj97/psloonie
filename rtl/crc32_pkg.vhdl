library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The CRC-32 of zlib. Start with all ones, and invert the result.
package crc32_pkg is
    function crc32_byte(crc : unsigned(31 downto 0); octet : unsigned(7 downto 0)) return unsigned;
end package;

package body crc32_pkg is
    function crc32_byte(crc : unsigned(31 downto 0); octet : unsigned(7 downto 0)) return unsigned is
        variable next_crc : unsigned(31 downto 0) := crc xor resize(octet,32);
    begin
        for i in 0 to 7 loop
            if next_crc(0) = '1' then
                next_crc := shift_right(next_crc,1) xor x"edb88320";
            else
                next_crc := shift_right(next_crc,1);
            end if;
        end loop;
        return next_crc;
    end function;
end package body;
