library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.spu_pkg.all;

-- The SPU's reverb unit
--
-- Each 44.1 kHz tick does one side, left first, so that each side runs at
-- 22.05 kHz. A 39-tap filter resamples the input and the output. The output of
-- one tick is for the mix of the next.
--
-- The work area should be in sound RAM, but is a block RAM copy of its top
-- 64 KiB here. Writes to sound RAM go to the copy too, but what the reverb unit
-- writes can't be read back, and work areas over 64 KiB overlap themselves.
entity spu_reverb is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        -- Writes to the SPU registers, by halfword.
        reg_we      : in std_logic_vector(1 downto 0);
        reg_addr    : in unsigned(9 downto 2);
        reg_data    : in unsigned(31 downto 0);
        -- When off, the unit runs but reads the work area where it would write.
        enable      : in std_logic;

        -- The input must hold while busy.
        start       : in std_logic;
        in_l        : in s16;
        in_r        : in s16;
        busy        : out std_logic;
        out_l       : out s16;
        out_r       : out s16;

        -- irq_hit is high for a clock when the unit reads or writes the 16 bits at
        -- irq_addr, in units of 8 bytes.
        irq_addr    : in u16;
        irq_hit     : out std_logic;

        -- Writes to the top 64 KiB of sound RAM.
        store       : in std_logic;
        store_addr  : in unsigned(15 downto 2);
        store_be    : in std_logic_vector(3 downto 0);
        store_data  : in unsigned(31 downto 0)
    );
end entity;

architecture rtl of spu_reverb is
    -- Registers from 1F801DC0h come in pairs, most of them for left and right.
    -- These are the first of each pair.
    subtype reg_index is integer range 0 to 31;
    constant D_APF          : reg_index := 0;
    constant V_IIR          : reg_index := 2;
    constant V_COMB         : reg_index := 3;
    constant V_WALL         : reg_index := 7;
    constant V_APF          : reg_index := 8;
    constant M_SAME         : reg_index := 10;
    constant M_COMB_1       : reg_index := 12;
    constant M_COMB_2       : reg_index := 14;
    constant D_SAME         : reg_index := 16;
    constant M_DIFF         : reg_index := 18;
    constant M_COMB_3       : reg_index := 20;
    constant M_COMB_4       : reg_index := 22;
    constant D_DIFF         : reg_index := 24;
    constant M_APF_1        : reg_index := 26;
    constant M_APF_2        : reg_index := 28;
    constant V_IN           : reg_index := 30;

    signal even_regs        : u16_array(0 to 15) := (others => (others => '0'));
    signal odd_regs         : u16_array(0 to 15) := (others => (others => '0'));
    signal reg              : u16;
    signal reg_select       : unsigned(4 downto 0);
    signal reg_volume       : s16;
    signal reg_offset       : unsigned(18 downto 0);
    signal area_start       : unsigned(18 downto 0);

    -- The filter's odd taps are zero but for the one in the centre.
    constant EVEN_TAPS      : integers(0 to 19) := (
        -16#0001#,  16#0002#, -16#000a#,  16#0023#, -16#0067#,
         16#010a#, -16#0268#,  16#0534#, -16#0b90#,  16#2806#,
         16#2806#, -16#0b90#,  16#0534#, -16#0268#,  16#010a#,
        -16#0067#,  16#0023#, -16#000a#,  16#0002#, -16#0001#
    );
    constant CENTRE_TAP     : s16 := x"4000";

    type states is (s_clear, s_idle, s_filter_in, s_drain_in, s_gain,
                    s_iir_last, s_iir_source, s_iir_wall, s_iir_sum, s_iir_store,
                    s_comb_read, s_comb_scale, s_comb_sum,
                    s_apf_delay, s_apf_read, s_apf_scale, s_apf_store, s_apf_feed, s_apf_sum,
                    s_filter_out, s_drain_out, s_wait, s_write);
    signal state            : states;
    -- Where s_wait and s_write go on.
    signal after_wait       : states;
    signal side             : std_logic;
    -- The second of the two reflections, or of the two all-pass filters.
    signal second           : std_logic;
    signal comb             : unsigned(1 downto 0);
    signal tap              : unsigned(4 downto 0);
    signal filtering        : std_logic_vector(1 downto 0);

    -- The newest inputs of both sides, and outputs of each side.
    type input_ram is array(0 to 63) of signed(31 downto 0);
    signal inputs           : input_ram;
    signal input_we         : std_logic;
    signal input_wa         : unsigned(5 downto 0);
    signal input_wd         : signed(31 downto 0);
    signal input_ra         : unsigned(5 downto 0);
    signal input_rd         : signed(31 downto 0);
    signal input_next       : unsigned(5 downto 0);
    signal outputs          : s16_array(0 to 63);
    signal output_we        : std_logic;
    signal output_wa        : unsigned(5 downto 0);
    signal output_wd        : s16;
    signal output_ra        : unsigned(5 downto 0);
    signal output_rd        : s16;
    signal output_next      : unsigned(4 downto 0);

    signal factor_a         : s16;
    signal factor_b         : s16;
    signal product          : signed(31 downto 0);
    signal filter_sum       : signed(33 downto 0);
    signal input            : s16;
    signal last             : s16;
    signal delay            : unsigned(18 downto 0);
    signal delayed          : s16;
    signal value            : s16;
    signal comb_total       : signed(19 downto 0);

    -- The work area, as even and odd halfwords. position is the byte address
    -- in sound RAM that the registers are relative to.
    signal position         : unsigned(18 downto 0);
    signal area_even        : u16_array(0 to 16383);
    signal area_odd         : u16_array(0 to 16383);
    signal area_addr        : unsigned(18 downto 1);
    signal area_access      : std_logic;
    signal area_wa          : unsigned(13 downto 0);
    signal area_wd          : s16;
    signal area_rd          : s16;
    signal even_we          : std_logic;
    signal even_wd          : u16;
    signal even_rd          : u16;
    signal odd_we           : std_logic;
    signal odd_wd           : u16;
    signal odd_rd           : u16;

