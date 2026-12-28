library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The macroblock decoder (MDEC) at 1F801820h and 1F801824h, which turns
-- run-length coded DCT blocks into pixels.
--
-- Color comes out in rows of 16 pixels, as DMA1 leaves it in RAM. On the
-- console, the CPU would read four blocks of 8x8 pixels instead.
entity mdec is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        -- Commands, their parameters and pixels, for the CPU and DMA. A word
        -- written while in_free is zero is lost.
        data_wr     : in std_logic;
        data_rd     : in std_logic;
        control_wr  : in std_logic;
        wd          : in unsigned(31 downto 0);
        data        : out unsigned(31 downto 0);
        status      : out unsigned(31 downto 0);

        -- The space and the words in the FIFOs, up to 64. No more words come
        -- out once active is low, unless more go in.
        in_free     : out unsigned(6 downto 0);
        out_count   : out unsigned(6 downto 0);
        active      : out std_logic
    );
end entity;

architecture rtl of mdec is
    subtype s11 is signed(10 downto 0);
    subtype s13 is signed(12 downto 0);
    subtype s14 is signed(13 downto 0);
    subtype s16 is signed(15 downto 0);
    type s11_array is array(natural range <>) of s11;
    type s13_array is array(natural range <>) of s13;
    type s14_array is array(natural range <>) of s14;
    type s16_array is array(natural range <>) of s16;
    type s27_array is array(natural range <>) of signed(26 downto 0);
    type s30_array is array(natural range <>) of signed(29 downto 0);
    type places is array(natural range <>) of natural range 0 to 63;

    -- Where each coefficient goes, by its place in the data
    constant ZAGZIG : places(0 to 63) := (
         0,  1,  8, 16,  9,  2,  3, 10, 17, 24, 32, 25, 18, 11,  4,  5,
        12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13,  6,  7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
        58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63
    );
    -- The standard table, in place until a program loads one
    constant SCALE : s16_array(0 to 63) := (
        x"5a82", x"5a82", x"5a82", x"5a82", x"5a82", x"5a82", x"5a82", x"5a82",
        x"7d8a", x"6a6d", x"471c", x"18f8", x"e707", x"b8e3", x"9592", x"8275",
        x"7641", x"30fb", x"cf04", x"89be", x"89be", x"cf04", x"30fb", x"7641",
        x"6a6d", x"e707", x"8275", x"b8e3", x"471c", x"7d8a", x"18f8", x"9592",
        x"5a82", x"a57d", x"a57d", x"5a82", x"5a82", x"a57d", x"a57d", x"5a82",
        x"471c", x"8275", x"18f8", x"6a6d", x"9592", x"e707", x"7d8a", x"b8e3",
        x"30fb", x"89be", x"7641", x"cf04", x"cf04", x"7641", x"89be", x"30fb",
        x"18f8", x"b8e3", x"6a6d", x"8275", x"7d8a", x"9592", x"471c", x"e707"
    );
    -- 1.402, -0.3437, -0.7143 and 1.772, in units of 1/4096
    constant CR_TO_R        : s14 := to_signed(5743, 14);
    constant CB_TO_G        : s14 := to_signed(-1408, 14);
    constant CR_TO_G        : s14 := to_signed(-2926, 14);
    constant CB_TO_B        : s14 := to_signed(7258, 14);

    constant padding        : unsigned(15 downto 0) := x"fe00";

    -- The blocks of a macroblock, in the order of the data. Monochrome blocks
    -- count as the last one, since each completes a picture of its own.
    subtype block_t is natural range 0 to 5;
    constant block_cr       : block_t := 0;
    constant block_cb       : block_t := 1;
    constant block_y1       : block_t := 2;
    constant block_y2       : block_t := 3;
    constant block_y3       : block_t := 4;
    constant block_y4       : block_t := 5;

    function initial_scale return s13_array is
        variable table  : s13_array(SCALE'range);
    begin
        for i in SCALE'range loop
            table(i) := SCALE(i)(15 downto 3);
        end loop;
        return table;
    end function;

    function clamp(a : signed; size : positive) return signed is
        alias aa        : signed(a'length-1 downto 0) is a;
        variable limit  : signed(size-1 downto 0);
    begin
        if aa = aa(size-1 downto 0) then
            return aa(size-1 downto 0);
        end if;
        limit := (others => not aa(aa'left));
        limit(size-1) := aa(aa'left);
        return limit;
    end function;

    function to_byte(a : signed; as_signed : std_logic) return unsigned is
        variable byte   : unsigned(7 downto 0);
    begin
        byte := unsigned(clamp(a, 8));
        byte(7) := byte(7) xnor as_signed;
        return byte;
    end function;

    -- A product with a color constant, or a sum of them, as an integer
    function rounded(a : signed(29 downto 0)) return unsigned is
    begin
        return unsigned(resize(shift_right(a+2048, 12), 16));
    end function;

    signal clear            : std_logic;

    -- Input. Bit 32 marks commands.
    signal in_push          : std_logic;
    signal in_pop           : std_logic;
    signal in_value         : unsigned(32 downto 0);
    signal in_head          : unsigned(32 downto 0);
    signal in_valid         : std_logic;
    signal in_used          : unsigned(6 downto 0);
    signal enable_in        : std_logic;
    signal enable_out       : std_logic;
    signal remaining        : unsigned(15 downto 0);
    signal status_mode      : unsigned(3 downto 0);
    signal status_words     : unsigned(15 downto 0);

    -- The command under way
    type modes is (none, decode, set_quant, set_scale);
    signal mode             : modes;
    signal depth            : unsigned(1 downto 0);
    signal out_signed       : std_logic;
    signal bit15            : std_logic;
    alias colored           : std_logic is depth(1);
    signal start            : std_logic;
    signal has_parameter    : std_logic;
    signal table_word       : unsigned(4 downto 0);
    signal upper_half       : std_logic;

    -- 64 bytes for luminance, then 64 for color
    type quant_ram is array(0 to 31) of unsigned(31 downto 0);
    signal quant            : quant_ram;
    signal quant_addr       : unsigned(4 downto 0);
    signal quant_word       : unsigned(31 downto 0);
    signal scale_table      : s13_array(0 to 63);

    -- Run lengths
    signal half             : unsigned(15 downto 0);
    signal take             : std_logic;
    signal first            : std_logic;
    signal ending           : std_logic;
    signal block_no         : block_t;
    signal position         : unsigned(5 downto 0);
    signal block_scale      : unsigned(5 downto 0);

    -- Dequantization, in three stages
    signal valid1           : std_logic;
    signal valid2           : std_logic;
    signal valid3           : std_logic;
    signal pos1             : unsigned(5 downto 0);
    signal pos2             : unsigned(5 downto 0);
    signal pos3             : unsigned(5 downto 0);
    signal scale1           : unsigned(5 downto 0);
    signal scale2           : unsigned(5 downto 0);
    signal raw3             : std_logic;
    signal value1           : signed(9 downto 0);
    signal value2           : signed(18 downto 0);
    signal value3           : signed(25 downto 0);

    -- The next block for the IDCT. Coefficients without a present bit are zero.
    signal coefficients     : s11_array(0 to 63);
    signal present          : std_logic_vector(0 to 63);
    signal block_ready      : std_logic;
    signal block_read       : std_logic;
    signal ready_no         : block_t;

    -- IDCT. Both passes turn columns into rows.
    type idct_states is (idle, pass1, between, pass2);
    signal idct_state       : idct_states;
    signal idct_count       : unsigned(5 downto 0);
    signal idct_no          : block_t;
    signal halfway          : s14_array(0 to 63);
    signal factor_a         : s14_array(0 to 7);
    signal factor_b         : s13_array(0 to 7);
    signal products         : s27_array(0 to 7);
    signal sums4            : s30_array(0 to 3);
    signal sums2            : s30_array(0 to 1);
    type index_array is array(natural range <>) of unsigned(5 downto 0);
    type block_array is array(natural range <>) of block_t;
    signal idct_valid       : std_logic_vector(0 to 3);
    signal idct_final       : std_logic_vector(0 to 3);
    signal idct_index       : index_array(0 to 3);
    signal idct_block       : block_array(0 to 3);

    signal sample_valid     : std_logic;
    signal sample           : s16;
    signal sample_index     : unsigned(5 downto 0);
    signal sample_no        : block_t;
    signal is_chroma        : std_logic;
    signal pixel_x          : unsigned(3 downto 0);
    signal pixel_y          : unsigned(3 downto 0);

    -- Color. Cr is kept until Cb arrives. Together they make offsets for R, G
    -- and B, which are kept for the Y blocks.
    type cr_ram is array(0 to 63) of s16;
    signal cr_samples       : cr_ram;
    signal cb1              : s16;
    signal cr1              : s16;
    signal chroma_valid1    : std_logic;
    signal chroma_index1    : unsigned(5 downto 0);
    signal chroma_valid2    : std_logic;
    signal chroma_index2    : unsigned(5 downto 0);
    signal cr_r             : signed(29 downto 0);
    signal cb_g             : signed(29 downto 0);
    signal cr_g             : signed(29 downto 0);
    signal cb_b             : signed(29 downto 0);
    type offset_ram is array(0 to 63) of unsigned(47 downto 0);
    signal offsets          : offset_ram;
    signal offset_wr        : std_logic;
    signal offset_index     : unsigned(5 downto 0);
    signal offset_value     : unsigned(47 downto 0);

    signal luma_valid       : std_logic;
    signal luma_last        : std_logic;
    signal luma             : s16;
    signal luma_offset      : unsigned(47 downto 0);
    signal luma_addr        : unsigned(7 downto 0);

    -- Two pictures of up to 16x16 pixels: one fills up while the other goes out.
    type pixel_ram is array(0 to 511) of unsigned(23 downto 0);
    signal pixels           : pixel_ram;
    signal pixel_wr         : std_logic;
    signal pixel_addr       : unsigned(8 downto 0);
    signal pixel_value      : unsigned(23 downto 0);
    signal pixel_out        : unsigned(23 downto 0);
    signal full             : std_logic_vector(0 to 1);
    signal fill_no          : natural range 0 to 1;
    signal empty_no         : natural range 0 to 1;

    -- Output
    signal pixel_count      : unsigned(7 downto 0);
    signal pixel_ready      : std_logic;
    signal add_pixel        : std_logic;
    signal picture_done     : std_logic;
    signal gathered         : unsigned(51 downto 0);
    signal nibbles          : unsigned(3 downto 0);
    signal out_push         : std_logic;
    signal out_pop          : std_logic;
    signal out_valid        : std_logic;
    signal out_used         : unsigned(6 downto 0);

    signal decoding         : std_logic;
    signal busy             : std_logic;
begin
    clear <= reset or (control_wr and wd(31));

    in_fifo : entity work.mdec_fifo
        generic map (width => 33)
        port map (
            clk         => clk,
            clear       => clear,
            push        => in_push,
            value       => in_value,
            pop         => in_pop,
            head        => in_head,
            valid       => in_valid,
            used        => in_used
        );
    out_fifo : entity work.mdec_fifo
        generic map (width => 32)
        port map (
            clk         => clk,
            clear       => clear,
            push        => out_push,
            value       => gathered(31 downto 0),
            pop         => out_pop,
            head        => data,
            valid       => out_valid,
            used        => out_used
        );

    in_push <= data_wr when in_used /= 64 else '0';
    in_value <= '1' & wd when remaining = 0 else '0' & wd;
    in_free <= 64-in_used;
    out_pop <= data_rd and out_valid;
    out_count <= out_used when out_valid = '1' else (others => '0');
    active <= busy;

    decoding <= '1' when ending = '1'
                      or (valid1 or valid2 or valid3) = '1'
                      or block_ready = '1'
                      or idct_state /= idle
                      or idct_valid /= "0000"
                      or sample_valid = '1'
                      or (chroma_valid1 or chroma_valid2 or offset_wr) = '1'
                      or (luma_valid or pixel_wr) = '1'
                      or full /= "00"
                      or nibbles /= 0
                    else '0';
    busy <= '1' when decoding = '1'
                  or remaining /= 0
                  or in_used /= 0
                  or (out_used /= 0 and out_valid = '0')
                else '0';

    process(all)
    begin
        status <= (others => '0');
        status(31) <= not out_valid;
        status(30) <= '1' when in_used = 64 else '0';
        status(29) <= busy;
        status(28) <= enable_in when in_used <= 32 else '0';
        status(27) <= enable_out and out_valid;
        status(26 downto 23) <= status_mode;
        -- Y1 to Y4 are 0 to 3, and Cr and Cb 4 and 5.
        if busy = '0' or colored = '0' then
            status(18 downto 16) <= "100";
        elsif block_no < block_y1 then
            status(18 downto 16) <= to_unsigned(block_no+4, 3);
        else
            status(18 downto 16) <= to_unsigned(block_no-block_y1, 3);
        end if;
        status(15 downto 0) <= status_words;
    end process;

    -- Tell commands from parameters as they arrive.
    process(clk)
        variable size   : unsigned(15 downto 0);
    begin
        if rising_edge(clk) then
            if in_push = '1' and remaining /= 0 then
                remaining <= remaining-1;
                status_words <= status_words-1;
            elsif in_push = '1' then
                status_mode <= wd(28 downto 25);
                case wd(31 downto 29) is
                    when "001" =>
                        size := wd(15 downto 0);
                    when "010" =>
                        size := to_unsigned(32, 16) when wd(0) = '1' else to_unsigned(16, 16);
                    when "011" =>
                        size := to_unsigned(32, 16);
                    when others =>
                        size := (others => '0');
                end case;
                remaining <= size;
                if wd(31 downto 29) = "001" or size /= 0 then
                    status_words <= size-1;
                else
                    status_words <= wd(15 downto 0);
                end if;
            end if;
            if clear = '1' then
                remaining <= (others => '0');
                status_mode <= (others => '0');
                status_words <= (others => '0');
            end if;
            if control_wr = '1' then
                enable_in <= wd(30);
                enable_out <= wd(29);
            end if;
            if reset = '1' then
                enable_in <= '0';
                enable_out <= '0';
            end if;
        end if;
    end process;

    -- A command waits until everything before it has been decoded. If the data
    -- stopped in the middle of a macroblock, the rest of that is dropped.
    start <= in_valid and in_head(32) and not decoding;
    has_parameter <= in_valid and not in_head(32);
    half <= in_head(31 downto 16) when upper_half = '1' else in_head(15 downto 0);
    take <= '1' when has_parameter = '1'
                 and mode = decode
                 and ending = '0'
                 and (first = '0' or block_ready = '0')
                else '0';
    in_pop <= '1' when start = '1'
                   or (has_parameter = '1' and mode /= decode)
                   or (take = '1' and upper_half = '1')
                  else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if start = '1' then
                table_word <= (others => '0');
                upper_half <= '0';
                case in_head(31 downto 29) is
                    when "001" =>
                        mode <= decode;
                        depth <= in_head(28 downto 27);
                        out_signed <= in_head(26);
                        bit15 <= in_head(25);
                    when "010" =>
                        mode <= set_quant;
                    when "011" =>
                        mode <= set_scale;
                    when others =>
                        mode <= none;
                end case;
            end if;
            if has_parameter = '1' then
                table_word <= table_word+1;
                if mode = set_scale then
                    scale_table(to_integer(table_word & '0')) <= signed(in_head(15 downto 3));
                    scale_table(to_integer(table_word & '1')) <= signed(in_head(31 downto 19));
                end if;
            end if;
            if take = '1' then
                upper_half <= not upper_half;
            end if;
            if clear = '1' then
                mode <= none;
            end if;
            if reset = '1' then
                depth <= (others => '0');
                scale_table <= initial_scale;
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if has_parameter = '1' and mode = set_quant then
                quant(to_integer(table_word)) <= in_head(31 downto 0);
            end if;
        end if;
    end process;
    quant_addr(4) <= '1' when block_no < block_y1 else '0';
    quant_addr(3 downto 0) <= pos1(5 downto 2);
    quant_word <= quant(to_integer(quant_addr));

    -- Run lengths and dequantization
    process(clk)
        variable next_pos   : unsigned(6 downto 0);
        variable factor     : unsigned(7 downto 0);
        variable place      : natural range 0 to 63;
    begin
        if rising_edge(clk) then
            valid1 <= '0';
            value1 <= signed(half(9 downto 0));
            if take = '1' and first = '1' then
                if half /= padding then
                    first <= '0';
                    position <= (others => '0');
                    block_scale <= half(15 downto 10);
                    present <= (others => '0');
                    valid1 <= '1';
                    pos1 <= (others => '0');
                    scale1 <= half(15 downto 10);
                end if;
            elsif take = '1' then
                next_pos := ('0' & position)+half(15 downto 10)+1;
                position <= next_pos(5 downto 0);
                pos1 <= next_pos(5 downto 0);
                scale1 <= block_scale;
                valid1 <= not next_pos(6);
                -- A block that gets to its last coefficient needs no end code. If
                -- there is one, it passes for padding before the next block.
                if next_pos >= 63 then
                    ending <= '1';
                    first <= '1';
                end if;
            end if;

            -- A scale of zero stands for a factor of 2, and no zigzag. The first
            -- coefficient is never scaled.
            valid2 <= valid1;
            pos2 <= pos1;
            scale2 <= scale1;
            factor := resize(shift_right(quant_word, 8*to_integer(pos1(1 downto 0))), 8);
            if scale1 = 0 then
                factor := to_unsigned(2, 8);
            end if;
            value2 <= value1*signed('0' & factor);

            valid3 <= valid2;
            pos3 <= pos2;
            raw3 <= '1' when scale2 = 0 else '0';
            if pos2 = 0 or scale2 = 0 then
                value3 <= resize(value2, 26);
            else
                value3 <= shift_right(value2*signed('0' & scale2)+4, 3);
            end if;

            if valid3 = '1' then
                place := to_integer(pos3);
                if raw3 = '0' then
                    place := ZAGZIG(place);
                end if;
                coefficients(place) <= clamp(value3, 11);
                present(place) <= '1';
            end if;

            if block_read = '1' then
                block_ready <= '0';
            end if;
            if ending = '1' and (valid1 or valid2 or valid3) = '0' then
                ending <= '0';
                block_ready <= '1';
                ready_no <= block_no;
                if block_no /= block_y4 then
                    block_no <= block_no+1;
                elsif colored = '1' then
                    block_no <= block_cr;
                end if;
            end if;

            if start = '1' then
                first <= '1';
                block_no <= block_cr when in_head(28) = '1' else block_y4;
            end if;
            if clear = '1' then
                first <= '1';
                ending <= '0';
                valid1 <= '0';
                valid2 <= '0';
                valid3 <= '0';
                block_ready <= '0';
            end if;
        end if;
    end process;

    -- IDCT: 64 clocks for each pass
    block_read <= '1' when idct_state = pass1 and idct_count = 63 else '0';
    process(clk)
        variable place  : natural range 0 to 63;
        variable total  : signed(29 downto 0);
    begin
        if rising_edge(clk) then
            case idct_state is
                when idle =>
                    idct_count <= (others => '0');
                    idct_no <= ready_no;
                    if block_ready = '1' then
                        idct_state <= pass1;
                    end if;
                when pass1 =>
                    idct_count <= idct_count+1;
                    if idct_count = 63 then
                        idct_state <= between;
                    end if;
                when between =>
                    if idct_valid = "0000" and (idct_no < block_y1 or full(fill_no) = '0') then
                        idct_state <= pass2;
                    end if;
                when pass2 =>
                    idct_count <= idct_count+1;
                    if idct_count = 63 then
                        idct_state <= idle;
                    end if;
            end case;

            for i in 0 to 7 loop
                place := to_integer(to_unsigned(i, 3) & idct_count(5 downto 3));
                if idct_state = pass2 then
                    factor_a(i) <= halfway(place);
                elsif present(place) = '1' then
                    factor_a(i) <= resize(coefficients(place), 14);
                else
                    factor_a(i) <= (others => '0');
                end if;
                factor_b(i) <= scale_table(to_integer(to_unsigned(i, 3) & idct_count(2 downto 0)));
                products(i) <= factor_a(i)*factor_b(i);
            end loop;
            for i in 0 to 3 loop
                sums4(i) <= resize(products(2*i), 30)+products(2*i+1);
            end loop;
            for i in 0 to 1 loop
                sums2(i) <= sums4(2*i)+sums4(2*i+1);
            end loop;
            total := shift_right(sums2(0)+sums2(1)+4095, 13);

            idct_valid(0) <= '1' when idct_state = pass1 or idct_state = pass2 else '0';
            idct_final(0) <= '1' when idct_state = pass2 else '0';
            idct_index(0) <= idct_count;
            idct_block(0) <= idct_no;
            idct_valid(1 to 3) <= idct_valid(0 to 2);
            idct_final(1 to 3) <= idct_final(0 to 2);
            idct_index(1 to 3) <= idct_index(0 to 2);
            idct_block(1 to 3) <= idct_block(0 to 2);

            if idct_valid(3) = '1' and idct_final(3) = '0' then
                halfway(to_integer(idct_index(3))) <= resize(total, 14);
            end if;
            sample_valid <= idct_valid(3) and idct_final(3);
            sample <= resize(total, 16);
            sample_index <= idct_index(3);
            sample_no <= idct_block(3);

            if clear = '1' then
                idct_state <= idle;
                idct_valid <= (others => '0');
                sample_valid <= '0';
            end if;
        end if;
    end process;

    is_chroma <= '1' when sample_no < block_y1 else '0';
    pixel_x(3) <= '1' when sample_no = block_y2 or sample_no = block_y4 else '0';
    pixel_x(2 downto 0) <= sample_index(2 downto 0);
    pixel_y(3) <= '1' when sample_no = block_y3 or sample_no = block_y4 else '0';
    pixel_y(2 downto 0) <= sample_index(5 downto 3);

    process(clk)
    begin
        if rising_edge(clk) then
            if sample_valid = '1' and sample_no = block_cr then
                cr_samples(to_integer(sample_index)) <= sample;
            end if;
            if offset_wr = '1' then
                offsets(to_integer(offset_index)) <= offset_value;
            end if;
        end if;
    end process;

    process(clk)
        variable r      : signed(16 downto 0);
        variable g      : signed(16 downto 0);
        variable b      : signed(16 downto 0);
    begin
        if rising_edge(clk) then
            chroma_valid1 <= '1' when sample_valid = '1' and sample_no = block_cb else '0';
            chroma_index1 <= sample_index;
            cb1 <= sample;
            cr1 <= cr_samples(to_integer(sample_index));

            chroma_valid2 <= chroma_valid1;
            chroma_index2 <= chroma_index1;
            cr_r <= cr1*CR_TO_R;
            cb_g <= cb1*CB_TO_G;
            cr_g <= cr1*CR_TO_G;
            cb_b <= cb1*CB_TO_B;

            offset_wr <= chroma_valid2;
            offset_index <= chroma_index2;
            offset_value <= rounded(cb_b) & rounded(cb_g+cr_g) & rounded(cr_r);

            luma_valid <= sample_valid and not is_chroma;
            luma <= sample;
            luma_offset <= offsets(to_integer(pixel_y(3 downto 1) & pixel_x(3 downto 1)));
            luma_addr <= pixel_y & pixel_x;
            if colored = '0' then
                -- Only the lowest 9 bits count, so large values wrap.
                luma <= resize(sample(8 downto 0), 16);
                luma_offset <= (others => '0');
                luma_addr <= "00" & sample_index;
            end if;
            luma_last <= '1' when sample_no = block_y4 and sample_index = 63 else '0';

            r := resize(luma, 17)+signed(luma_offset(15 downto 0));
            g := resize(luma, 17)+signed(luma_offset(31 downto 16));
            b := resize(luma, 17)+signed(luma_offset(47 downto 32));
            pixel_wr <= luma_valid;
            pixel_addr <= to_unsigned(fill_no, 1) & luma_addr;
            pixel_value <= to_byte(b, out_signed) & to_byte(g, out_signed) & to_byte(r, out_signed);

            if picture_done = '1' then
                full(empty_no) <= '0';
            end if;
            if luma_valid = '1' and luma_last = '1' then
                full(fill_no) <= '1';
                fill_no <= 1-fill_no;
            end if;

            if clear = '1' then
                chroma_valid1 <= '0';
                chroma_valid2 <= '0';
                offset_wr <= '0';
                luma_valid <= '0';
                pixel_wr <= '0';
                full <= (others => '0');
                fill_no <= 0;
            end if;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if pixel_wr = '1' then
                pixels(to_integer(pixel_addr)) <= pixel_value;
            end if;
            pixel_out <= pixels(to_integer(to_unsigned(empty_no, 1) & pixel_count));
        end if;
    end process;

    -- Pixels are gathered, a nibble or more at a time, until there is a word.
    out_push <= '1' when nibbles >= 8 and out_used /= 64 else '0';
    add_pixel <= '1' when nibbles < 8 and full(empty_no) = '1' and pixel_ready = '1' else '0';
    picture_done <= '1' when add_pixel = '1'
                         and ((colored = '1' and pixel_count = 255)
                              or (colored = '0' and pixel_count = 63))
                        else '0';
    process(clk)
        variable value  : unsigned(23 downto 0);
        variable size   : natural range 1 to 6;
    begin
        if rising_edge(clk) then
            case depth is
                when "00" =>
                    value := x"00000" & pixel_out(7 downto 4);
                    size := 1;
                when "01" =>
                    value := x"0000" & pixel_out(7 downto 0);
                    size := 2;
                when "10" =>
                    value := pixel_out;
                    size := 6;
                when others =>
                    value := x"00" & bit15 & pixel_out(23 downto 19) & pixel_out(15 downto 11)
                             & pixel_out(7 downto 3);
                    size := 4;
            end case;

            if out_push = '1' then
                gathered <= shift_right(gathered, 32);
                nibbles <= nibbles-8;
            elsif add_pixel = '1' then
                gathered <= gathered or shift_left(resize(value, 52), 4*to_integer(nibbles(2 downto 0)));
                nibbles <= nibbles+size;
                pixel_count <= pixel_count+1;
            end if;
            -- pixel_out takes a clock to follow pixel_count.
            if nibbles < 8 then
                pixel_ready <= full(empty_no) and not pixel_ready;
            end if;
            if picture_done = '1' then
                pixel_count <= (others => '0');
                empty_no <= 1-empty_no;
            end if;

            if clear = '1' then
                gathered <= (others => '0');
                nibbles <= (others => '0');
                pixel_count <= (others => '0');
                pixel_ready <= '0';
                empty_no <= 0;
            end if;
        end if;
    end process;
end architecture;
