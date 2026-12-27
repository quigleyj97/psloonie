library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- The low speed devices at 1F801000h: interrupt controller, root counters,
-- controller port and memory control registers.
entity io is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        tick        : in std_logic;
        access_en   : in std_logic;
        addr        : in unsigned(11 downto 0);
        be          : in std_logic_vector(3 downto 0);
        wd          : in unsigned(31 downto 0);
        rd          : out unsigned(31 downto 0);

        gpu_irq     : in std_logic;
        cd_irq      : in std_logic;
        dma_irq     : in std_logic;
        spu_irq     : in std_logic;
        irq         : out std_logic;

        -- The parameter of the GPU's GP1(08h) command.
        video_mode  : in unsigned(6 downto 0);
        vblank      : out std_logic;
        -- GPUSTAT.31
        odd         : out std_logic;
        -- Interlace field on screen, or the next one during vblank, when
        -- software starts drawing the following frame.
        shown       : out std_logic;

        -- Digital pad in slot 1, low while pressed. Slot 2 is empty.
        buttons     : in unsigned(15 downto 0);

        -- Memory card in slot 1. card_send marks a byte sent in card_tx. For
        -- that byte, the card then says whether it drives card_reply, whether
        -- it will pull /ACK low, and whether it is not ready to do so yet.
        -- Without a card, tie card_speaks, card_answer and card_hold low.
        card_select : out std_logic;
        card_send   : out std_logic;
        card_tx     : out unsigned(7 downto 0);
        card_speaks : in std_logic;
        card_reply  : in unsigned(7 downto 0);
        card_answer : in std_logic;
        card_hold   : in std_logic
    );
end entity;

architecture rtl of io is
    constant line_ticks     : natural := 2150;
    constant hblank_start   : natural := 1620;
    constant vblank_start   : natural := 240;
    constant ntsc_last_line : natural := 262;
    constant pal_last_line  : natural := 313;

    alias mode_width        : unsigned(1 downto 0) is video_mode(1 downto 0);
    alias mode_pal          : std_logic is video_mode(3);
    alias mode_interlace    : std_logic is video_mode(5);
    alias mode_368          : std_logic is video_mode(6);

    signal wr               : std_logic;
    signal port_addr        : unsigned(11 downto 0);

    -- Video timing
    signal h                : unsigned(11 downto 0);
    signal v                : unsigned(8 downto 0);
    signal field            : std_logic;
    signal hblank           : std_logic;
    signal last_line        : natural range 0 to 511;
    -- Spreads dots pulses of dot over the ticks of a line.
    signal phase            : unsigned(11 downto 0);
    signal dots             : unsigned(11 downto 0);
    signal dot              : std_logic;

    signal timer_access     : std_logic;
    signal timer_irq        : std_logic_vector(2 downto 0);
    signal timer_rd         : unsigned(15 downto 0);

    -- Controller port
    signal ctrl             : unsigned(15 downto 0);
    alias ctrl_tx_enable    : std_logic is ctrl(0);
    alias ctrl_select       : std_logic is ctrl(1);
    alias ctrl_ack_irq      : std_logic is ctrl(12);
    alias ctrl_slot         : std_logic is ctrl(13);
    signal baud             : unsigned(15 downto 0);
    signal serial_mode      : unsigned(15 downto 0);
    signal rx               : unsigned(7 downto 0);
    signal rx_ready         : std_logic;
    signal joy_irq          : std_logic;
    -- Ticks until the /ACK of the byte being sent.
    signal serial_delay     : unsigned(10 downto 0);
    signal serial_idle      : std_logic;
    -- Bytes sent since the pad was selected, up to seven.
    signal pos              : unsigned(2 downto 0);
    signal talking          : std_logic;
    signal ack              : std_logic;
    signal ack_late         : std_logic;

    -- Interrupt controller
    signal stat             : unsigned(10 downto 0);
    signal mask             : unsigned(10 downto 0);
    signal lines            : unsigned(10 downto 0);
    signal prev             : unsigned(10 downto 0);

    -- Memory control
    type config_array is array(0 to 15) of unsigned(31 downto 0);
    signal config_regs      : config_array;
    signal ram_size         : unsigned(31 downto 0);
