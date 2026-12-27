library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- GP0 polygon and sprite engine.
entity raster is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        start       : in std_logic;
        packet      : in unsigned(383 downto 0);
        mode        : in unsigned(13 downto 0);
        window_reg  : in unsigned(19 downto 0);
        clip0       : in unsigned(19 downto 0);
        clip1       : in unsigned(19 downto 0);
        offset      : in unsigned(21 downto 0);
        mask        : in unsigned(1 downto 0);
        finish      : out std_logic;

        req         : out std_logic;
        wr          : out std_logic;
        address     : out unsigned(18 downto 0);
        color       : out unsigned(127 downto 0);
        lanes       : out std_logic_vector(7 downto 0);
        done        : in std_logic;
        line_data   : in unsigned(127 downto 0);

        -- 480i without drawing to the display area: rows whose parity is
        -- shown are stepped over instead of scanned.
        interlace   : in std_logic;
        shown       : in std_logic
    );
end entity;

architecture rtl of raster is
    subtype coord is signed(12 downto 0);
    subtype distance is signed(25 downto 0);
    subtype octet is unsigned(7 downto 0);
    subtype component5 is unsigned(4 downto 0);
    subtype attributes is unsigned(39 downto 0);
    type vertices is array(natural range <>) of coord;
    type channels is array(natural range <>) of attributes;
    type edges is array(0 to 2) of distance;
    type weights is array(0 to 2) of unsigned(13 downto 0);
    type addresses is array(0 to 6) of unsigned(18 downto 0);
    type states is (idle, unpack, select_triangle, bounds, clip, prepare,
                    normalize, divide, settle, emit, drain, next_tri, complete);
    type sources is (texture, palette, background);

    signal state            : states;
    signal vx               : vertices(0 to 3);
    signal vy               : vertices(0 to 3);
    signal ax               : vertices(0 to 2);
    signal ay               : vertices(0 to 2);
    signal dx               : vertices(0 to 2);
    signal dy               : vertices(0 to 2);
    signal params           : channels(0 to 3);
    signal attr             : channels(0 to 2);
    signal minx             : coord;
    signal maxx             : coord;
    signal miny             : coord;
    signal maxy             : coord;
    signal left_x           : coord;
    signal right_x          : coord;
    signal top_y            : coord;
    signal bottom_y         : coord;
    signal area             : distance;
    signal product_a        : distance;
    signal product_b        : distance;
    signal initial_a        : edges;
    signal initial_b        : edges;
    signal edge             : edges;
    signal row_edge         : edges;
    signal slope_x          : edges;
    signal slope_y          : edges;
    signal slope7           : edges;
    signal slope8           : edges;
    signal slope31          : edges;
    signal slope32          : edges;
    signal inclusive        : std_logic_vector(2 downto 0);
    signal op               : octet;
    signal sprite           : std_logic;
    signal textured         : std_logic;
    signal gouraud          : std_logic;
    signal quad             : std_logic;
    signal second           : std_logic;
    signal box              : std_logic;
    signal rect             : std_logic;
    signal width            : coord;
    signal height           : coord;
    signal x                : coord;
    signal y                : coord;
    signal recip            : unsigned(31 downto 0);
    signal rem_div          : unsigned(26 downto 0);
    signal denominator      : unsigned(26 downto 0);
    signal iterations       : unsigned(3 downto 0);
    signal weight           : weights;
    signal interpolated     : attributes;
    signal valid            : std_logic_vector(0 to 6);
    signal xy               : addresses;
    signal advance          : std_logic;
    signal covered          : std_logic;
    signal opaque           : std_logic;
    signal front_empty      : std_logic;
    signal back_empty       : std_logic;
    signal rgb              : unsigned(23 downto 0);
    signal clut             : unsigned(14 downto 0);
    signal u                : octet;
    signal v                : octet;
    signal tx               : unsigned(9 downto 0);

    signal hide_top         : std_logic;
    signal hide_next        : std_logic;
    signal row_end          : std_logic;
    signal row_last         : std_logic;
    signal exit_row         : std_logic;
    signal skip8            : std_logic;
    signal skip32           : std_logic;
    -- Flat opaque rectangles emit two pixels from each even x.
    signal pair_mode        : std_logic;
    signal two_now          : std_logic;
    signal two              : std_logic_vector(0 to 6);

    -- Pixel stages. Each holds a valid bit and the pixel's position; ready
    -- means the stage takes a pixel on this clock.
    subtype half is unsigned(15 downto 0);
    subtype line is unsigned(127 downto 0);
    subtype position is unsigned(18 downto 0);
    subtype line_number is unsigned(15 downto 0);

    signal ask_valid        : std_logic;
    signal pal_valid        : std_logic;
    signal shade_valid      : std_logic;
    signal mix_valid        : std_logic;
    signal ask_ready        : std_logic;
    signal tex_ready        : std_logic;
    signal pal_ready        : std_logic;
    signal shade_ready      : std_logic;
    signal mix_ready        : std_logic;
    signal ask_two          : std_logic;
    signal pal_two          : std_logic;
    signal shade_two        : std_logic;
    signal mix_two          : std_logic;
    signal ask_xy           : position;
    signal pal_xy           : position;
    signal shade_xy         : position;
    signal mix_xy           : position;
    signal tex_address      : position;
    signal ask_rgb          : unsigned(23 downto 0);
    signal pal_rgb          : unsigned(23 downto 0);
    signal shade_rgb        : unsigned(23 downto 0);
    signal ask_u            : unsigned(1 downto 0);
    signal fetched          : half;
    signal clut_entry       : half;
    signal texel            : half;
    signal shade_value      : half;
    signal mix_color        : half;
    signal behind           : half;
    signal mixed            : half;
    signal pal_half         : half;
    signal palette_index    : octet;
    signal paletted         : std_logic;
    signal look_behind      : std_logic;
    signal see_through      : std_logic;
    signal mix_blend        : std_logic;
    signal mix_clear        : std_logic;
    -- The pixel is the first one to use a background line.
    signal pal_back         : std_logic;
    signal shade_back       : std_logic;
    signal mix_back         : std_logic;

    -- Texture lines stay in 16 entries for the length of a command. As on
    -- the console, a command that draws over its own texture may see the old
    -- texels. The request stage updates the tags, and the texture stage
    -- stores the data when the pixel that asked for it gets there, so
    -- pixels between the two still find the entry they were promised.
    type tex_data_ram is array(0 to 15) of line;
    type tex_tag_ram is array(0 to 15) of unsigned(10 downto 0);

    signal tex_data         : tex_data_ram;
    signal tex_tags         : tex_tag_ram;
    signal tex_known        : std_logic_vector(0 to 15);
    signal tex_slot         : unsigned(3 downto 0);
    signal tex_tag          : unsigned(10 downto 0);
    signal need_tex         : std_logic;
    signal need_back        : std_logic;
    signal tex_asked        : std_logic;
    signal ask_tex          : std_logic;
    signal ask_back         : std_logic;
    signal ask_go           : std_logic;
    signal back_known       : std_logic;
    signal back_line        : line_number;

    -- Pixels between the request and texture stages.
    type wait_ram is array(0 to 15) of unsigned(54 downto 0);

    signal waiting          : wait_ram;
    signal wait_in          : unsigned(54 downto 0);
    signal wait_out         : unsigned(54 downto 0);
    signal wait_wr          : unsigned(4 downto 0);
    signal wait_rd          : unsigned(4 downto 0);
    signal wait_valid       : std_logic;
    signal wait_full        : std_logic;

    -- Lines asked for and lines received, in order. The request stage never
    -- has more on order than the received queues can hold.
    type order_ram is array(0 to 7) of unsigned(16 downto 0);
    type fill_ram is array(0 to 3) of line;

    signal orders           : order_ram;
    signal order_out        : unsigned(16 downto 0);
    signal order_wr         : unsigned(3 downto 0);
    signal order_rd         : unsigned(3 downto 0);
    signal tex_fills        : fill_ram;
    signal back_fills       : fill_ram;
    signal tex_fill         : line;
    signal back_fill        : line;
    signal tex_source       : line;
    signal tex_ask          : unsigned(2 downto 0);
    signal tex_in           : unsigned(2 downto 0);
    signal tex_out          : unsigned(2 downto 0);
    signal back_ask         : unsigned(2 downto 0);
    signal back_in          : unsigned(2 downto 0);
    signal back_out         : unsigned(2 downto 0);
    signal tex_first        : std_logic;
    signal tex_take         : std_logic;
    signal back_take        : std_logic;
    signal back_data        : line;
    signal back_source      : line;

    -- The CLUT entries this command has used, 8 per line. A 4-bit CLUT is
    -- read while the first triangle is being set up.
    type clut_data_ram is array(0 to 31) of line;

    signal clut_data        : clut_data_ram;
    signal clut_known       : std_logic_vector(0 to 31);
    signal clut_line        : line;
    signal clut_hit         : std_logic;
    signal clut_early       : std_logic;

    -- One read at a time, issued from registers and ahead of stores.
    signal reading          : std_logic;
    signal source           : sources;
    signal read_line        : line_number;
    signal read_clut        : unsigned(4 downto 0);

    -- Finished pixels collect here by line. A second line holds the store in
    -- progress and keeps the cache's acknowledge from reaching back into the
    -- stages within one clock.
    signal gather           : line;
    signal stored           : line;
    signal gather_mask      : std_logic_vector(7 downto 0);
    signal store_mask       : std_logic_vector(7 downto 0);
    signal gather_line      : line_number;
    signal store_line       : line_number;
    signal gather_valid     : std_logic;
    signal store_valid      : std_logic;
    signal hand_over        : std_logic;
    signal upstream_empty   : std_logic;

    function pick(data : line; index : unsigned(2 downto 0)) return half is
    begin
        return data(16*to_integer(index)+15 downto 16*to_integer(index));
    end function;

    function positive_coord(a : unsigned) return coord is
    begin
        return signed(resize(a,13));
    end function;

    function combine(b, f : component5; method : unsigned(1 downto 0)) return component5 is
        variable result : unsigned(5 downto 0);
    begin
        case to_integer(method) is
            when 0 => result := shift_right(resize(b,6)+f,1);
            when 1 => result := resize(b,6)+f;
            when 2 => result := resize(maximum(b,f)-f,6);
            when others => result := resize(b,6)+shift_right(f,2);
        end case;
        if result(5) = '1' then
            return "11111";
        end if;
        return result(4 downto 0);
    end function;

    function windowed(a, m, bias : octet) return octet is
    begin
        return (a and not m) or (bias and m);
    end function;
