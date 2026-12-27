library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- COP2, the geometry engine: its registers and a fixed-point pipeline.
entity gte is
    port (
        clk             : in std_logic;
        reset           : in std_logic;

        -- 0 to 31 are the data registers and 32 to 63 the control registers.
        sel             : in unsigned(5 downto 0);
        result          : out unsigned(31 downto 0);
        write_enable    : in std_logic;
        dst             : in unsigned(5 downto 0);
        wd              : in unsigned(31 downto 0);

        issue           : in std_logic;
        command         : in unsigned(24 downto 0);
        busy            : out std_logic
    );
end entity;

architecture rtl of gte is
    -- Register numbers
    constant r_v            : natural := 0;     -- XY and Z of three vertices
    constant r_rgbc         : natural := 6;
    constant r_otz          : natural := 7;
    constant r_ir0          : natural := 8;
    constant r_ir           : natural := 9;
    constant r_sxy          : natural := 12;
    constant r_sxyp         : natural := 15;    -- Writes push, reads give SXY2
    constant r_sz           : natural := 16;
    constant r_rgb          : natural := 20;
    constant r_mac0         : natural := 24;
    constant r_mac          : natural := 25;
    constant r_irgb         : natural := 28;    -- IR1 to IR3 as a 15-bit color
    constant r_orgb         : natural := 29;    -- The same, read only
    constant r_lzcs         : natural := 30;
    constant r_lzcr         : natural := 31;
    constant r_rotation     : natural := 32;
    constant r_translation  : natural := 37;
    constant r_light        : natural := 40;
    constant r_background   : natural := 45;
    constant r_color        : natural := 48;
    constant r_far_color    : natural := 53;
    constant r_ofx          : natural := 56;
    constant r_ofy          : natural := 57;
    constant r_h            : natural := 58;
    constant r_dqa          : natural := 59;
    constant r_dqb          : natural := 60;
    constant r_zsf3         : natural := 61;
    constant r_zsf4         : natural := 62;
    constant r_flag         : natural := 63;

    -- Bits of FLAG
    constant flag_ir1       : natural := 24;    -- IR2 and IR3 are below it
    constant flag_z         : natural := 18;
    constant flag_divide    : natural := 17;
    constant flag_sx        : natural := 14;
    constant flag_sy        : natural := 13;
    constant flag_errors    : unsigned(31 downto 0) := x"7f87e000";

    subtype op_t is unsigned(5 downto 0);
    constant op_rtps        : op_t := 6x"01";
    constant op_nclip       : op_t := 6x"06";
    constant op_op          : op_t := 6x"0c";
    constant op_dpcs        : op_t := 6x"10";
    constant op_intpl       : op_t := 6x"11";
    constant op_mvmva       : op_t := 6x"12";
    constant op_cc          : op_t := 6x"1c";
    constant op_sqr         : op_t := 6x"28";
    constant op_avsz3       : op_t := 6x"2d";
    constant op_avsz4       : op_t := 6x"2e";
    constant op_rtpt        : op_t := 6x"30";
    constant op_gpf         : op_t := 6x"3d";
    constant op_gpl         : op_t := 6x"3e";

    subtype half is signed(15 downto 0);
    subtype word is signed(31 downto 0);
    subtype wide is signed(44 downto 0);
    subtype axis is natural range 0 to 2;
    type half_array is array(natural range <>) of half;
    type word_array is array(natural range <>) of word;
    type wide_array is array(natural range <>) of wide;
    type difference_array is array(axis) of signed(32 downto 0);
    type register_array is array(0 to 63) of unsigned(31 downto 0);

    function low(a : unsigned(31 downto 0)) return half is
    begin
        return signed(a(15 downto 0));
    end function;

    function high(a : unsigned(31 downto 0)) return half is
    begin
        return signed(a(31 downto 16));
    end function;

    function outside(a : signed; lo, hi : integer) return boolean is
    begin
        -- GHDL zero-extends negative integers above 32bits, against IEEE spec,
        -- causing this comparison to fail to synthesize correctly. This will
        -- be fixed in an upcoming GHDL release
        -- cf. https://github.com/ghdl/ghdl/issues/3564
        return a < resize(to_signed(lo,32),a'length) or a > resize(to_signed(hi,32),a'length);
    end function;

    function clamp(a : signed; lo, hi : integer) return word is
    begin
        if a < resize(to_signed(lo,32),a'length) then
            return to_signed(lo,32);
        elsif a > resize(to_signed(hi,32),a'length) then
            return to_signed(hi,32);
        end if;
        return resize(a,32);
    end function;

    -- a*4096
    function scale_up(a : signed) return wide is
    begin
        return shift_left(resize(a,45),12);
    end function;

    function pack5(a : half) return unsigned is
    begin
        return unsigned(clamp(shift_right(a,7),0,31)(4 downto 0));
    end function;

    -- How many of the top bits are the same
    function leading(a : unsigned(31 downto 0)) return natural is
        variable count  : natural range 1 to 32;
    begin
        count := 32;
        for i in 0 to 30 loop
            if a(i) /= a(31) then
                count := 31-i;
            end if;
        end loop;
        return count;
    end function;

    signal r                : register_array;

    type states is (idle, operands, matrix, cue, difference, limit_delta, product, combine,
                    cross_product, cross_sub, modulate, vector, mac, color, divide, project, push,
                    clip, clip_sum, sum, average, limit_average);
    signal state            : states;
    signal cmd              : unsigned(19 downto 0);
    alias op                : unsigned(5 downto 0) is cmd(5 downto 0);
    alias lm                : std_logic is cmd(10);     -- IR1 to IR3 stop at 0
    alias cmd_translation   : unsigned(1 downto 0) is cmd(14 downto 13);
    alias cmd_vector        : unsigned(1 downto 0) is cmd(16 downto 15);
    alias cmd_matrix        : unsigned(1 downto 0) is cmd(18 downto 17);
    alias sf                : std_logic is cmd(19);     -- Results have a 12-bit fraction
    signal projection       : std_logic;
    -- The vertex RTPT is on
    signal vertex           : unsigned(1 downto 0);
    -- CC has applied the color matrix and is on its second pass through mac.
    signal color_pass       : std_logic;

    signal vector_sel       : unsigned(1 downto 0);
    signal matrix_sel       : unsigned(1 downto 0);
    signal translation_sel  : unsigned(1 downto 0);
    signal ir               : half_array(axis);

    -- Registered between their selection and the multipliers.
    signal matrix_in        : half_array(0 to 8);
    signal vector_in        : half_array(axis);
    signal translation_in   : word_array(axis);
    signal skip_x           : std_logic;

    signal accum            : wide_array(axis);
    signal value            : wide_array(axis);
    signal ir_min           : integer range -32768 to 0;
    signal z                : wide;

    signal dividend         : unsigned(32 downto 0);
    signal divisor          : unsigned(16 downto 0);
    signal remainder        : unsigned(16 downto 0);
    signal quotient         : unsigned(16 downto 0);
    signal bit_count        : natural range 0 to 16;
    signal scale            : signed(17 downto 0);
    signal sx               : wide;
    signal sy               : wide;
    signal depth            : wide;

    -- INTPL can interpolate signed geometry, not just RGB. Clamp the far color
    -- difference before multiplying by the 12-bit fraction.
    signal source           : half_array(axis);
    signal differences      : difference_array;
    signal wide_difference  : wide_array(axis);
    signal delta            : half_array(axis);
    signal products         : word_array(axis);

    signal positive         : word_array(axis);
    signal negative         : word_array(axis);

    -- Yosys shares the AVSZ multiplier with the vector state and muxes its
    -- inputs, so its operands are registered, and its product before MAC0 and
    -- OTZ.
    signal z_sum            : signed(18 downto 0);
    signal z_scale          : half;
    signal z_product        : signed(34 downto 0);
begin
    busy <= '1' when state /= idle else '0';

    process(all)
        variable n  : natural range 0 to 63;
    begin
        n := to_integer(sel);
        case n is
            when 1 | 3 | 5 | r_ir0 | r_ir to r_ir+2 | r_rotation+4 | r_light+4 | r_color+4
                 | r_h | r_dqa | r_zsf3 | r_zsf4 =>
                result <= unsigned(resize(low(r(n)),32));
            when r_otz | r_sz to r_sz+3 =>
                result <= x"0000" & r(n)(15 downto 0);
            when r_sxyp =>
                result <= r(r_sxy+2);
            when r_irgb | r_orgb =>
                result <= 17x"0" & pack5(ir(2)) & pack5(ir(1)) & pack5(ir(0));
            when r_lzcr =>
                result <= to_unsigned(leading(r(r_lzcs)),32);
            when r_flag =>
                result <= (or (r(r_flag) and flag_errors)) & r(r_flag)(30 downto 12) & x"000";
            when others =>
                result <= r(n);
        end case;
    end process;

    projection <= '1' when op = op_rtps or op = op_rtpt else '0';
    vector_sel <= vertex when projection = '1' else cmd_vector;
    matrix_sel <= "00" when projection = '1' else cmd_matrix;
    translation_sel <= "00" when projection = '1' else cmd_translation;

    ir_min <= 0 when lm = '1' else -32768;
    z <= shift_right(accum(2),12);

    divisor <= '0' & r(r_sz+3)(15 downto 0);
    remainder <= dividend(32 downto 16);
    scale <= signed('0' & quotient);

    axes : for i in axis generate
        ir(i) <= low(r(r_ir+i));
        value(i) <= shift_right(accum(i),12) when sf = '1' else accum(i);
        wide_difference(i) <= resize(differences(i),45) when sf = '1' else scale_up(differences(i));
    end generate;

    process(clk)
        variable first  : natural range 0 to 63;
    begin
        if rising_edge(clk) then
            case state is
                when idle =>
                    if write_enable = '1' then
                        case to_integer(dst) is
                            when r_sxyp =>
                                r(r_sxy) <= r(r_sxy+1);
                                r(r_sxy+1) <= r(r_sxy+2);
                                r(r_sxy+2) <= wd;
                            when r_irgb =>
                                for i in axis loop
                                    r(r_ir+i) <= 20x"0" & wd(5*i+4 downto 5*i) & "0000000";
                                end loop;
                            when others =>
                                -- r(to_integer(dst)) would hide the clock enables
                                -- from synthesis.
                                for i in r'range loop
                                    if dst = i then
                                        r(i) <= wd;
                                    end if;
                                end loop;
                        end case;
                    end if;
                    if issue = '1' then
                        r(r_flag) <= (others => '0');
                        cmd <= command(19 downto 0);
                        vertex <= "00";
                        color_pass <= '0';
                        case command(5 downto 0) is
                            when op_rtps | op_rtpt | op_mvmva =>
                                state <= operands;
                            when op_nclip =>
                                state <= clip;
                            when op_op =>
                                state <= cross_product;
                            when op_cc =>
                                -- It starts as an MVMVA with the color matrix,
                                -- the IR vector and the background color.
                                cmd_matrix <= "10";
                                cmd_vector <= "11";
                                cmd_translation <= "01";
                                state <= operands;
                            when op_dpcs | op_intpl =>
                                state <= cue;
                            when op_avsz3 | op_avsz4 =>
                                state <= sum;
                            when op_sqr | op_gpf | op_gpl =>
                                state <= vector;
                            when others =>
                                null;
                        end case;
                    end if;

                -- Matrix by vector, plus a translation
                when operands =>
                    case matrix_sel is
                        when "00" => first := r_rotation;
                        when "01" => first := r_light;
                        when others => first := r_color;
                    end case;
                    for i in matrix_in'range loop
                        if i mod 2 = 0 then
                            matrix_in(i) <= low(r(first+i/2));
                        else
                            matrix_in(i) <= high(r(first+i/2));
                        end if;
                    end loop;
                    case vector_sel is
                        when "11" =>
                            vector_in <= ir;
                        when others =>
                            first := r_v+2*to_integer(vector_sel);
                            vector_in <= (low(r(first)), high(r(first)), low(r(first+1)));
                    end case;
                    for i in axis loop
                        case translation_sel is
                            when "00" => translation_in(i) <= signed(r(r_translation+i));
                            when "01" => translation_in(i) <= signed(r(r_background+i));
                            when others => translation_in(i) <= (others => '0');
                        end case;
                    end loop;
                    -- The console loses the far color and the first column.
                    skip_x <= '1' when translation_sel = 2 else '0';
                    state <= matrix;
                when matrix =>
                    for i in axis loop
                        if skip_x = '1' then
                            accum(i) <= scale_up(translation_in(i))
                                        + matrix_in(3*i+1)*vector_in(1)
                                        + matrix_in(3*i+2)*vector_in(2);
                        else
                            accum(i) <= scale_up(translation_in(i))
                                        + matrix_in(3*i)*vector_in(0)
                                        + matrix_in(3*i+1)*vector_in(1)
                                        + matrix_in(3*i+2)*vector_in(2);
                        end if;
                    end loop;
                    state <= mac;

                -- Interpolation with the far color, by IR0
                when cue =>
                    for i in axis loop
                        if op = op_dpcs then
                            source(i) <= signed(unsigned'(x"0" & r(r_rgbc)(8*i+7 downto 8*i) & x"0"));
                        else
                            source(i) <= ir(i);
                        end if;
                    end loop;
                    state <= difference;
                when difference =>
                    for i in axis loop
                        differences(i) <= resize(signed(r(r_far_color+i)),33)-source(i);
                    end loop;
                    state <= limit_delta;
                when limit_delta =>
                    for i in axis loop
                        delta(i) <= clamp(wide_difference(i),-32768,32767)(15 downto 0);
                        if outside(wide_difference(i),-32768,32767) then
                            r(r_flag)(flag_ir1-i) <= '1';
                        end if;
                    end loop;
                    state <= product;
                when product =>
                    for i in axis loop
                        products(i) <= delta(i)*low(r(r_ir0));
                    end loop;
                    state <= combine;
                when combine =>
                    for i in axis loop
                        accum(i) <= scale_up(source(i))+products(i);
                    end loop;
                    state <= mac;

                when cross_product =>
                    -- OP uses the diagonal of the rotation matrix, even when
                    -- the game has repurposed those three entries as a vector.
                    for i in axis loop
                        positive(i) <= low(r(r_rotation+2*((i+1) mod 3)))*ir((i+2) mod 3);
                        negative(i) <= low(r(r_rotation+2*((i+2) mod 3)))*ir((i+1) mod 3);
                    end loop;
                    state <= cross_sub;
                when cross_sub =>
                    for i in axis loop
                        accum(i) <= resize(positive(i),45)-negative(i);
                    end loop;
                    state <= mac;

                when modulate =>
                    for i in axis loop
                        accum(i) <= shift_left(resize(
                            signed('0' & r(r_rgbc)(8*i+7 downto 8*i))*ir(i),45),4);
                    end loop;
                    color_pass <= '1';
                    state <= mac;

                -- SQR, GPF and GPL
                when vector =>
                    for i in axis loop
                        if op = op_sqr then
                            accum(i) <= resize(ir(i)*ir(i),45);
                        elsif op = op_gpl and sf = '1' then
                            accum(i) <= scale_up(signed(r(r_mac+i)))+ir(i)*low(r(r_ir0));
                        elsif op = op_gpl then
                            accum(i) <= resize(signed(r(r_mac+i)),45)+ir(i)*low(r(r_ir0));
                        else
                            accum(i) <= resize(ir(i)*low(r(r_ir0)),45);
                        end if;
                    end loop;
                    state <= mac;

                when mac =>
                    for i in axis loop
                        r(r_mac+i) <= unsigned(value(i)(31 downto 0));
                        r(r_ir+i) <= unsigned(clamp(value(i),ir_min,32767));
                        if outside(value(i),ir_min,32767) then
                            r(r_flag)(flag_ir1-i) <= '1';
                        end if;
                    end loop;
                    if projection = '1' then
                        r(r_sz) <= r(r_sz+1);
                        r(r_sz+1) <= r(r_sz+2);
                        r(r_sz+2) <= r(r_sz+3);
                        r(r_sz+3) <= unsigned(clamp(z,0,65535));
                        if outside(z,0,65535) then
                            r(r_flag)(flag_z) <= '1';
                        end if;
                        -- Half the divisor rounds the quotient to nearest.
                        dividend <= ('0' & r(r_h)(15 downto 0) & x"0000")
                                    + unsigned(clamp(z,0,65535)(15 downto 1));
                        bit_count <= 16;
                        quotient <= (others => '0');
                        state <= divide;
                    elsif op = op_cc and color_pass = '0' then
                        state <= modulate;
                    elsif color_pass = '1' or op = op_dpcs or op = op_intpl
                          or op = op_gpf or op = op_gpl then
                        state <= color;
                    else
                        state <= idle;
                    end if;
                when color =>
                    r(r_rgb) <= r(r_rgb+1);
                    r(r_rgb+1) <= r(r_rgb+2);
                    r(r_rgb+2)(31 downto 24) <= r(r_rgbc)(31 downto 24);
                    for i in axis loop
                        r(r_rgb+2)(8*i+7 downto 8*i) <=
                            unsigned(clamp(shift_right(value(i),4),0,255)(7 downto 0));
                    end loop;
                    state <= idle;

                -- H/SZ3, one bit per clock
                when divide =>
                    if bit_count = 16 and remainder >= (divisor(15 downto 0) & '0') then
                        quotient <= (others => '1');
                        r(r_flag)(flag_divide) <= '1';
                        state <= project;
                    else
                        if remainder >= divisor then
                            quotient <= quotient(15 downto 0) & '1';
                            dividend <= shift_left((remainder-divisor) & dividend(15 downto 0),1);
                        else
                            quotient <= quotient(15 downto 0) & '0';
                            dividend <= shift_left(dividend,1);
                        end if;
                        if bit_count = 0 then
                            state <= project;
                        else
                            bit_count <= bit_count-1;
                        end if;
                    end if;
                when project =>
                    sx <= resize(signed(r(r_ofx)),45)+scale*ir(0);
                    sy <= resize(signed(r(r_ofy)),45)+scale*ir(1);
                    depth <= resize(signed(r(r_dqb)),45)+scale*low(r(r_dqa));
                    state <= push;
                when push =>
                    r(r_sxy) <= r(r_sxy+1);
                    r(r_sxy+1) <= r(r_sxy+2);
                    r(r_sxy+2) <= unsigned(clamp(shift_right(sy,16),-1024,1023)(15 downto 0))
                                  & unsigned(clamp(shift_right(sx,16),-1024,1023)(15 downto 0));
                    if outside(shift_right(sx,16),-1024,1023) then
                        r(r_flag)(flag_sx) <= '1';
                    end if;
                    if outside(shift_right(sy,16),-1024,1023) then
                        r(r_flag)(flag_sy) <= '1';
                    end if;
                    r(r_mac0) <= unsigned(depth(31 downto 0));
                    r(r_ir0) <= unsigned(clamp(shift_right(depth,12),0,4096));
                    if op = op_rtpt and vertex /= 2 then
                        vertex <= vertex+1;
                        state <= operands;
                    else
                        state <= idle;
                    end if;

                -- NCLIP registers its six products, then sums them: in one
                -- clock the shared multipliers' input muxes and the adder tree
                -- were the system clock's critical path.
                when clip =>
                    for i in axis loop
                        positive(i) <= low(r(r_sxy+i))*high(r(r_sxy+(i+1) mod 3));
                        negative(i) <= low(r(r_sxy+i))*high(r(r_sxy+(i+2) mod 3));
                    end loop;
                    state <= clip_sum;
                when clip_sum =>
                    r(r_mac0) <= unsigned(positive(0)+positive(1)+positive(2)
                                          -negative(0)-negative(1)-negative(2));
                    state <= idle;

                -- AVSZ3 and AVSZ4
                when sum =>
                    if op = op_avsz4 then
                        z_sum <= signed(resize(r(r_sz)(15 downto 0),19)+r(r_sz+1)(15 downto 0)
                                        +r(r_sz+2)(15 downto 0)+r(r_sz+3)(15 downto 0));
                        z_scale <= low(r(r_zsf4));
                    else
                        z_sum <= signed(resize(r(r_sz+1)(15 downto 0),19)
                                        +r(r_sz+2)(15 downto 0)+r(r_sz+3)(15 downto 0));
                        z_scale <= low(r(r_zsf3));
                    end if;
                    state <= average;
                when average =>
                    z_product <= z_sum*z_scale;
                    state <= limit_average;
                when limit_average =>
                    r(r_mac0) <= unsigned(z_product(31 downto 0));
                    r(r_otz) <= unsigned(clamp(shift_right(z_product,12),0,65535));
                    if outside(shift_right(z_product,12),0,65535) then
                        r(r_flag)(flag_z) <= '1';
                    end if;
                    state <= idle;
            end case;

            if reset = '1' then
                state <= idle;
                r <= (others => (others => '0'));
            end if;
        end if;
    end process;
end architecture;
