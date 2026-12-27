library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity gpu is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        -- The scan line or field on screen is odd. Only for the status.
        odd         : in std_logic;

        -- data is a GP1 command if gp1 is true, or a GP0 word if put is true
        gp1         : in std_logic;
        put         : in std_logic;
        get         : in std_logic;
        data        : in unsigned(31 downto 0);
        ready       : out std_logic;
        valid       : out std_logic;
        result      : out unsigned(31 downto 0);
        status      : out unsigned(31 downto 0);
        irq         : out std_logic;

        -- VRAM start address
        display     : out unsigned(18 downto 0);
        -- GP1 mode
        video_mode  : out unsigned(6 downto 0);
        blank       : out std_logic;

        -- VRAM ports
        req         : out std_logic;
        pixel_addr  : out unsigned(18 downto 0);
        write       : out std_logic;
        pixel_lanes : out std_logic_vector(7 downto 0);
        pixel_data  : out unsigned(127 downto 0);
        done        : in std_logic;
        line_in     : in unsigned(127 downto 0);

        -- The parity of the lines on screen, or during vblank of the next ones.
        field       : in std_logic
    );
end entity;

architecture rtl of gpu is
    -- The top three bits of a command
    constant kind_fill      : unsigned(2 downto 0) := "000";
    constant kind_polygon   : unsigned(2 downto 0) := "001";
    constant kind_line      : unsigned(2 downto 0) := "010";
    constant kind_rectangle : unsigned(2 downto 0) := "011";
    constant kind_copy      : unsigned(2 downto 0) := "100";
    constant kind_upload    : unsigned(2 downto 0) := "101";
    constant kind_download  : unsigned(2 downto 0) := "110";

    subtype half is unsigned(15 downto 0);
    type packet_t is array(0 to 11) of unsigned(31 downto 0);

    type states is (command, params, setup, upload, store, copy, download, answer, draw, check_mask);
    signal state            : states;
    signal packet           : packet_t;
    signal index            : natural range 1 to 11;
    signal last             : natural range 0 to 11;
    signal kind             : unsigned(2 downto 0);

    signal direction        : unsigned(1 downto 0);
    signal dma_request      : std_logic;
    -- The GP0(E1h) to GP0(E6h) registers
    signal mode             : unsigned(13 downto 0);
    signal window_reg       : unsigned(19 downto 0);
    signal clip0            : unsigned(19 downto 0);
    signal clip1            : unsigned(19 downto 0);
    signal offset           : unsigned(21 downto 0);
    signal mask             : unsigned(1 downto 0);
    alias set_mask          : std_logic is mask(0);
    alias keep_masked       : std_logic is mask(1);

    -- Fills and transfers: x and y count from the corner at x0 and y0. width
    -- and height are one less than the size.
    signal xy               : unsigned(31 downto 0);
    signal size             : unsigned(31 downto 0);
    signal x0               : unsigned(9 downto 0);
    signal x                : unsigned(9 downto 0);
    signal width            : unsigned(9 downto 0);
    signal y0               : unsigned(8 downto 0);
    signal y                : unsigned(8 downto 0);
    signal height           : unsigned(8 downto 0);
    signal px               : unsigned(9 downto 0);
    signal py               : unsigned(8 downto 0);
    signal end_row          : std_logic;
    signal end_pixel        : std_logic;
    -- The pixels to store. high selects the second one, also when reading.
    signal pair             : unsigned(31 downto 0);
    signal high             : std_logic;
    signal pixel_in         : half;
    signal pixel_out        : half;
    signal last_answer      : std_logic;

    signal draw_start       : std_logic;
    signal draw_finish      : std_logic;
    signal draw_req         : std_logic;
    signal draw_write       : std_logic;
    signal draw_lanes       : std_logic_vector(7 downto 0);
    signal draw_addr        : unsigned(18 downto 0);
    signal draw_data        : unsigned(127 downto 0);
    signal draw_done        : std_logic;
    signal packet_bits      : unsigned(383 downto 0);

    -- 480-line interlace without GP0(E1h) bit 10: drawing and fills skip the
    -- lines of the field on screen, so that software renders only the hidden
    -- field. A skipped write takes one clock and never reaches memory.
    signal interlace        : std_logic;
    signal shown            : std_logic;
    signal draw_skip        : std_logic;
    signal fill_skip        : std_logic;

    -- How many words follow a command, not counting uploaded pixels
    function parameters(op : unsigned(7 downto 0)) return natural is
        variable vertices   : natural range 3 to 4;
        variable count      : natural range 0 to 11;
    begin
        vertices := 4 when op(3) = '1' else 3;
        count := 0;
        case op(7 downto 5) is
            when kind_fill =>
                if op = x"02" then
                    count := 2;
                end if;
            when kind_polygon =>
                count := vertices;
                if op(2) = '1' then
                    count := count+vertices;
                end if;
                if op(4) = '1' then
                    count := count+vertices-1;
                end if;
            when kind_line =>
                count := 3 when op(4) = '1' else 2;
            when kind_rectangle =>
                count := 1;
                if op(2) = '1' then
                    count := count+1;
                end if;
                if op(4 downto 3) = "00" then
                    count := count+1;
                end if;
            when kind_copy =>
                count := 3;
            when kind_upload | kind_download =>
                count := 2;
            when others =>
                null;
        end case;
        return count;
    end function;
