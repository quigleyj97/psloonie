library ieee;
use ieee.std_logic_1164.all;

entity packet_assembler is
    port (
        pixel_clock: in std_ulogic;
        in_packet: in std_ulogic;
        packet_character: in natural range 0 to 31;
        header: in std_ulogic_vector(23 downto 0);
        subpackets: in std_ulogic_vector(223 downto 0);
        header_bit: out std_ulogic;
        channel_1: out std_ulogic_vector(3 downto 0);
        channel_2: out std_ulogic_vector(3 downto 0)
    );
end packet_assembler;

architecture rtl of packet_assembler is
    constant HEADER_DATA: natural := 24;
    constant SUBPACKET_DATA: natural := 28;

    --! One step of the division by G(x): the remainder after one more bit
    function divide(remainder: std_ulogic_vector(7 downto 0); data_bit: std_ulogic) return std_ulogic_vector is
        variable shifted: std_ulogic_vector(7 downto 0);
    begin
        shifted := '0' & remainder(7 downto 1);
        if (remainder(0) xor data_bit) = '1' then
            return shifted xor "10000011";
        end if;
        return shifted;
    end function;

    --! The header's remainder so far
    signal header_parity: std_ulogic_vector(7 downto 0) := (others => '0');
    --! Each subpacket's remainder so far: subpacket `k`'s in bits `8k + 7`
    --! to `8k`
    signal subpacket_parity: std_ulogic_vector(31 downto 0) := (others => '0');
    signal header_index: natural range 0 to HEADER_DATA - 1;
    signal header_parity_index: natural range 0 to 7;
    signal subpacket_index: natural range 0 to SUBPACKET_DATA - 1;
    signal subpacket_parity_index: natural range 0 to 3;
begin
    -- The character's place in each part of the block, kept in range for
    -- the bits it doesn't index
    header_index <= packet_character when packet_character < HEADER_DATA else 0;
    header_parity_index <= packet_character - HEADER_DATA when packet_character >= HEADER_DATA else 0;
    subpacket_index <= packet_character when packet_character < SUBPACKET_DATA else 0;
    subpacket_parity_index <= packet_character - SUBPACKET_DATA when packet_character >= SUBPACKET_DATA else 0;

    outputs: process(packet_character, header, subpackets, header_parity, subpacket_parity,
                     header_index, header_parity_index, subpacket_index, subpacket_parity_index)
    begin
        if packet_character < HEADER_DATA then
            header_bit <= header(header_index);
        else
            header_bit <= header_parity(header_parity_index);
        end if;
        for k in 0 to 3 loop
            if packet_character < SUBPACKET_DATA then
                channel_1(k) <= subpackets(56 * k + 2 * subpacket_index);
                channel_2(k) <= subpackets(56 * k + 2 * subpacket_index + 1);
            else
                channel_1(k) <= subpacket_parity(8 * k + 2 * subpacket_parity_index);
                channel_2(k) <= subpacket_parity(8 * k + 2 * subpacket_parity_index + 1);
            end if;
        end loop;
    end process outputs;

    remainders: process(pixel_clock)
        variable remainder: std_ulogic_vector(7 downto 0);
    begin
        if rising_edge(pixel_clock) then
            if in_packet = '0' or packet_character = 31 then
                -- Start the next packet from nothing
                header_parity <= (others => '0');
                subpacket_parity <= (others => '0');
            else
                if packet_character < HEADER_DATA then
                    header_parity <= divide(header_parity, header(header_index));
                end if;
                if packet_character < SUBPACKET_DATA then
                    for k in 0 to 3 loop
                        remainder := divide(subpacket_parity(8 * k + 7 downto 8 * k),
                                            subpackets(56 * k + 2 * subpacket_index));
                        remainder := divide(remainder, subpackets(56 * k + 2 * subpacket_index + 1));
                        subpacket_parity(8 * k + 7 downto 8 * k) <= remainder;
                    end loop;
                end if;
            end if;
        end if;
    end process remainders;
end rtl;
