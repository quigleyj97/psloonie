library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.crc32_pkg.all;

-- Copies the BIOS to memory after a reset, then lets the console run. It comes
-- from the microSD card (see sd_disc.vhdl) or the host, whichever starts first.
--
-- The host sends four letters, the BIOS and its CRC-32, least significant byte
-- first. The letters say where the disc is:
--   PSX!  there is none
--   PSCD  on the host, at 1 Mbaud
--   PSCF  on the host, at 3 Mbaud from here on
--   PSCS  on the microSD card, with the host at 3 Mbaud from here on
--
-- Each line is read back before the next one arrives. If that or the CRC fails,
-- the loader waits for another copy. The card is not asked for one, as it checks
-- its own data and starts over by itself.
entity loader is
    generic (
        -- Test benches shorten this.
        last_line   : natural range 0 to 32767 := 32767
    );
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        rx_valid    : in std_logic;
        rx_byte     : in unsigned(7 downto 0);

        -- The BIOS from the card. card_start comes before the first byte, also
        -- when the card starts over, and at least 100 clocks after the last one.
        -- A byte may come only while card_ready is high. card_good is high once
        -- all of them were read without an error.
        card_start  : in std_logic;
        card_valid  : in std_logic;
        card_byte   : in unsigned(7 downto 0);
        card_ready  : out std_logic;
        card_good   : in std_logic;
        -- There is a disc image on the card.
        card_disc   : in std_logic;
        -- The host was first, so the card must stay quiet. Holds until a reset.
        hosted      : out std_logic;

        -- The memory: see psx.vhdl.
        req         : out std_logic;
        line        : out unsigned(17 downto 0);
        mask        : out std_logic_vector(15 downto 0);
        payload     : out unsigned(127 downto 0);
        accept      : in std_logic;
        done        : in std_logic;
        reply       : in unsigned(127 downto 0);

        -- The BIOS is in memory. disc, sd and fast hold from then on.
        loaded      : out std_logic;
        failed      : out std_logic;
        -- In sixteenths.
        progress    : out unsigned(3 downto 0);
        disc        : out std_logic;
        sd          : out std_logic;
        fast        : out std_logic
    );
end entity;

architecture rtl of loader is
    -- Four letters, as they arrive.
    constant psx_alone      : unsigned(31 downto 0) := x"21585350";
    constant psx_disc       : unsigned(31 downto 0) := x"44435350";
    constant psx_disc_fast  : unsigned(31 downto 0) := x"46435350";
    constant psx_disc_sd    : unsigned(31 downto 0) := x"53435350";

    type states is (s_letters, s_receive, s_store, s_verify, s_checksum, s_run);
    signal state        : states;
    signal line_index   : unsigned(14 downto 0);
    signal lane         : unsigned(3 downto 0);
    signal shift        : unsigned(127 downto 0);
    signal crc          : unsigned(31 downto 0);
    signal asked        : std_logic;
    signal last_four    : unsigned(31 downto 0);
    signal from_card    : std_logic;
    signal valid        : std_logic;
    signal octet        : unsigned(7 downto 0);
begin
    valid <= card_valid when from_card = '1' else rx_valid;
    octet <= card_byte when from_card = '1' else rx_byte;
    last_four <= octet & shift(127 downto 104);
    card_ready <= '1' when state = s_receive and from_card = '1' else '0';

    req <= '1' when state = s_store or (state = s_verify and asked = '0') else '0';
    mask <= (others => '1') when state = s_store else (others => '0');
    line <= "111" & line_index;
    payload <= shift;

    loaded <= '1' when state = s_run else '0';
    progress <= line_index(14 downto 11);

    process(clk)
        procedure start_card is
        begin
            line_index <= (others => '0');
            lane <= (others => '0');
            from_card <= '1';
            disc <= card_disc;
            sd <= '1';
            fast <= '1';
            failed <= '0';
            state <= s_receive;
        end procedure;
    begin
        if rising_edge(clk) then
            if valid = '1' then
                shift <= octet & shift(127 downto 8);
            end if;

            case state is
                when s_letters =>
                    line_index <= (others => '0');
                    lane <= (others => '0');
                    crc <= (others => '1');
                    if valid = '1' and (last_four = psx_alone or last_four = psx_disc
                                        or last_four = psx_disc_fast or last_four = psx_disc_sd) then
                        disc <= '0' when last_four = psx_alone else '1';
                        sd <= '1' when last_four = psx_disc_sd else '0';
                        fast <= '1' when last_four = psx_disc_fast or last_four = psx_disc_sd else '0';
                        failed <= '0';
                        hosted <= '1';
                        state <= s_receive;
                    elsif card_start = '1' and hosted = '0' then
                        start_card;
                    end if;
                when s_receive =>
                    if card_start = '1' and from_card = '1' then
                        start_card;
                    elsif valid = '1' then
                        crc <= crc32_byte(crc,octet);
                        lane <= lane+1;
                        if lane = 15 then
                            state <= s_store;
                        end if;
                    end if;
                when s_store =>
                    if accept = '1' then
                        state <= s_verify;
                    end if;
                when s_verify =>
                    if accept = '1' then
                        asked <= '1';
                    end if;
                    if done = '1' then
                        asked <= '0';
                        if reply /= shift then
                            failed <= '1';
                        end if;
                        line_index <= line_index+1;
                        state <= s_checksum when line_index = last_line else s_receive;
                    end if;
                when s_checksum =>
                    if from_card = '1' then
                        if failed = '1' then
                            from_card <= '0';
                            state <= s_letters;
                        elsif card_start = '1' then
                            start_card;
                        elsif card_good = '1' then
                            state <= s_run;
                        end if;
                    elsif valid = '1' then
                        lane <= lane+1;
                        if lane = 3 then
                            if last_four = not crc and failed = '0' then
                                state <= s_run;
                            else
                                failed <= '1';
                                state <= s_letters;
                            end if;
                        end if;
                    end if;
                when s_run =>
                    null;
            end case;

            if reset = '1' then
                state <= s_letters;
                shift <= (others => '0');
                asked <= '0';
                failed <= '0';
                disc <= '0';
                sd <= '0';
                fast <= '0';
                from_card <= '0';
                hosted <= '0';
            end if;
        end if;
    end process;
end architecture;