begin
    ready <= '1' when state = command or state = params or state = upload else '0';
    valid <= '1' when state = answer else '0';
    with direction select dma_request <=
        '0' when "00",
        valid when "11",
        ready when others;
    status <= odd & direction & ready & valid & ready & dma_request & irq & blank
              & video_mode(5 downto 0) & video_mode(6) & mode(11) & '0'
              & (odd or not video_mode(5)) & mask & mode(10 downto 0);

    kind <= packet(0)(31 downto 29);
    xy <= packet(2) when kind = kind_copy else packet(1);
    size <= packet(3) when kind = kind_copy else packet(2);

    px <= packet(1)(9 downto 0)+x when state = copy else x0+x;
    py <= packet(1)(24 downto 16)+y when state = copy else y0+y;
    -- Fills start at a multiple of 16 and store whole lines.
    end_row <= '1' when x = width or (kind = kind_fill and x(9 downto 3) = width(9 downto 3)) else '0';
    end_pixel <= '1' when end_row = '1' and y = height else '0';

    interlace <= video_mode(5) and video_mode(2) and not mode(10);
    shown <= interlace and (pixel_addr(10) xnor field);
    draw_skip <= '1' when state = draw and draw_write = '1' and shown = '1' else '0';
    fill_skip <= '1' when state = store and kind = kind_fill and shown = '1' else '0';

    draw_start <= '1' when state = setup and (kind = kind_polygon or kind = kind_rectangle) else '0';
    draw_done <= '1' when state = draw and (done = '1' or draw_skip = '1') else '0';
    pack : for i in packet_t'range generate
        packet_bits(32*i+31 downto 32*i) <= packet(i);
    end generate;
    engine : entity work.raster
        port map (
            clk         => clk,
            reset       => reset,
            start       => draw_start,
            packet      => packet_bits,
            mode        => mode,
            window_reg  => window_reg,
            clip0       => clip0,
            clip1       => clip1,
            offset      => offset,
            mask        => mask,
            finish      => draw_finish,
            req         => draw_req,
            wr          => draw_write,
            address     => draw_addr,
            color       => draw_data,
            lanes       => draw_lanes,
            done        => draw_done,
            interlace   => interlace,
            shown       => field,
            line_data   => line_in
        );

    pixel_in <= line_in(16*to_integer(pixel_addr(2 downto 0))+15 downto 16*to_integer(pixel_addr(2 downto 0)));
    process(all)
    begin
        pixel_out <= pair(31 downto 16) when high = '1' else pair(15 downto 0);
        if set_mask = '1' and kind /= kind_fill then
            pixel_out(15) <= '1';
        end if;
    end process;

    process(all)
    begin
        if state = draw then
            req <= draw_req and not draw_skip;
            write <= draw_write and not draw_skip;
            pixel_addr <= draw_addr;
            pixel_lanes <= draw_lanes;
            pixel_data <= draw_data;
        else
            write <= '1' when state = store and fill_skip = '0' else '0';
            req <= '1' when write = '1' or state = copy or state = download or state = check_mask else '0';
            pixel_addr <= py & px;
            for i in pixel_lanes'range loop
                pixel_lanes(i) <= '1' when kind = kind_fill or i = px(2 downto 0) else '0';
                pixel_data(16*i+15 downto 16*i) <= pixel_out;
            end loop;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if gp1 = '1' then
                case to_integer(data(29 downto 24)) is
                    when 1 =>
                        state <= command;
                    when 2 =>
                        irq <= '0';
                    when 3 =>
                        blank <= data(0);
                    when 4 =>
                        direction <= data(1 downto 0);
                    when 5 =>
                        display <= data(18 downto 0);
                    when 8 =>
                        video_mode <= data(6 downto 0);
                    when 16 to 31 =>
                        case data(3 downto 0) is
                            when x"2" => result <= x"000" & window_reg;
                            when x"3" => result <= x"000" & clip0;
                            when x"4" => result <= x"000" & clip1;
                            when x"5" => result <= "0000000000" & offset;
                            when x"7" => result <= x"00000002";
                            when x"8" => result <= x"00000000";
                            when others => null;
                        end case;
                    when others =>
                        null;
                end case;
            end if;

            case state is
                when command =>
                    if put = '1' then
                        packet(0) <= data;
                        index <= 1;
                        last <= parameters(data(31 downto 24));
                        if parameters(data(31 downto 24)) /= 0 then
                            state <= params;
                        end if;
                        case data(31 downto 24) is
                            when x"1f" => irq <= '1';
                            when x"e1" => mode <= data(13 downto 0);
                            when x"e2" => window_reg <= data(19 downto 0);
                            when x"e3" => clip0 <= data(19 downto 0);
                            when x"e4" => clip1 <= data(19 downto 0);
                            when x"e5" => offset <= data(21 downto 0);
                            when x"e6" => mask <= data(1 downto 0);
                            when others => null;
                        end case;
                    end if;
                when params =>
                    if put = '1' then
                        packet(index) <= data;
                        if index = last then
                            state <= setup;
                        else
                            index <= index+1;
                        end if;
                    end if;
                when setup =>
                    x <= (others => '0');
                    y <= (others => '0');
                    high <= '0';
                    x0 <= xy(9 downto 0);
                    y0 <= xy(24 downto 16);
                    width <= size(9 downto 0)-1;
                    height <= size(24 downto 16)-1;
                    case kind is
                        when kind_fill =>
                            pair <= x"0000" & '0' & packet(0)(23 downto 19) & packet(0)(15 downto 11)
                                    & packet(0)(7 downto 3);
                            x0(3 downto 0) <= "0000";
                            width(3 downto 0) <= "1111";
                            if size(9 downto 0) = 0 or size(24 downto 16) = 0 then
                                state <= command;
                            else
                                state <= store;
                            end if;
                        when kind_polygon | kind_rectangle =>
                            state <= draw;
                            -- A textured polygon brings its own texture page.
                            if kind = kind_polygon and packet(0)(26) = '1' then
                                if packet(0)(28) = '1' then
                                    mode(8 downto 0) <= packet(5)(24 downto 16);
                                else
                                    mode(8 downto 0) <= packet(4)(24 downto 16);
                                end if;
                            end if;
                        when kind_copy =>
                            state <= copy;
                        when kind_upload =>
                            state <= upload;
                        when kind_download =>
                            state <= download;
                        when others =>
                            state <= command;
                    end case;
                when draw =>
                    if draw_finish = '1' then
                        state <= command;
                    end if;
                when upload =>
                    if put = '1' then
                        pair <= data;
                        high <= '0';
                        state <= check_mask when keep_masked = '1' else store;
                    end if;
                when copy =>
                    if done = '1' then
                        pair(15 downto 0) <= pixel_in;
                        state <= check_mask when keep_masked = '1' else store;
                    end if;
                when store | download | check_mask =>
                    if fill_skip = '1' then
                        -- A skipped row costs one clock instead of one per line.
                        x <= (others => '0');
                        y <= y+1;
                        if y = height then
                            state <= command;
                        end if;
                    elsif state = check_mask and done = '1' and pixel_in(15) = '0' then
                        state <= store;
                    elsif done = '1' then
                        x <= x+8 when kind = kind_fill else x+1;
                        if end_row = '1' then
                            x <= (others => '0');
                            y <= y+1;
                        end if;
                        if state = download then
                            if high = '1' then
                                result(31 downto 16) <= pixel_in;
                            else
                                result(15 downto 0) <= pixel_in;
                            end if;
                            high <= not high;
                            if end_pixel = '1' or high = '1' then
                                state <= answer;
                                last_answer <= end_pixel;
                            end if;
                        elsif end_pixel = '1' then
                            state <= command;
                        elsif kind = kind_copy then
                            state <= copy;
                        elsif kind = kind_upload then
                            high <= not high;
                            if high = '1' then
                                state <= upload;
                            else
                                state <= check_mask when keep_masked = '1' else store;
                            end if;
                        end if;
                    end if;
                when answer =>
                    if get = '1' then
                        state <= command when last_answer = '1' else download;
                    end if;
            end case;

            if reset = '1' or (gp1 = '1' and data(29 downto 24) = 0) then
                state <= command;
                direction <= "00";
                mode <= (others => '0');
                window_reg <= (others => '0');
                clip0 <= (others => '0');
                clip1 <= (others => '0');
                offset <= (others => '0');
                mask <= "00";
                irq <= '0';
                blank <= '1';
                video_mode <= (others => '0');
                display <= (others => '0');
                result <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
