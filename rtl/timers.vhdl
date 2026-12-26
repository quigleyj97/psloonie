library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Root counters
entity timers is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        tick        : in std_logic;
        hblank      : in std_logic;
        vblank      : in std_logic;
        dot         : in std_logic;
        access_en   : in std_logic;
        wr          : in std_logic;
        addr        : in unsigned(5 downto 0);
        wd          : in unsigned(15 downto 0);
        rd          : out unsigned(15 downto 0);

        irq         : out std_logic_vector(2 downto 0)
    );
end entity;

architecture rtl of timers is
    type count_array is array(0 to 2) of unsigned(15 downto 0);
    type mode_array is array(0 to 2) of unsigned(12 downto 0);
    signal counts       : count_array;
    signal targets      : count_array;
    signal modes        : mode_array;
    signal index        : integer range 0 to 3;
    signal reg          : unsigned(1 downto 0);

    signal divider      : unsigned(2 downto 0);
    signal eighth       : std_logic;
    signal prev_h       : std_logic;
    signal prev_v       : std_logic;
    signal hstart       : std_logic;
    signal vstart       : std_logic;
begin
    index <= to_integer(addr(5 downto 4));
    reg <= addr(3 downto 2);
    hstart <= hblank and not prev_h;
    vstart <= vblank and not prev_v;
    eighth <= '1' when divider = 7 else '0';

    process(all)
    begin
        rd <= (others => '0');
        if index /= 3 then
            case reg is
                when "00" => rd <= counts(index);
                when "01" => rd <= "000" & modes(index);
                when "10" => rd <= targets(index);
                when others => null;
            end case;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if tick = '1' then
                prev_h <= hblank;
                prev_v <= vblank;
                divider <= divider+1;
            end if;
            if reset = '1' then
                divider <= (others => '0');
                prev_h <= '0';
                prev_v <= '0';
            end if;
        end if;
    end process;

    channels : for i in 0 to 2 generate
        signal count            : unsigned(15 downto 0);
        signal target           : unsigned(15 downto 0);
        signal mode             : unsigned(12 downto 0);
        alias sync_enable       : std_logic is mode(0);
        alias sync_mode         : unsigned(1 downto 0) is mode(2 downto 1);
        alias target_resets     : std_logic is mode(3);
        alias target_irq        : std_logic is mode(4);
        alias overflow_irq      : std_logic is mode(5);
        alias irq_repeats       : std_logic is mode(6);
        alias irq_toggles       : std_logic is mode(7);
        alias clock_source      : unsigned(1 downto 0) is mode(9 downto 8);
        alias irq_n             : std_logic is mode(10);
        alias target_reached    : std_logic is mode(11);
        alias overflow_reached  : std_logic is mode(12);

        signal pulse            : std_logic;
        signal blank            : std_logic;
        signal start            : std_logic;
        signal run              : std_logic;
        signal at_target        : std_logic;
        signal at_overflow      : std_logic;
        -- The next pulse does not count: a value just written, or a zero just
        -- reached by a reset at the target, lasts for one more.
        signal hold             : std_logic;
        -- Whether a one-shot interrupt has already been requested.
        signal fired            : std_logic;
        -- Whether a blank has started since the mode was written.
        signal synced           : std_logic;
    begin
        counts(i) <= count;
        targets(i) <= target;
        modes(i) <= mode;
        irq(i) <= not irq_n;

        -- Counter 0 can count dots, 1 lines and 2 every eighth tick.
        pulse <= not clock_source(1) or eighth when i = 2 else
                 not clock_source(0) or dot when i = 0 else
                 not clock_source(0) or hstart;
        blank <= hblank when i = 0 else vblank;
        start <= hstart when i = 0 else vstart;
        -- Counter 2 has no blank to follow. It stops in modes 0 and 3.
        run <= '1' when sync_enable = '0' else
               sync_mode(1) xor sync_mode(0) when i = 2 else
               not blank when sync_mode = 0 else
               '1' when sync_mode = 1 else
               blank when sync_mode = 2 else
               synced;
        at_target <= '1' when count = target else '0';
        at_overflow <= '1' when count = x"ffff" else '0';

        process(clk)
        begin
            if rising_edge(clk) then
                if tick = '1' then
                    -- Without toggling, a request lasts one tick.
                    if irq_toggles = '0' then
                        irq_n <= '1';
                    end if;
                    if start = '1' then
                        synced <= '1';
                    end if;
                    if i /= 2 and sync_enable = '1' and start = '1'
                       and (sync_mode = 1 or sync_mode = 2) then
                        count <= (others => '0');
                    elsif run = '1' and pulse = '1' then
                        hold <= '0';
                        if hold = '0' then
                            count <= count+1;
                            if at_target = '1' then
                                target_reached <= '1';
                            end if;
                            if at_overflow = '1' then
                                overflow_reached <= '1';
                            end if;
                            if at_target = '1' and target_resets = '1' then
                                count <= (others => '0');
                                hold <= '1';
                            end if;
                            if ((at_target = '1' and target_irq = '1')
                                or (at_overflow = '1' and overflow_irq = '1'))
                               and (irq_repeats = '1' or fired = '0') then
                                irq_n <= irq_toggles and not irq_n;
                                fired <= '1';
                            end if;
                        end if;
                    end if;
                end if;

                if access_en = '1' and index = i then
                    -- Reading the mode clears its two flags.
                    if reg = 1 then
                        target_reached <= '0';
                        overflow_reached <= '0';
                    end if;
                    if wr = '1' then
                        case reg is
                            when "00" =>
                                count <= wd;
                                hold <= '1';
                            when "01" =>
                                mode <= "001" & wd(9 downto 0);
                                count <= (others => '0');
                                hold <= '1';
                                fired <= '0';
                                synced <= '0';
                            when "10" =>
                                target <= wd;
                            when others =>
                                null;
                        end case;
                    end if;
                end if;

                if reset = '1' then
                    mode <= (10 => '1', others => '0');
                    count <= (others => '0');
                    target <= (others => '0');
                    hold <= '0';
                    fired <= '0';
                    synced <= '0';
                end if;
            end if;
        end process;
    end generate;
end architecture;
