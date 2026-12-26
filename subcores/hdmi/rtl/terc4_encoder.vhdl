library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity terc4_encoder is
    port (
        tmds_clock: in std_ulogic;
        data: in std_ulogic_vector(3 downto 0);
        output_signal: out std_ulogic_vector(9 downto 0) := (others => '0')
    );
end terc4_encoder;

architecture rtl of terc4_encoder is
    type code_t is array(0 to 15) of std_ulogic_vector(9 downto 0);
    -- The TERC4 character for each word, `q_out[9:0]`
    constant CODE: code_t := (
        "1010011100", "1001100011", "1011100100", "1011100010",
        "0101110001", "0100011110", "0110001110", "0100111100",
        "1011001100", "0100111001", "0110011100", "1011000110",
        "1010001110", "1001110001", "0101100011", "1011000011"
    );
begin
    process(tmds_clock)
    begin
        if rising_edge(tmds_clock) then
            output_signal <= CODE(to_integer(unsigned(data)));
        end if;
    end process;
end rtl;