begin
    wr <= or be;
    port_addr <= addr(11 downto 2) & "00";

    hblank <= '1' when h >= hblank_start else '0';
    vblank <= '1' when v >= vblank_start else '0';
    odd <= not vblank and field when mode_interlace = '1' else
           not vblank and v(0);
    shown <= field xor vblank;
    last_line <= pal_last_line when mode_pal = '1' else ntsc_last_line;
    dots <= to_unsigned(487,12) when mode_368 = '1' else
            to_unsigned(341,12) when mode_width = 0 else
            to_unsigned(426,12) when mode_width = 1 else
            to_unsigned(682,12) when mode_width = 2 else
            to_unsigned(853,12);
    dot <= '1' when phase >= line_ticks else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if tick = '1' then
                if dot = '1' then
                    phase <= phase + dots - line_ticks;
                else
                    phase <= phase + dots;
                end if;
                h <= h+1;
                if h = line_ticks-1 then
                    h <= (others => '0');
                    v <= v+1;
                    if v = last_line then
                        v <= (others => '0');
                        field <= not field;
                    end if;
                end if;
            end if;
            if reset = '1' then
                h <= (others => '0');
                v <= (others => '0');
                field <= '0';
                phase <= (others => '0');
            end if;
        end if;
    end process;

    timer_access <= '1' when access_en = '1' and addr(11 downto 6) = "000100" else '0';
    counters : entity work.timers
        port map (
            clk         => clk,
            reset       => reset,
            tick        => tick,
            hblank      => hblank,
            vblank      => vblank,
            dot         => dot,
            access_en   => timer_access,
            wr          => wr,
            addr        => addr(5 downto 0),
            wd          => wd(15 downto 0),
            rd          => timer_rd,
            irq         => timer_irq
        );

    card_select <= ctrl_select and not ctrl_slot;
    card_send <= '1' when access_en = '1'
                      and wr = '1'
                      and port_addr = x"040"
                      and ctrl_tx_enable = '1'
                     else '0';
    card_tx <= wd(7 downto 0);
    serial_idle <= '1' when serial_delay = 0 else '0';

    process(clk)
        variable heard  : std_logic;
    begin
        if rising_edge(clk) then
            if tick = '1' and serial_idle = '0' then
                serial_delay <= serial_delay-1;
                -- The BIOS checks for a premature IRQ while polling RXRDY.
                -- Data becomes readable before the controller pulls /ACK low.
                if serial_delay = 66 and card_speaks = '1' then
                    rx <= card_reply;
                end if;
                if serial_delay = 65 then
                    rx_ready <= '1';
                end if;
                if serial_delay = 1 then
                    ack_late <= card_answer;
                    if ack = '1' and ctrl_ack_irq = '1' then
                        joy_irq <= '1';
                    end if;
                end if;
            end if;
            -- The card answers when it is ready, which can be much later.
            if ack_late = '1' and card_hold = '0' then
                ack_late <= '0';
                if card_answer = '1' and ctrl_ack_irq = '1' then
                    joy_irq <= '1';
                end if;
            end if;

            if access_en = '1' and port_addr = x"040" then
                rx_ready <= '0';
                if card_send = '1' then
                    ack_late <= '0';
                    -- The last byte is polled within the BIOS timeout. Use the
                    -- programmed baud reload for eight bits, plus ACK turnaround.
                    if baud >= 16 and baud < 248 then
                        serial_delay <= (baud(7 downto 0) & "000") + 64;
                    else
                        serial_delay <= to_unsigned(1152,11);
                    end if;

                    -- A digital pad answers only address 01h and command 42h. It
                    -- leaves /ACK high for the DualShock commands (43h, 45h, ...).
                    heard := '0';
                    if card_select = '1' then
                        case pos is
                            when "000" => heard := '1' when wd(7 downto 0) = x"01" else '0';
                            when "001" => heard := talking when wd(7 downto 0) = x"42" else '0';
                            when others => heard := talking;
                        end case;
                    end if;
                    talking <= heard;
                    ack <= '0';
                    if pos < 4 then
                        ack <= heard;
                    end if;
                    if pos /= 7 then
                        pos <= pos+1;
                    end if;

                    -- The reply is under way before the pad has heard this byte.
                    rx <= x"ff";
                    if talking = '1' then
                        case pos is
                            when "001" => rx <= x"41";
                            when "010" => rx <= x"5a";
                            when "011" => rx <= buttons(7 downto 0);
                            when "100" => rx <= buttons(15 downto 8);
                            when others => null;
                        end case;
                    end if;
                end if;
            end if;

            if access_en = '1' and port_addr = x"048" then
                if be(0) = '1' then
                    serial_mode <= wd(15 downto 0);
                end if;
                if be(2) = '1' then
                    ctrl <= wd(31 downto 16) and x"3faf";
                    if wd(20) = '1' then
                        joy_irq <= '0';
                    end if;
                    if wd(17) = '0' then
                        pos <= (others => '0');
                        serial_delay <= (others => '0');
                        ack_late <= '0';
                    end if;
                end if;
            end if;
            if access_en = '1' and wr = '1' and addr = x"04e" then
                baud <= wd(31 downto 16);
            end if;

            -- JOY_CTRL.6 resets the port.
            if reset = '1' or (access_en = '1' and port_addr = x"048" and be(2) = '1' and wd(22) = '1') then
                serial_mode <= (others => '0');
                ctrl <= (others => '0');
                baud <= (others => '0');
                pos <= (others => '0');
                rx <= x"ff";
                rx_ready <= '0';
                joy_irq <= '0';
                serial_delay <= (others => '0');
                ack <= '0';
                ack_late <= '0';
            end if;
        end if;
    end process;

    lines <= '0' & spu_irq & '0' & joy_irq & unsigned(timer_irq) & dma_irq & cd_irq & gpu_irq & vblank;
    irq <= or (stat and mask);

    process(clk)
        variable kept   : unsigned(10 downto 0);
    begin
        if rising_edge(clk) then
            prev <= lines;
            kept := stat;
            if access_en = '1' and wr = '1' then
                if port_addr = x"070" then
                    kept := stat and wd(10 downto 0);
                end if;
                if port_addr = x"074" then
                    mask <= wd(10 downto 0);
                end if;
                if port_addr = x"060" then
                    ram_size <= wd;
                end if;
                if addr(11 downto 6) = 0 then
                    config_regs(to_integer(addr(5 downto 2))) <= wd;
                end if;
            end if;
            -- Requests are latched when they start, even while acknowledged.
            stat <= kept or (lines and not prev);
            if reset = '1' then
                stat <= (others => '0');
                mask <= (others => '0');
                prev <= (others => '0');
                ram_size <= x"00000b88";
            end if;
        end if;
    end process;

    process(all)
    begin
        rd <= (others => '0');
        case port_addr is
            when x"040" =>
                rd <= rx & rx & rx & rx;
            when x"044" =>
                rd(0) <= '1';
                rd(1) <= rx_ready;
                rd(2) <= serial_idle;
                rd(9) <= joy_irq;
            when x"048" =>
                rd <= ctrl & serial_mode;
            when x"04c" =>
                rd <= baud & x"0000";
            when x"054" =>
                rd <= x"00000005";
            when x"060" =>
                rd <= ram_size;
            when x"070" =>
                rd <= resize(stat,32);
            when x"074" =>
                rd <= resize(mask,32);
            when others =>
                if addr(11 downto 6) = 0 then
                    rd <= config_regs(to_integer(addr(5 downto 2)));
                elsif addr(11 downto 6) = 4 then
                    rd <= resize(timer_rd,32);
                end if;
        end case;
    end process;
end architecture;