begin
    busy <= '1' when state /= s_idle or start = '1' else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if reg_we(0) = '1' and reg_addr(9 downto 6) = "0111" then
                even_regs(to_integer(reg_addr(5 downto 2))) <= reg_data(15 downto 0);
            end if;
            if reg_we(1) = '1' and reg_addr(9 downto 6) = "0111" then
                odd_regs(to_integer(reg_addr(5 downto 2))) <= reg_data(31 downto 16);
            end if;
        end if;
    end process;

    -- The register each state uses.
    process(all)
        function pair(first : reg_index; right : std_logic) return unsigned is
        begin
            return to_unsigned(first / 2, 4) & right;
        end function;
    begin
        reg_select <= pair(V_IN, side);
        case state is
            when s_iir_last | s_iir_store =>
                if second = '0' then
                    reg_select <= pair(M_SAME, side);
                else
                    reg_select <= pair(M_DIFF, side);
                end if;
            when s_iir_source =>
                if second = '0' then
                    reg_select <= pair(D_SAME, side);
                else
                    reg_select <= pair(D_DIFF, not side);
                end if;
            when s_iir_wall =>
                reg_select <= to_unsigned(V_WALL, 5);
            when s_iir_sum =>
                reg_select <= to_unsigned(V_IIR, 5);
            when s_comb_read =>
                case comb is
                    when "00" => reg_select <= pair(M_COMB_1, side);
                    when "01" => reg_select <= pair(M_COMB_2, side);
                    when "10" => reg_select <= pair(M_COMB_3, side);
                    when others => reg_select <= pair(M_COMB_4, side);
                end case;
            when s_comb_scale =>
                reg_select <= V_COMB + resize(comb, 5);
            when s_apf_delay =>
                reg_select <= pair(D_APF, second);
            when s_apf_read | s_apf_store =>
                if second = '0' then
                    reg_select <= pair(M_APF_1, side);
                else
                    reg_select <= pair(M_APF_2, side);
                end if;
            when s_apf_scale | s_apf_feed =>
                reg_select <= pair(V_APF, second);
            when others =>
                null;
        end case;
    end process;
    reg <= even_regs(to_integer(reg_select(4 downto 1))) when reg_select(0) = '0' else
           odd_regs(to_integer(reg_select(4 downto 1)));
    reg_volume <= signed(reg);
    reg_offset <= reg & "000";

    -- s_clear writes zeros to both histories.
    input_we <= '1' when state = s_clear or (state = s_idle and start = '1') else '0';
    input_wa <= input_next;
    input_wd <= (others => '0') when state = s_clear else in_l & in_r;
    -- Oldest first: the even taps, with the centre one after the first ten.
    input_ra <= input_next - 38 + (tap & '0') when tap < 10 else
                input_next - 19 when tap = 10 else
                input_next - 40 + (tap & '0');
    input_rd <= inputs(to_integer(input_ra));

    output_we <= '1' when state = s_clear or (state = s_apf_sum and second = '1') else '0';
    output_wa <= input_next when state = s_clear else side & output_next;
    output_wd <= (others => '0') when state = s_clear else clamp16(scaled(product) + delayed);
    -- In s_drain_out, the middle of the other side's newest twenty. The left
    -- side already has its output for this pair of ticks when the right one runs.
    output_ra <= side & (output_next - 19 + tap) when state = s_filter_out else
                 '1' & (output_next - 10) when side = '0' else
                 '0' & (output_next - 9);
    output_rd <= outputs(to_integer(output_ra));

    process(clk)
    begin
        if rising_edge(clk) then
            if input_we = '1' then
                inputs(to_integer(input_wa)) <= input_wd;
            end if;
            if output_we = '1' then
                outputs(to_integer(output_wa)) <= output_wd;
            end if;
        end if;
    end process;

    -- The CPU and DMA write first; s_write waits for them.
    area_wa <= store_addr when store = '1' else area_addr(15 downto 2);
    even_we <= store_be(0) when store = '1' else
               '1' when state = s_write and area_addr(1) = '0' else '0';
    odd_we <= store_be(2) when store = '1' else
              '1' when state = s_write and area_addr(1) = '1' else '0';
    even_wd <= store_data(15 downto 0) when store = '1' else unsigned(area_wd);
    odd_wd <= store_data(31 downto 16) when store = '1' else unsigned(area_wd);
    area_rd <= signed(even_rd) when area_addr(1) = '0' else signed(odd_rd);

    process(clk)
    begin
        if rising_edge(clk) then
            if even_we = '1' then
                area_even(to_integer(area_wa)) <= even_wd;
            end if;
            if odd_we = '1' then
                area_odd(to_integer(area_wa)) <= odd_wd;
            end if;
            even_rd <= area_even(to_integer(area_addr(15 downto 2)));
            odd_rd <= area_odd(to_integer(area_addr(15 downto 2)));
        end if;
    end process;

    irq_hit <= area_access when area_addr = irq_addr & "00" else '0';

    process(clk)
        variable v          : s16;
        variable following  : unsigned(18 downto 0);

        -- Go to a byte offset from position. Past the end of sound RAM, the
        -- work area starts again.
        procedure address(offset : unsigned(18 downto 0)) is
            variable a      : unsigned(19 downto 0);
        begin
            a := resize(position, 20) + offset;
            if a(19) = '1' then
                a := a + area_start;
            end if;
            area_addr <= a(18 downto 1);
            area_access <= '1';
        end procedure;

        -- area_rd has the halfword in next_state.
        procedure read(offset : unsigned(18 downto 0); next_state : states) is
        begin
            address(offset);
            after_wait <= next_state;
            state <= s_wait;
        end procedure;

        procedure write(offset : unsigned(18 downto 0); data : s16; next_state : states) is
        begin
            address(offset);
            area_wd <= data;
            after_wait <= next_state;
            if enable = '1' then
                state <= s_write;
            else
                state <= s_wait;
            end if;
        end procedure;

        -- product has the result in next_state.
        procedure multiply(a, b : s16; next_state : states) is
        begin
            factor_a <= a;
            factor_b <= b;
            after_wait <= next_state;
            state <= s_wait;
        end procedure;
    begin
        if rising_edge(clk) then
            area_access <= '0';
            product <= factor_a * factor_b;
            filtering <= filtering(0) & '0';
            if filtering(1) = '1' then
                filter_sum <= filter_sum + product;
            end if;

            case state is
                when s_clear =>
                    input_next <= input_next + 1;
                    if input_next = 63 then
                        state <= s_idle;
                    end if;
                when s_idle =>
                    tap <= (others => '0');
                    filter_sum <= (others => '0');
                    comb_total <= (others => '0');
                    if start = '1' then
                        state <= s_filter_in;
                    end if;
                when s_wait =>
                    state <= after_wait;
                when s_write =>
                    if store = '0' then
                        state <= after_wait;
                    end if;

                -- Input
                when s_filter_in =>
                    if side = '0' then
                        factor_a <= input_rd(31 downto 16);
                    else
                        factor_a <= input_rd(15 downto 0);
                    end if;
                    if tap < 10 then
                        factor_b <= to_signed(EVEN_TAPS(to_integer(tap)), 16);
                    elsif tap = 10 then
                        factor_b <= CENTRE_TAP;
                    else
                        factor_b <= to_signed(EVEN_TAPS(to_integer(tap) - 1), 16);
                    end if;
                    filtering(0) <= '1';
                    tap <= tap + 1;
                    if tap = 20 then
                        state <= s_drain_in;
                    end if;
                when s_drain_in =>
                    if filtering = "00" then
                        input_next <= input_next + 1;
                        multiply(clamp16(shift_right(filter_sum, 15)), reg_volume, s_gain);
                    end if;
                when s_gain =>
                    input <= clamp16(scaled(product));
                    state <= s_iir_last;

                -- Reflections, from the same side and then the other one:
                -- [m] = (input + [d]*vWALL - [m-2])*vIIR + [m-2]
                when s_iir_last =>
                    read(reg_offset - 2, s_iir_source);
                when s_iir_source =>
                    last <= area_rd;
                    read(reg_offset, s_iir_wall);
                when s_iir_wall =>
                    multiply(area_rd, reg_volume, s_iir_sum);
                when s_iir_sum =>
                    multiply(clamp16(input + scaled(product) - last), reg_volume, s_iir_store);
                when s_iir_store =>
                    second <= not second;
                    if second = '0' then
                        write(reg_offset, clamp16(scaled(product) + last), s_iir_last);
                    else
                        write(reg_offset, clamp16(scaled(product) + last), s_comb_read);
                    end if;

                -- The sum of four echoes
                when s_comb_read =>
                    read(reg_offset, s_comb_scale);
                when s_comb_scale =>
                    multiply(area_rd, reg_volume, s_comb_sum);
                when s_comb_sum =>
                    comb_total <= comb_total + scaled(product);
                    value <= clamp16(comb_total + scaled(product));
                    comb <= comb + 1;
                    if comb = 3 then
                        state <= s_apf_delay;
                    else
                        state <= s_comb_read;
                    end if;

                -- All-pass filters:
                -- [m] = value - [m-d]*v, then value = [m]*v + [m-d]
                when s_apf_delay =>
                    delay <= reg_offset;
                    state <= s_apf_read;
                when s_apf_read =>
                    read(reg_offset - delay, s_apf_scale);
                when s_apf_scale =>
                    delayed <= area_rd;
                    multiply(area_rd, reg_volume, s_apf_store);
                when s_apf_store =>
                    v := clamp16(value - scaled(product));
                    value <= v;
                    write(reg_offset, v, s_apf_feed);
                when s_apf_feed =>
                    multiply(value, reg_volume, s_apf_sum);
                when s_apf_sum =>
                    value <= clamp16(scaled(product) + delayed);
                    tap <= (others => '0');
                    filter_sum <= (others => '0');
                    second <= not second;
                    if second = '0' then
                        state <= s_apf_delay;
                    else
                        state <= s_filter_out;
                    end if;

                -- Output: a value between this side's middle two, and the one
                -- the other side had.
                when s_filter_out =>
                    factor_a <= output_rd;
                    factor_b <= to_signed(EVEN_TAPS(to_integer(tap)), 16);
                    filtering(0) <= '1';
                    tap <= tap + 1;
                    if tap = 19 then
                        state <= s_drain_out;
                    end if;
                when s_drain_out =>
                    if filtering = "00" then
                        if side = '0' then
                            out_l <= clamp16(shift_right(filter_sum, 14));
                            out_r <= output_rd;
                        else
                            out_l <= output_rd;
                            out_r <= clamp16(shift_right(filter_sum, 14));
                            output_next <= output_next + 1;
                            following := position + 2;
                            following(0) := '0';
                            if following < area_start then
                                following := area_start;
                            end if;
                            position <= following;
                        end if;
                        side <= not side;
                        state <= s_idle;
                    end if;
            end case;

            -- Writing ESA also moves the position.
            if reg_we(1) = '1' and reg_addr = x"68" then
                area_start <= reg_data(31 downto 16) & "000";
                position <= reg_data(31 downto 16) & "000";
            end if;
            if reset = '1' then
                state <= s_clear;
                input_next <= (others => '0');
                output_next <= (others => '0');
                side <= '0';
                second <= '0';
                comb <= (others => '0');
                filtering <= (others => '0');
                area_start <= (others => '0');
                position <= (others => '0');
                out_l <= (others => '0');
                out_r <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
