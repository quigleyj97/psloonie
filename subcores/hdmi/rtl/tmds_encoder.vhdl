library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tmds_encoder is
    port (
        tmds_clock: in std_ulogic;
        video_data: in std_ulogic_vector(7 downto 0);
        control_data: in std_ulogic_vector(1 downto 0);
        video_data_enable: in std_ulogic;
        output_signal: out std_ulogic_vector(9 downto 0) := (others => '0')
    );
end tmds_encoder;

architecture rtl of tmds_encoder is
    component bit_counter
    port (
        input_data: in std_ulogic_vector(7 downto 0);
        count: out integer range 0 to 8
    );
    end component;

    function std_ulogic_to_signed(u: std_ulogic) return integer is
    begin
        if u = '1' then
            return 1;
        else
            return 0;
        end if;
    end function;

    for counter_input: bit_counter use entity work.bit_counter;
    for counter_balance: bit_counter use entity work.bit_counter;

    signal n_1s: integer range 0 to 8;
    signal video_data_wire: std_ulogic_vector(8 downto 0);
    signal n_1s_video_data: integer range 0 to 8;
    signal video_data_balance: signed(4 downto 0);
    signal dc_bias: signed(4 downto 0) := (others => '0');
begin
    counter_input: bit_counter port map (input_data => video_data, count => n_1s);
    counter_balance: bit_counter port map (input_data => video_data_wire(7 downto 0), count => n_1s_video_data);

    video_data_balance <= to_signed(n_1s_video_data, video_data_balance'length) - 4;

    encode_data: process(n_1s, video_data, video_data_wire)
        variable use_xnor_encoding: std_ulogic := '0';
    begin
        if (n_1s > 4) or ((n_1s = 4) and (video_data(0) = '0')) then
            use_xnor_encoding := '1';
        else
            use_xnor_encoding := '0';
        end if;
        for i in video_data_wire'range loop
            case i is
                when 0 => video_data_wire(0) <= video_data(0);
                when 8 => video_data_wire(8) <= not use_xnor_encoding;
                when others => video_data_wire(i) <= video_data_wire(i - 1) xor video_data(i) xor use_xnor_encoding;
            end case;
        end loop;
    end process encode_data;

    output_encoder: process(tmds_clock)
    begin
        if rising_edge(tmds_clock) then
            if video_data_enable = '0' then
                case control_data is
                    when "00" =>
                        output_signal <= "1101010100";
                    when "01" =>
                        output_signal <= "0010101011";
                    when "10" =>
                        output_signal <= "0101010100";
                    when "11" =>
                        output_signal <= "1010101011";
                    when others =>
                        output_signal <= (others => '-');
                end case;
                dc_bias <= to_signed(0, dc_bias'length);
            else
                if dc_bias = 0 or video_data_balance = 0 then
                    -- No disparity so far, or q_m is balanced: invert q_m
                    -- only to undo XNOR encoding
                    if video_data_wire(8) = '0' then
                        output_signal <= "10" & not video_data_wire(7 downto 0);
                        dc_bias <= dc_bias - video_data_balance;
                    else
                        output_signal <= "01" & video_data_wire(7 downto 0);
                        dc_bias <= dc_bias + video_data_balance;
                    end if;
                elsif (dc_bias(dc_bias'left) = '0' and video_data_balance(video_data_balance'left) = '0')
                   or (dc_bias(dc_bias'left) = '1' and video_data_balance(video_data_balance'left) = '1')
                then
                    -- q_m would add to the disparity, so invert it
                    output_signal <= '1' & video_data_wire(8) & not video_data_wire(7 downto 0);
                    dc_bias <= dc_bias + std_ulogic_to_signed(video_data_wire(8)) - video_data_balance;
                else
                    output_signal <= '0' & video_data_wire;
                    dc_bias <= dc_bias - std_ulogic_to_signed(not video_data_wire(8)) + video_data_balance;
                end if;
            end if;
        end if;
    end process output_encoder;
end rtl;