begin
    op <= packet(31 downto 24);
    sprite <= '1' when op(7 downto 5) = "011" else '0';
    textured <= op(2);
    gouraud <= op(4) and not sprite;
    quad <= op(3) and not sprite;
    clut <= packet(94 downto 80);
    rect <= sprite or box;
    finish <= '1' when state = complete else '0';
    opaque <= not (textured or op(1) or mask(1));
    area <= product_a - product_b;

    -- The GP0 packet remains stable until finish. Decode all vertices once.
    process(clk)
        variable stride : natural range 0 to 11;
        variable idx    : natural range 0 to 11;
        variable size   : unsigned(31 downto 0);
        variable c      : unsigned(23 downto 0);
    begin
        if rising_edge(clk) then
            stride := 1;
            if textured = '1' then
                stride := stride+1;
            end if;
            if gouraud = '1' then
                stride := stride+1;
            end if;
            for i in 0 to 3 loop
                idx := 1+i*stride;
                vx(i) <= resize(signed(packet(idx*32+10 downto idx*32)),13) + signed(offset(10 downto 0));
                vy(i) <= resize(signed(packet(idx*32+26 downto idx*32+16)),13) + signed(offset(21 downto 11));
                c := packet(23 downto 0);
                if gouraud = '1' then
                    c := packet((idx-1)*32+23 downto (idx-1)*32);
                end if;
                params(i) <= packet((idx+1)*32+15 downto (idx+1)*32) & c;
            end loop;
            if textured = '1' then
                size := packet(127 downto 96);
            else
                size := packet(95 downto 64);
            end if;
            case to_integer(op(4 downto 3)) is
                when 1 =>
                    width <= to_signed(1,13);
                    height <= to_signed(1,13);
                when 2 =>
                    width <= to_signed(8,13);
                    height <= to_signed(8,13);
                when 3 =>
                    width <= to_signed(16,13);
                    height <= to_signed(16,13);
                when others =>
                    width <= positive_coord(size(9 downto 0));
                    height <= positive_coord(size(24 downto 16));
            end case;
        end if;
    end process;

    hide_top <= interlace and (top_y(0) xnor shown);
    hide_next <= interlace and (y(0) xor shown);


    -- Triangles are convex, so each row's covered pixels are one span.
    -- A failing edge that cannot rise along x ends the row; a rising edge
    -- that still fails 8 or 32 pixels ahead skips every pixel before it.
    process(all)
        variable e7     : distance;
        variable e31    : distance;
        variable ex     : std_logic;
        variable s8     : std_logic;
        variable s32    : std_logic;
    begin
        ex := '0';
        s8 := '0';
        s32 := '0';
        for i in 0 to 2 loop
            e7 := edge(i)+slope7(i);
            e31 := edge(i)+slope31(i);
            if slope_x(i) <= 0 then
                if edge(i) < 0 or (edge(i) = 0 and inclusive(i) = '0') then
                    ex := '1';
                end if;
            else
                if e7 < 0 or (e7 = 0 and inclusive(i) = '0') then
                    s8 := '1';
                end if;
                if e31 < 0 or (e31 = 0 and inclusive(i) = '0') then
                    s32 := '1';
                end if;
            end if;
        end loop;
        exit_row <= ex and not rect;
        skip8 <= s8 and not rect;
        skip32 <= s32 and not rect;
    end process;


    pair_mode <= rect and opaque and not gouraud;
    two_now <= '1' when pair_mode = '1' and x(0) = '0' and x /= right_x else '0';
    row_last <= '1' when x = right_x
                      or exit_row = '1'
                      or (skip8 = '1' and x+7 >= right_x)
                      or (two_now = '1' and x+1 = right_x)
                    else '0';
    row_end <= '1' when row_last = '1'
                     and (y = bottom_y or (hide_next = '1' and y+1 = bottom_y))
                   else '0';

    -- Incremental edge tests. As each row starts, restore the row origin
    -- instead of multiplying coordinates again for every pixel.
    process(clk)
        variable e      : distance;
        variable keep   : std_logic;
    begin
        if rising_edge(clk) then
            if state = select_triangle then
                for i in 0 to 2 loop
                    if second = '0' then
                        ax(i) <= vx(i);
                        ay(i) <= vy(i);
                        attr(i) <= params(i);
                    else
                        ax(i) <= vx(i+1);
                        ay(i) <= vy(i+1);
                        attr(i) <= params(i+1);
                    end if;
                end loop;
                box <= '0';
                if quad = '1' and textured = '0' and gouraud = '0'
                   and vx(0) = vx(2) and vx(1) = vx(3)
                   and vy(0) = vy(1) and vy(2) = vy(3)
                   and vx(1) > vx(0) and vy(2) > vy(0) then
                    box <= '1';
                end if;
            end if;
            if state = bounds then
                minx <= minimum(ax(0),minimum(ax(1),ax(2)));
                miny <= minimum(ay(0),minimum(ay(1),ay(2)));
                maxx <= maximum(ax(0),maximum(ax(1),ax(2)));
                maxy <= maximum(ay(0),maximum(ay(1),ay(2)));
                if sprite = '1' then
                    minx <= ax(0);
                    miny <= ay(0);
                    maxx <= ax(0)+width;
                    maxy <= ay(0)+height;
                end if;
                for i in 0 to 2 loop
                    dx(i) <= ax((i+2) mod 3)-ax((i+1) mod 3);
                    dy(i) <= ay((i+2) mod 3)-ay((i+1) mod 3);
                end loop;
            end if;
            if state = clip then
                left_x <= maximum(minx,positive_coord(clip0(9 downto 0)));
                top_y <= maximum(miny,positive_coord(clip0(18 downto 10)));
                right_x <= minimum(maxx-1,positive_coord(clip1(9 downto 0)));
                bottom_y <= minimum(maxy-1,positive_coord(clip1(18 downto 10)));
                product_a <= dx(0)*dy(1);
                product_b <= dy(0)*dx(1);
            end if;
            if state = prepare then
                for i in 0 to 2 loop
                    initial_a(i) <= dx(i)*(top_y-ay((i+1) mod 3));
                    initial_b(i) <= dy(i)*(left_x-ax((i+1) mod 3));
                    keep := '0';
                    if dy(i) < 0 or (dy(i) = 0 and dx(i) > 0) then
                        keep := '1';
                    end if;
                    inclusive(i) <= keep xor area(25);
                    if area < 0 then
                        slope_x(i) <= resize(dy(i),26);
                        slope_y(i) <= -resize(dx(i),26);
                    else
                        slope_x(i) <= -resize(dy(i),26);
                        slope_y(i) <= resize(dx(i),26);
                    end if;
                end loop;
            end if;
            if state = normalize then
                for i in 0 to 2 loop
                    slope8(i) <= shift_left(slope_x(i),3);
                    slope7(i) <= shift_left(slope_x(i),3)-slope_x(i);
                    slope32(i) <= shift_left(slope_x(i),5);
                    slope31(i) <= shift_left(slope_x(i),5)-slope_x(i);
                end loop;
                x <= left_x;
                y <= top_y;
                if hide_top = '1' then
                    y <= top_y+1;
                end if;
                for i in 0 to 2 loop
                    if area < 0 then
                        e := initial_b(i)-initial_a(i);
                    else
                        e := initial_a(i)-initial_b(i);
                    end if;
                    if hide_top = '1' then
                        e := e+slope_y(i);
                    end if;
                    edge(i) <= e;
                    row_edge(i) <= e;
                end loop;
            elsif state = emit and advance = '1' then
                if row_last = '1' then
                    x <= left_x;
                    y <= y+1;
                    for i in 0 to 2 loop
                        edge(i) <= row_edge(i)+slope_y(i);
                        row_edge(i) <= row_edge(i)+slope_y(i);
                    end loop;
                    if hide_next = '1' then
                        y <= y+2;
                        for i in 0 to 2 loop
                            edge(i) <= row_edge(i)+slope_y(i)+slope_y(i);
                            row_edge(i) <= row_edge(i)+slope_y(i)+slope_y(i);
                        end loop;
                    end if;
                elsif two_now = '1' then
                    x <= x+2;
                elsif skip32 = '1' and x+32 <= right_x then
                    x <= x+32;
                    for i in 0 to 2 loop
                        edge(i) <= edge(i)+slope32(i);
                    end loop;
                elsif skip8 = '1' then
                    x <= x+8;
                    for i in 0 to 2 loop
                        edge(i) <= edge(i)+slope8(i);
                    end loop;
                else
                    x <= x+1;
                    for i in 0 to 2 loop
                        edge(i) <= edge(i)+slope_x(i);
                    end loop;
                end if;
            end if;
        end if;
    end process;

    process(clk)
        variable quotient   : unsigned(31 downto 0);
        variable remain     : unsigned(26 downto 0);
    begin
        if rising_edge(clk) then
            case state is
                when idle =>
                    if start = '1' then
                        second <= '0';
                        state <= unpack;
                    end if;
                when unpack => state <= select_triangle;
                when select_triangle => state <= bounds;
                when bounds => state <= clip;
                when clip => state <= prepare;
                when prepare =>
                    recip <= (others => '0');
                    iterations <= (others => '1');
                    rem_div <= to_unsigned(2,27);
                    denominator <= resize(unsigned(abs(area)),27);
                    if right_x < left_x or bottom_y < top_y or (rect = '0' and area = 0) then
                        state <= next_tri;
                    else
                        state <= normalize;
                    end if;
                when normalize =>
                    if rect = '1' then
                        state <= emit;
                    else
                        state <= divide;
                    end if;
                    if hide_top = '1' and top_y = bottom_y then
                        state <= next_tri;
                    end if;
                when divide =>
                    -- Two quotient bits per clock.
                    quotient := recip;
                    remain := rem_div;
                    for i in 0 to 1 loop
                        if remain >= denominator then
                            quotient := quotient(30 downto 0) & '1';
                            remain := shift_left(remain-denominator,1);
                        else
                            quotient := quotient(30 downto 0) & '0';
                            remain := shift_left(remain,1);
                        end if;
                    end loop;
                    recip <= quotient;
                    rem_div <= remain;
                    iterations <= iterations-1;
                    if iterations = 0 then
                        state <= settle;
                    end if;
                    if denominator = 1 then
                        recip <= (others => '1');
                        state <= settle;
                    end if;
                -- A folded quad's second triangle can blend over the first.
                when settle =>
                    if back_empty = '1' then
                        state <= emit;
                    end if;
                when emit =>
                    if advance = '1' and row_end = '1' then
                        state <= drain;
                    end if;
                when drain =>
                    if front_empty = '1' then
                        state <= next_tri;
                    end if;
                when next_tri =>
                    if quad = '1' and second = '0' and box = '0' then
                        second <= '1';
                        state <= select_triangle;
                    elsif back_empty = '1' then
                        state <= complete;
                    end if;
                when complete => state <= idle;
            end case;
            if reset = '1' then
                state <= idle;
            end if;
        end if;
    end process;

    process(all)
        variable pass   : std_logic;
    begin
        pass := '1';
        for i in 0 to 2 loop
            if edge(i) < 0 or (edge(i) = 0 and inclusive(i) = '0') then
                pass := '0';
            end if;
        end loop;
        covered <= pass or rect;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if advance = '1' then
                valid(0) <= '0';
                two(0) <= '0';
                if state = emit then
                    valid(0) <= covered;
                    two(0) <= two_now;
                end if;
                xy(0) <= unsigned(y(8 downto 0)) & unsigned(x(9 downto 0));
                for i in 1 to 6 loop
                    xy(i) <= xy(i-1);
                    valid(i) <= valid(i-1);
                    two(i) <= two(i-1);
                end loop;
            end if;
            if reset = '1' then
                valid <= (others => '0');
            end if;
        end if;
    end process;

    -- Only bits 32..19 of distance * reciprocal contribute to a weight.
    -- Split into DSP-sized products with a register on either side.
    barycentric : for i in 0 to 2 generate
        signal d            : unsigned(25 downto 0);
        signal ll           : unsigned(31 downto 0);
        signal lh           : unsigned(16 downto 0);
        signal hl           : unsigned(25 downto 0);
        signal top_bit      : std_logic;
        signal low_sum      : unsigned(32 downto 0);
        signal high_sum     : unsigned(32 downto 0);
    begin
        process(clk)
            variable scaled : unsigned(32 downto 0);
            variable cross  : unsigned(31 downto 0);
        begin
            if rising_edge(clk) then
                if advance = '1' then
                    d <= unsigned(edge(i));
                    ll <= d(15 downto 0)*recip(15 downto 0);
                    cross := d(15 downto 0)*recip(31 downto 16);
                    lh <= cross(16 downto 0);
                    hl <= d(25 downto 16)*recip(15 downto 0);
                    top_bit <= d(16) and recip(16);
                    low_sum <= top_bit & ll;
                    high_sum <= (lh+hl(16 downto 0)) & x"0000";
                    scaled := low_sum+high_sum;
                    weight(i) <= scaled(32 downto 19);
                end if;
            end if;
        end process;
    end generate;

    components : for i in 0 to 4 generate
        signal first        : unsigned(21 downto 0);
        signal second_term  : unsigned(21 downto 0);
        signal third        : unsigned(21 downto 0);
        signal pair         : unsigned(22 downto 0);
        signal rounded      : unsigned(22 downto 0);
    begin
        process(clk)
            variable total  : unsigned(22 downto 0);
        begin
            if rising_edge(clk) then
                if advance = '1' then
                    first <= weight(0)*attr(0)(8*i+7 downto 8*i);
                    second_term <= weight(1)*attr(1)(8*i+7 downto 8*i);
                    third <= weight(2)*attr(2)(8*i+7 downto 8*i);
                    pair <= resize(first,23)+second_term;
                    rounded <= resize(third,23)+4096;
                    total := pair+rounded;
                    interpolated(8*i+7 downto 8*i) <= total(20 downto 13);
                end if;
            end if;
        end process;
    end generate;

    front_empty <= '1' when valid = "0000000" else '0';
    upstream_empty <= front_empty and not (ask_valid or wait_valid or pal_valid or shade_valid or mix_valid);
    back_empty <= upstream_empty and not (gather_valid or store_valid or reading or clut_early);
    advance <= not valid(6) or ask_ready;

    process(all)
        variable du : octet;
        variable dv : octet;
        variable su : octet;
        variable sv : octet;
    begin
        du := xy(6)(7 downto 0)-unsigned(ax(0)(7 downto 0));
        dv := xy(6)(17 downto 10)-unsigned(ay(0)(7 downto 0));
        if mode(12) = '1' then
            du := 0-du;
        end if;
        if mode(13) = '1' then
            dv := 0-dv;
        end if;
        if rect = '1' then
            su := packet(71 downto 64)+du;
            sv := packet(79 downto 72)+dv;
            rgb <= packet(23 downto 0);
        else
            su := interpolated(31 downto 24);
            sv := interpolated(39 downto 32);
            rgb <= interpolated(23 downto 0);
        end if;
        u <= windowed(su,window_reg(4 downto 0) & "000",window_reg(14 downto 10) & "000");
        v <= windowed(sv,window_reg(9 downto 5) & "000",window_reg(19 downto 15) & "000");
    end process;

    tx <= unsigned'(mode(3 downto 0) & "000000") + u when mode(8) = '1' else
          unsigned'(mode(3 downto 0) & "000000") + shift_right(u,1) when mode(7) = '1' else
          unsigned'(mode(3 downto 0) & "000000") + shift_right(u,2);

    paletted <= textured and not mode(8);
    look_behind <= op(1) or mask(1);

    -- Request stage: check the tags and order what is missing, one line per
    -- clock. The pixel moves on with its last order.
    -- Two more row bits are mixed in so that tall textures spread out.
    tex_slot <= (tex_address(4 downto 3) xor tex_address(13 downto 12)) & tex_address(11 downto 10);
    tex_tag <= tex_address(17 downto 12) & tex_address(9 downto 5);
    need_tex <= '1' when textured = '1'
                      and (tex_known(to_integer(tex_slot)) = '0' or tex_tags(to_integer(tex_slot)) /= tex_tag)
                    else '0';
    need_back <= '1' when look_behind = '1'
                       and (back_known = '0' or back_line /= ask_xy(18 downto 3))
                     else '0';
    ask_tex <= '1' when ask_valid = '1' and need_tex = '1' and tex_ask-tex_out /= 4 else '0';
    ask_back <= '1' when ask_valid = '1'
                      and need_tex = '0'
                      and need_back = '1'
                      and back_ask-back_out /= 4
                      and wait_full = '0'
                    else '0';
    ask_go <= ask_valid and not wait_full
              and ((need_tex and ask_tex and not need_back)
                   or (not need_tex and (ask_back or not need_back)));
    ask_ready <= not ask_valid or ask_go;

    process(clk)
        variable order  : unsigned(16 downto 0);
    begin
        if rising_edge(clk) then
            if ask_ready = '1' then
                ask_valid <= valid(6);
                ask_xy <= xy(6);
                ask_two <= two(6);
                ask_rgb <= rgb;
                tex_address <= mode(4) & v & tx;
                ask_u <= u(1 downto 0);
                tex_asked <= '0';
            elsif ask_tex = '1' then
                tex_asked <= '1';
            end if;
            if ask_tex = '1' then
                tex_tags(to_integer(tex_slot)) <= tex_tag;
            end if;
            order := '1' & ask_xy(18 downto 3);
            if ask_tex = '1' then
                order := '0' & tex_address(18 downto 3);
            end if;
            if ask_tex = '1' or ask_back = '1' then
                orders(to_integer(order_wr(2 downto 0))) <= order;
                order_wr <= order_wr+1;
            end if;
            if ask_tex = '1' then
                tex_known(to_integer(tex_slot)) <= '1';
                tex_ask <= tex_ask+1;
            end if;
            if ask_back = '1' then
                back_known <= '1';
                back_line <= ask_xy(18 downto 3);
                back_ask <= back_ask+1;
            end if;
            if state = idle then
                tex_known <= (others => '0');
            end if;
            -- Between triangles: nothing is in flight in settle.
            if state = normalize or state = settle then
                back_known <= '0';
            end if;
            if reset = '1' then
                ask_valid <= '0';
                tex_known <= (others => '0');
                back_known <= '0';
                order_wr <= (others => '0');
                tex_ask <= (others => '0');
                back_ask <= (others => '0');
            end if;
        end if;
    end process;

    wait_in <= (tex_asked or ask_tex) & ask_back & tex_slot & tex_address(2 downto 0) & ask_u
               & ask_two & ask_xy & ask_rgb;
    wait_out <= waiting(to_integer(wait_rd(3 downto 0)));
    wait_valid <= '1' when wait_wr /= wait_rd else '0';
    wait_full <= '1' when wait_wr-wait_rd = 16 else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if ask_go = '1' then
                waiting(to_integer(wait_wr(3 downto 0))) <= wait_in;
                wait_wr <= wait_wr+1;
            end if;
            if wait_valid = '1' and tex_ready = '1' then
                wait_rd <= wait_rd+1;
            end if;
            if reset = '1' then
                wait_wr <= (others => '0');
                wait_rd <= (others => '0');
            end if;
        end if;
    end process;

    -- Texture stage: the first pixel to use a line files it on the way.
    tex_first <= wait_out(54);
    tex_fill <= tex_fills(to_integer(tex_out(1 downto 0)));
    tex_source <= tex_fill when tex_first = '1' else
                  tex_data(to_integer(wait_out(52 downto 49)));
    fetched <= pick(tex_source, wait_out(48 downto 46));
    tex_ready <= '1' when pal_ready = '1' and (tex_first = '0' or tex_in /= tex_out) else '0';
    tex_take <= wait_valid and tex_ready and tex_first;

    process(clk)
    begin
        if rising_edge(clk) then
            if tex_take = '1' then
                tex_data(to_integer(wait_out(52 downto 49))) <= tex_fill;
                tex_out <= tex_out+1;
            end if;
            if reset = '1' then
                tex_out <= (others => '0');
            end if;
        end if;
    end process;

    -- Palette stage.
    palette_index <= pal_half(7 downto 0);
    clut_line <= clut_data(to_integer(palette_index(7 downto 3)));
    clut_hit <= clut_known(to_integer(palette_index(7 downto 3)));
    clut_entry <= pick(clut_line, palette_index(2 downto 0));
    pal_ready <= not pal_valid or (shade_ready and (clut_hit or not paletted));

    -- Shade stage. A texel of zero is transparent. It goes no further unless
    -- it has a background line to deliver.
    shade_ready <= not shade_valid or mix_ready;
    see_through <= '1' when textured = '1' and texel = 0 else '0';

    process(all)
        variable channel    : component5;
        variable product    : unsigned(12 downto 0);
    begin
        shade_value(15) <= mask(0) or (textured and texel(15));
        for i in 0 to 2 loop
            channel := texel(i*5+4 downto i*5);
            product := channel*shade_rgb(i*8+7 downto i*8);
            if textured = '0' then
                channel := shade_rgb(i*8+7 downto i*8+3);
            elsif op(0) = '0' then
                if product(12) = '1' then
                    channel := "11111";
                else
                    channel := product(11 downto 7);
                end if;
            end if;
            shade_value(i*5+4 downto i*5) <= channel;
        end loop;
    end process;

    -- Blend stage: combine with the background or test its mask bit.
    back_source <= back_fills(to_integer(back_out(1 downto 0))) when mix_back = '1' else back_data;
    behind <= pick(back_source, mix_xy(2 downto 0));
    hand_over <= '1' when gather_valid = '1'
                       and store_valid = '0'
                       and ((mix_valid = '1' and gather_line /= mix_xy(18 downto 3))
                            or (upstream_empty = '1' and state /= emit))
                     else '0';
    mix_ready <= '1' when mix_valid = '0'
                       or ((gather_valid = '0' or store_valid = '0' or gather_line = mix_xy(18 downto 3))
                           and (mix_back = '0' or back_in /= back_out))
                     else '0';
    back_take <= mix_valid and mix_ready and mix_back;

    process(all)
    begin
        mixed <= mix_color;
        if mix_blend = '1' then
            for i in 0 to 2 loop
                mixed(i*5+4 downto i*5) <= combine(
                    behind(i*5+4 downto i*5),
                    mix_color(i*5+4 downto i*5),
                    mode(6 downto 5)
                );
            end loop;
        end if;
    end process;

    process(clk)
        variable u_bits : unsigned(1 downto 0);
    begin
        if rising_edge(clk) then
            if pal_ready = '1' then
                pal_valid <= wait_valid and tex_ready;
                pal_back <= wait_out(53);
                pal_two <= wait_out(43);
                pal_xy <= wait_out(42 downto 24);
                pal_rgb <= wait_out(23 downto 0);
                -- The index shares a register with a direct 15-bit texel.
                u_bits := wait_out(45 downto 44);
                pal_half <= fetched;
                if mode(8) = '0' then
                    if mode(7) = '1' then
                        if u_bits(0) = '1' then
                            pal_half(7 downto 0) <= fetched(15 downto 8);
                        end if;
                    else
                        pal_half(7 downto 0) <= resize(
                            fetched(to_integer(u_bits)*4+3 downto to_integer(u_bits)*4),8);
                    end if;
                end if;
            end if;
            if shade_ready = '1' then
                shade_valid <= pal_valid and (clut_hit or not paletted);
                shade_back <= pal_back;
                shade_xy <= pal_xy;
                shade_two <= pal_two;
                shade_rgb <= pal_rgb;
                if paletted = '1' then
                    texel <= clut_entry;
                else
                    texel <= pal_half;
                end if;
            end if;
            if mix_ready = '1' then
                mix_valid <= shade_valid and (shade_back or not see_through);
                mix_back <= shade_back;
                mix_clear <= see_through;
                mix_xy <= shade_xy;
                mix_two <= shade_two;
                mix_color <= shade_value;
                mix_blend <= op(1) and (not textured or texel(15));
            end if;

            if back_take = '1' then
                back_data <= back_source;
                back_out <= back_out+1;
            end if;
            if done = '1' and reading = '0' then
                store_valid <= '0';
            end if;
            if hand_over = '1' then
                store_valid <= '1';
                stored <= gather;
                store_line <= gather_line;
                store_mask <= gather_mask;
                gather_valid <= '0';
                gather_mask <= x"00";
            end if;
            if mix_valid = '1' and mix_ready = '1' and mix_clear = '0'
               and (mask(1) = '0' or behind(15) = '0') then
                gather_valid <= '1';
                gather_line <= mix_xy(18 downto 3);
                -- Pairs start at an even x and are never blended.
                for i in 0 to 7 loop
                    if i = mix_xy(2 downto 0)
                       or (mix_two = '1' and i/2 = mix_xy(2 downto 1)) then
                        gather(i*16+15 downto i*16) <= mixed;
                        gather_mask(i) <= '1';
                    end if;
                end loop;
            end if;
            if reset = '1' then
                pal_valid <= '0';
                shade_valid <= '0';
                mix_valid <= '0';
                gather_valid <= '0';
                gather_mask <= x"00";
                store_valid <= '0';
                back_out <= (others => '0');
            end if;
        end if;
    end process;

    -- VRAM port. A read keeps it until acknowledged; stores use the rest.
    req <= reading or store_valid;
    wr <= store_valid and not reading;
    address <= read_line & "000" when reading = '1' else store_line & "000";
    color <= stored;
    lanes <= store_mask;
    order_out <= orders(to_integer(order_rd(2 downto 0)));

    process(clk)
    begin
        if rising_edge(clk) then
            if done = '1' and reading = '1' then
                case source is
                    when texture => tex_fills(to_integer(tex_in(1 downto 0))) <= line_data;
                    when background => back_fills(to_integer(back_in(1 downto 0))) <= line_data;
                    when palette => clut_data(to_integer(read_clut)) <= line_data;
                end case;
            end if;
        end if;
    end process;

    process(clk)
        variable index  : unsigned(4 downto 0);
        variable clut_x : unsigned(6 downto 0);
    begin
        if rising_edge(clk) then
            if done = '1' and reading = '1' then
                reading <= '0';
                case source is
                    when texture => tex_in <= tex_in+1;
                    when background => back_in <= back_in+1;
                    when palette => clut_known(to_integer(read_clut)) <= '1';
                end case;
            end if;
            if reading = '0' or done = '1' then
                index := palette_index(7 downto 3);
                if clut_early = '1' then
                    index := "0000" & clut_known(0);
                end if;
                clut_x := unsigned'(clut(5 downto 0) & "0") + index;
                -- A palette read that is just finishing is not repeated.
                if (clut_early = '1' or (pal_valid = '1' and paletted = '1' and clut_hit = '0'))
                   and not (reading = '1' and source = palette) then
                    reading <= '1';
                    source <= palette;
                    read_line <= clut(14 downto 6) & clut_x;
                    read_clut <= index;
                    if clut_known(0) = '1' then
                        clut_early <= '0';
                    end if;
                elsif order_rd /= order_wr then
                    reading <= '1';
                    read_line <= order_out(15 downto 0);
                    order_rd <= order_rd+1;
                    if order_out(16) = '1' then
                        source <= background;
                    else
                        source <= texture;
                    end if;
                end if;
            end if;
            if state = idle then
                clut_known <= (others => '0');
            end if;
            if state = unpack and paletted = '1' and mode(7) = '0' then
                clut_early <= '1';
            end if;
            if reset = '1' then
                reading <= '0';
                clut_known <= (others => '0');
                clut_early <= '0';
                order_rd <= (others => '0');
                tex_in <= (others => '0');
                back_in <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
