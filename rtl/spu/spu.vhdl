library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.spu_pkg.all;

-- 24-voice sound processor
--
-- At each 44.1 kHz sample tick a sequencer runs every voice in turn: the
-- envelope and both volume sweeps, interpolation between four decoded samples,
-- pitch modulation, and the mix into the dry and reverb sums. After the last
-- voice it adds CD audio, the main volumes and the reverb output, then starts
-- the reverb unit on the new sum.
--
-- A voice asks for its next block as soon as it starts one, so a new loop
-- address written during the last block of a loop is a loop late.
--
-- There is no read of the current volumes. The capture buffers raise their
-- interrupts, but nothing is written to them.
entity spu is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        sample_tick : in std_logic;

        -- Register writes, at offsets from 1F801C00h. be is zero for a read;
        -- the bus answers those from its own copy of the registers, and from
        -- envx and ended.
        access_en   : in std_logic;
        be          : in std_logic_vector(3 downto 0);
        addr        : in unsigned(9 downto 0);
        wd          : in unsigned(31 downto 0);
        envx_voice  : in unsigned(4 downto 0);
        envx        : out unsigned(15 downto 0);
        ended       : out std_logic_vector(23 downto 0);

        -- The CPU's and DMA's reads and writes of sound RAM, for one clock each.
        -- ram_be is zero for a read. They are for the interrupt, and for the
        -- reverb unit's copy.
        ram_access  : in std_logic;
        ram_be      : in std_logic_vector(3 downto 0);
        ram_addr    : in unsigned(18 downto 2);
        ram_wd      : in unsigned(31 downto 0);

        -- STATX.6. I_STAT.9 is set when it rises.
        irq         : out std_logic;

        -- The voices' reads of sound RAM, in lines of 16 bytes. mem_req falls after
        -- mem_done.
        mem_req     : out std_logic;
        mem_line    : out unsigned(14 downto 0);
        mem_done    : in std_logic;
        mem_reply   : in unsigned(127 downto 0);

        cd_l        : in signed(15 downto 0);
        cd_r        : in signed(15 downto 0);
        audio_l     : out signed(15 downto 0);
        audio_r     : out signed(15 downto 0);

        -- Stays high once a sample tick came before the last one's work was
        -- done, or a voice got to a block that wasn't decoded yet.
        overrun     : out std_logic
    );
end entity;

architecture rtl of spu is
    -- The weights of four samples for a fraction i are at 0FFh-i, 1FFh-i,
    -- 100h+i and i, oldest sample first.
    constant GAUSS          : u16_array(0 to 511) := (
        x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff",
        x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff", x"ffff",
        x"0000", x"0000", x"0000", x"0000", x"0000", x"0000", x"0000", x"0001",
        x"0001", x"0001", x"0001", x"0002", x"0002", x"0002", x"0003", x"0003",
        x"0003", x"0004", x"0004", x"0005", x"0005", x"0006", x"0007", x"0007",
        x"0008", x"0009", x"0009", x"000a", x"000b", x"000c", x"000d", x"000e",
        x"000f", x"0010", x"0011", x"0012", x"0013", x"0015", x"0016", x"0018",
        x"0019", x"001b", x"001c", x"001e", x"0020", x"0021", x"0023", x"0025",
        x"0027", x"0029", x"002c", x"002e", x"0030", x"0033", x"0035", x"0038",
        x"003a", x"003d", x"0040", x"0043", x"0046", x"0049", x"004d", x"0050",
        x"0054", x"0057", x"005b", x"005f", x"0063", x"0067", x"006b", x"006f",
        x"0074", x"0078", x"007d", x"0082", x"0087", x"008c", x"0091", x"0096",
        x"009c", x"00a1", x"00a7", x"00ad", x"00b3", x"00ba", x"00c0", x"00c7",
        x"00cd", x"00d4", x"00db", x"00e3", x"00ea", x"00f2", x"00fa", x"0101",
        x"010a", x"0112", x"011b", x"0123", x"012c", x"0135", x"013f", x"0148",
        x"0152", x"015c", x"0166", x"0171", x"017b", x"0186", x"0191", x"019c",
        x"01a8", x"01b4", x"01c0", x"01cc", x"01d9", x"01e5", x"01f2", x"0200",
        x"020d", x"021b", x"0229", x"0237", x"0246", x"0255", x"0264", x"0273",
        x"0283", x"0293", x"02a3", x"02b4", x"02c4", x"02d6", x"02e7", x"02f9",
        x"030b", x"031d", x"0330", x"0343", x"0356", x"036a", x"037e", x"0392",
        x"03a7", x"03bc", x"03d1", x"03e7", x"03fc", x"0413", x"042a", x"0441",
        x"0458", x"0470", x"0488", x"04a0", x"04b9", x"04d2", x"04ec", x"0506",
        x"0520", x"053b", x"0556", x"0572", x"058e", x"05aa", x"05c7", x"05e4",
        x"0601", x"061f", x"063e", x"065c", x"067c", x"069b", x"06bb", x"06dc",
        x"06fd", x"071e", x"0740", x"0762", x"0784", x"07a7", x"07cb", x"07ef",
        x"0813", x"0838", x"085d", x"0883", x"08a9", x"08d0", x"08f7", x"091e",
        x"0946", x"096f", x"0998", x"09c1", x"09eb", x"0a16", x"0a40", x"0a6c",
        x"0a98", x"0ac4", x"0af1", x"0b1e", x"0b4c", x"0b7a", x"0ba9", x"0bd8",
        x"0c07", x"0c38", x"0c68", x"0c99", x"0ccb", x"0cfd", x"0d30", x"0d63",
        x"0d97", x"0dcb", x"0e00", x"0e35", x"0e6b", x"0ea1", x"0ed7", x"0f0f",
        x"0f46", x"0f7f", x"0fb7", x"0ff1", x"102a", x"1065", x"109f", x"10db",
        x"1116", x"1153", x"118f", x"11cd", x"120b", x"1249", x"1288", x"12c7",
        x"1307", x"1347", x"1388", x"13c9", x"140b", x"144d", x"1490", x"14d4",
        x"1517", x"155c", x"15a0", x"15e6", x"162c", x"1672", x"16b9", x"1700",
        x"1747", x"1790", x"17d8", x"1821", x"186b", x"18b5", x"1900", x"194b",
        x"1996", x"19e2", x"1a2e", x"1a7b", x"1ac8", x"1b16", x"1b64", x"1bb3",
        x"1c02", x"1c51", x"1ca1", x"1cf1", x"1d42", x"1d93", x"1de5", x"1e37",
        x"1e89", x"1edc", x"1f2f", x"1f82", x"1fd6", x"202a", x"207f", x"20d4",
        x"2129", x"217f", x"21d5", x"222c", x"2282", x"22da", x"2331", x"2389",
        x"23e1", x"2439", x"2492", x"24eb", x"2545", x"259e", x"25f8", x"2653",
        x"26ad", x"2708", x"2763", x"27be", x"281a", x"2876", x"28d2", x"292e",
        x"298b", x"29e7", x"2a44", x"2aa1", x"2aff", x"2b5c", x"2bba", x"2c18",
        x"2c76", x"2cd4", x"2d33", x"2d91", x"2df0", x"2e4f", x"2eae", x"2f0d",
        x"2f6c", x"2fcc", x"302b", x"308b", x"30ea", x"314a", x"31aa", x"3209",
        x"3269", x"32c9", x"3329", x"3389", x"33e9", x"3449", x"34a9", x"3509",
        x"3569", x"35c9", x"3629", x"3689", x"36e8", x"3748", x"37a8", x"3807",
        x"3867", x"38c6", x"3926", x"3985", x"39e4", x"3a43", x"3aa2", x"3b00",
        x"3b5f", x"3bbd", x"3c1b", x"3c79", x"3cd7", x"3d35", x"3d92", x"3def",
        x"3e4c", x"3ea9", x"3f05", x"3f62", x"3fbd", x"4019", x"4074", x"40d0",
        x"412a", x"4185", x"41df", x"4239", x"4292", x"42eb", x"4344", x"439c",
        x"43f4", x"444c", x"44a3", x"44fa", x"4550", x"45a6", x"45fc", x"4651",
        x"46a6", x"46fa", x"474e", x"47a1", x"47f4", x"4846", x"4898", x"48e9",
        x"493a", x"498a", x"49d9", x"4a29", x"4a77", x"4ac5", x"4b13", x"4b5f",
        x"4bac", x"4bf7", x"4c42", x"4c8d", x"4cd7", x"4d20", x"4d68", x"4db0",
        x"4df7", x"4e3e", x"4e84", x"4ec9", x"4f0e", x"4f52", x"4f95", x"4fd7",
        x"5019", x"505a", x"509a", x"50da", x"5118", x"5156", x"5194", x"51d0",
        x"520c", x"5247", x"5281", x"52ba", x"52f3", x"532a", x"5361", x"5397",
        x"53cc", x"5401", x"5434", x"5467", x"5499", x"54ca", x"54fa", x"5529",
        x"5558", x"5585", x"55b2", x"55de", x"5609", x"5632", x"565b", x"5684",
        x"56ab", x"56d1", x"56f6", x"571b", x"573e", x"5761", x"5782", x"57a3",
        x"57c3", x"57e2", x"57ff", x"581c", x"5838", x"5853", x"586d", x"5886",
        x"589e", x"58b5", x"58cb", x"58e0", x"58f4", x"5907", x"5919", x"592a",
        x"593a", x"5949", x"5958", x"5965", x"5971", x"597c", x"5986", x"598f",
        x"5997", x"599e", x"59a4", x"59a9", x"59ad", x"59b0", x"59b2", x"59b3"
    );

    signal reg_we           : std_logic_vector(1 downto 0);
    signal reg_addr         : unsigned(9 downto 2);
    signal reg_data         : unsigned(31 downto 0);

    -- The registers of the voice being processed.
    signal voice_regs       : u16_array(0 to 7);
    alias volume_l          : u16 is voice_regs(0);
    alias volume_r          : u16 is voice_regs(1);
    alias pitch             : u16 is voice_regs(2);
    alias start_addr        : u16 is voice_regs(3);
    alias adsr_low          : u16 is voice_regs(4);
    alias adsr_high         : u16 is voice_regs(5);
    alias new_envx          : u16 is voice_regs(6);
    alias new_loop_addr     : u16 is voice_regs(7);

    -- 1F801D80h to 1F801DBEh
    signal regs             : u16_array(0 to 31);
    alias main_volume_l     : u16 is regs(16#00# / 2);
    alias main_volume_r     : u16 is regs(16#02# / 2);
    alias reverb_volume_l   : u16 is regs(16#04# / 2);
    alias reverb_volume_r   : u16 is regs(16#06# / 2);
    alias irq_addr          : u16 is regs(16#24# / 2);
    alias attr              : u16 is regs(16#2a# / 2);
    alias ram_ctrl          : u16 is regs(16#2c# / 2);
    alias cd_volume_l       : u16 is regs(16#30# / 2);
    alias cd_volume_r       : u16 is regs(16#32# / 2);
    signal modulated        : std_logic_vector(23 downto 0);
    signal noisy            : std_logic_vector(23 downto 0);
    signal echoing          : std_logic_vector(23 downto 0);

    -- Writes that wait for the next tick, and those the current tick applies.
    signal key_on           : std_logic_vector(23 downto 0);
    signal key_off          : std_logic_vector(23 downto 0);
    signal set_envx         : std_logic_vector(23 downto 0);
    signal set_loop         : std_logic_vector(23 downto 0);
    signal key_on_now       : std_logic_vector(23 downto 0);
    signal key_off_now      : std_logic_vector(23 downto 0);
    signal set_envx_now     : std_logic_vector(23 downto 0);
    signal set_loop_now     : std_logic_vector(23 downto 0);

    type phases is (p_attack, p_decay, p_sustain, p_release);
    type voice_state is record
        active      : std_logic;
        phase       : phases;
        level       : s16;
        counter     : u16;
        level_l     : s16;
        counter_l   : u16;
        level_r     : s16;
        counter_r   : u16;
        -- Ticks left before a new sound starts.
        delay       : unsigned(2 downto 0);
        -- The half of the sample buffer that is playing, and the place in it.
        half        : std_logic;
        position    : unsigned(4 downto 0);
        fraction    : unsigned(11 downto 0);
        at_end      : std_logic;
        repeats     : std_logic;
        block_addr  : u16;
        next_addr   : u16;
        loop_addr   : u16;
        -- Software set loop_addr, so loop start flags don't.
        loop_locked : std_logic;
    end record;
    constant voice_off      : voice_state := (
        active      => '0',
        phase       => p_attack,
        level       => (others => '0'),
        counter     => (others => '0'),
        level_l     => (others => '0'),
        counter_l   => (others => '0'),
        level_r     => (others => '0'),
        counter_r   => (others => '0'),
        delay       => (others => '0'),
        half        => '0',
        position    => (others => '0'),
        fraction    => (others => '0'),
        at_end      => '0',
        repeats     => '0',
        block_addr  => (others => '0'),
        next_addr   => (others => '0'),
        loop_addr   => (others => '0'),
        loop_locked => '0'
    );
    type voice_ram is array(0 to 31) of voice_state;
    signal voices           : voice_ram;
    signal voice_we         : std_logic;
    signal voice_wd         : voice_state;
    signal voice_rd         : voice_state;
    signal envx_ram         : u16_array(0 to 31);

    type states is (s_clear, s_idle, s_read, s_load, s_0, s_1, s_2, s_3, s_4, s_5, s_6, s_7, s_8, s_9,
                    s_10, s_11, s_12, s_main_0, s_main_1, s_main_2, s_main_3, s_main_4, s_mix_0,
                    s_mix_1, s_mix_2, s_reverb);
    signal state            : states;
    signal voice            : unsigned(4 downto 0);
    signal v                : voice_state;
    signal playing          : std_logic;
    signal start_block      : std_logic;
    signal end_block        : std_logic;
    signal late             : std_logic;
    signal underrun         : std_logic;

    -- What reads or writes the interrupt address.
    signal voice_hit        : std_logic;
    signal capture_hit      : std_logic;
    signal reverb_hit       : std_logic;
    signal ram_hit          : std_logic;
    -- The halfword each capture buffer is at.
    signal capture_pos      : unsigned(8 downto 0);

    signal noise            : u16;
    signal noise_timer      : unsigned(16 downto 0);

    -- Decoded samples: voice, half, and entry in the block.
    signal samples          : s16_array(0 to 2047);
    signal sample_ra        : unsigned(10 downto 0);
    signal sample_rd        : s16;
    signal sample_we        : std_logic;
    signal sample_wa        : unsigned(10 downto 0);
    signal sample_wd        : s16;
    signal gauss_addr       : unsigned(8 downto 0);
    signal weight           : s16;

    -- One multiplier for the voice, and a pair for left and right.
    signal factor_a         : signed(16 downto 0);
    signal factor_b         : s16;
    signal product          : signed(32 downto 0);
    signal factor_l         : s16;
    signal factor_r         : s16;
    signal gain_l           : s16;
    signal gain_r           : s16;
    signal product_l        : signed(31 downto 0);
    signal product_r        : signed(31 downto 0);

    signal interpolated     : signed(19 downto 0);
    signal sample           : s16;
    signal output           : s16;
    signal last_output      : s16;
    signal step             : unsigned(13 downto 0);
    signal mix_l            : signed(23 downto 0);
    signal mix_r            : signed(23 downto 0);
    signal echo_l           : signed(23 downto 0);
    signal echo_r           : signed(23 downto 0);
    signal dry_l            : signed(19 downto 0);
    signal dry_r            : signed(19 downto 0);
    signal main_level_l     : s16;
    signal main_counter_l   : u16;
    signal main_level_r     : s16;
    signal main_counter_r   : u16;

    signal env_level        : s16;
    signal env_counter      : u16;
    signal env_hold         : std_logic;
    signal env_exponential  : std_logic;
    signal env_decreasing   : std_logic;
    signal env_negative     : std_logic;
    signal env_shift        : unsigned(4 downto 0);
    signal env_step         : unsigned(1 downto 0);
    signal new_level        : s16;
    signal new_counter      : u16;

    signal block_request    : std_logic;
    signal block_addr       : u16;
    signal block_half       : std_logic;
    signal block_first      : std_logic;
    signal block_ready      : std_logic;
    signal block_flags      : unsigned(2 downto 0);

    signal reverb_store     : std_logic;
    signal reverb_start     : std_logic;
    signal reverb_busy      : std_logic;
    signal reverb_in_l      : s16;
    signal reverb_in_r      : s16;
    signal reverb_out_l     : s16;
    signal reverb_out_r     : s16;
begin
    overrun <= late or underrun;
    envx <= envx_ram(to_integer(envx_voice));

    process(clk)
    begin
        if rising_edge(clk) then
            reg_we(0) <= access_en and be(0) and not reset;
            reg_we(1) <= access_en and be(2) and not reset;
            reg_addr <= addr(9 downto 2);
            reg_data <= wd;
            if reg_addr(9 downto 6) = "0110" then
                if reg_we(0) = '1' then
                    regs(to_integer(reg_addr(5 downto 2) & '0')) <= reg_data(15 downto 0);
                end if;
                if reg_we(1) = '1' then
                    regs(to_integer(reg_addr(5 downto 2) & '1')) <= reg_data(31 downto 16);
                end if;
            end if;
            if reset = '1' then
                regs <= (others => (others => '0'));
            end if;
        end if;
    end process;
    modulated <= std_logic_vector(regs(16#12# / 2)(7 downto 0)) & std_logic_vector(regs(16#10# / 2));
    noisy <= std_logic_vector(regs(16#16# / 2)(7 downto 0)) & std_logic_vector(regs(16#14# / 2));
    echoing <= std_logic_vector(regs(16#1a# / 2)(7 downto 0)) & std_logic_vector(regs(16#18# / 2));

    -- A RAM for each voice register, so that a voice gets all of its own at once.
    voice_banks : for i in 0 to 7 generate
        signal bank         : u16_array(0 to 31) := (others => (others => '0'));
    begin
        process(clk)
        begin
            if rising_edge(clk) then
                if reg_we(i mod 2) = '1' and reg_addr(9) = '0' and reg_addr(3 downto 2) = i / 2 then
                    bank(to_integer(reg_addr(8 downto 4))) <=
                        reg_data(16 * (i mod 2) + 15 downto 16 * (i mod 2));
                end if;
                voice_regs(i) <= bank(to_integer(voice));
            end if;
        end process;
    end generate;

    process(clk)
    begin
        if rising_edge(clk) then
            if voice_we = '1' then
                voices(to_integer(voice)) <= voice_wd;
                envx_ram(to_integer(voice)) <= unsigned(voice_wd.level);
            end if;
            voice_rd <= voices(to_integer(voice));
            if sample_we = '1' then
                samples(to_integer(sample_wa)) <= sample_wd;
            end if;
            sample_rd <= samples(to_integer(sample_ra));
            weight <= signed(GAUSS(to_integer(gauss_addr)));
        end if;
    end process;

    decoder : entity work.spu_decoder
        port map (
            clk         => clk,
            reset       => reset,
            voice       => voice,
            request     => block_request,
            address     => block_addr,
            half        => block_half,
            first       => block_first,
            ready       => block_ready,
            flags       => block_flags,
            mem_req     => mem_req,
            mem_line    => mem_line,
            mem_done    => mem_done,
            mem_reply   => mem_reply,
            sample_we   => sample_we,
            sample_addr => sample_wa,
            sample      => sample_wd
        );

    reverb_store <= ram_access when ram_addr(18 downto 16) = "111" else '0';
    reverb : entity work.spu_reverb
        port map (
            clk         => clk,
            reset       => reset,
            reg_we      => reg_we,
            reg_addr    => reg_addr,
            reg_data    => reg_data,
            enable      => attr(7),
            start       => reverb_start,
            in_l        => reverb_in_l,
            in_r        => reverb_in_r,
            busy        => reverb_busy,
            out_l       => reverb_out_l,
            out_r       => reverb_out_r,
            irq_addr    => irq_addr,
            irq_hit     => reverb_hit,
            store       => reverb_store,
            store_addr  => ram_addr(15 downto 2),
            store_be    => ram_be,
            store_data  => ram_wd
        );

    envelope : entity work.spu_envelope
        port map (
            clk         => clk,
            level       => env_level,
            counter     => env_counter,
            hold        => env_hold,
            exponential => env_exponential,
            decreasing  => env_decreasing,
            negative    => env_negative,
            shift       => env_shift,
            step        => env_step,
            new_level   => new_level,
            new_counter => new_counter
        );

    -- In every tick, a voice reads the header of its block and the halfword that
    -- has its position. An address in units of 8 bytes is that of the header, or
    -- of samples 12 to 15.
    voice_hit <= '1' when state = s_0 and playing = '1' and
                          (irq_addr = v.block_addr or
                           (irq_addr = v.block_addr + 1 and v.position(4 downto 2) = 3)) else '0';
    -- The four buffers of 400h bytes from address 0 are all at the same place.
    capture_hit <= '1' when state = s_idle and sample_tick = '1' and ram_ctrl(3 downto 2) /= 0 and
                            irq_addr(15 downto 9) = 0 and irq_addr(6 downto 0) & "00" = capture_pos else '0';
    ram_hit <= '1' when ram_access = '1' and ram_addr = irq_addr & '0' and ram_be /= "1100" else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if (voice_hit or capture_hit or reverb_hit or ram_hit) = '1' and attr(15) = '1' then
                irq <= '1';
            end if;
            -- The enable bit also acknowledges.
            if attr(6) = '0' or reset = '1' then
                irq <= '0';
            end if;
        end if;
    end process;

    -- The envelope unit takes the voice's envelope in s_0 and its volumes in
    -- s_1 and s_2, then the main volumes in s_main_0 and s_main_1.
    process(all)
        variable volume     : u16;
        variable rate       : unsigned(6 downto 0);
    begin
        env_level <= v.level;
        env_counter <= v.counter;
        env_negative <= '0';
        volume := volume_l;
        case state is
            when s_1 =>
                env_level <= v.level_l;
                env_counter <= v.counter_l;
            when s_2 =>
                volume := volume_r;
                env_level <= v.level_r;
                env_counter <= v.counter_r;
            when s_main_0 =>
                volume := main_volume_l;
                env_level <= main_level_l;
                env_counter <= main_counter_l;
            when s_main_1 =>
                volume := main_volume_r;
                env_level <= main_level_r;
                env_counter <= main_counter_r;
            when others =>
                null;
        end case;

        env_hold <= '0';
        if state = s_0 then
            case v.phase is
                when p_attack =>
                    env_exponential <= adsr_low(15);
                    env_decreasing <= '0';
                    rate := adsr_low(14 downto 8);
                when p_decay =>
                    env_exponential <= '1';
                    env_decreasing <= '1';
                    rate := '0' & adsr_low(7 downto 4) & "00";
                when p_sustain =>
                    env_exponential <= adsr_high(15);
                    env_decreasing <= adsr_high(14);
                    rate := adsr_high(12 downto 6);
                when p_release =>
                    env_exponential <= adsr_high(5);
                    env_decreasing <= '1';
                    rate := adsr_high(4 downto 0) & "00";
                    if adsr_high(4 downto 0) = 31 then
                        env_hold <= '1';
                    end if;
            end case;
        else
            env_exponential <= volume(14);
            env_decreasing <= volume(13);
            env_negative <= volume(12);
            rate := volume(6 downto 0);
            if volume(15) = '0' then
                -- Not a sweep: the volume itself, halved.
                env_level <= signed(volume(14 downto 0) & '0');
                env_hold <= '1';
            end if;
        end if;
        if rate = 127 then
            env_hold <= '1';
        end if;
        env_shift <= rate(6 downto 2);
        env_step <= rate(1 downto 0);
    end process;

    process(all)
    begin
        case state is
            when s_6 =>
                -- The voice before, from 0 (silent at -8000h) to nearly 2.
                factor_a <= signed(resize(unsigned(last_output xor x"8000"), 17));
                factor_b <= signed(pitch);
            when s_8 =>
                factor_a <= resize(sample, 17);
                factor_b <= v.level;
            when others =>
                factor_a <= resize(sample_rd, 17);
                factor_b <= weight;
        end case;

        case state is
            when s_main_0 =>
                factor_l <= cd_l;
                factor_r <= cd_r;
                gain_l <= signed(cd_volume_l);
                gain_r <= signed(cd_volume_r);
            when s_mix_0 =>
                factor_l <= clamp16(mix_l);
                factor_r <= clamp16(mix_r);
                gain_l <= main_level_l;
                gain_r <= main_level_r;
            when s_mix_1 =>
                factor_l <= reverb_out_l;
                factor_r <= reverb_out_r;
                gain_l <= signed(reverb_volume_l);
                gain_r <= signed(reverb_volume_r);
            when others =>
                factor_l <= output;
                factor_r <= output;
                if (attr(15) and attr(14)) = '0' then
                    factor_l <= (others => '0');
                    factor_r <= (others => '0');
                end if;
                gain_l <= v.level_l;
                gain_r <= v.level_r;
        end case;
    end process;

    process(clk)
        variable n          : integer range 0 to 31;
        variable w          : voice_state;
        variable taken      : boolean;
        variable keys       : std_logic_vector(23 downto 0);
        variable noise_pos  : unsigned(16 downto 0);
        variable noise_step : std_logic_vector(0 to 7);
        variable fraction   : unsigned(7 downto 0);
        variable total      : unsigned(14 downto 0);
        variable position   : unsigned(4 downto 0);
        variable speed      : u16;
    begin
        if rising_edge(clk) then
            n := to_integer(voice);
            product <= factor_a * factor_b;
            product_l <= factor_l * gain_l;
            product_r <= factor_r * gain_r;
            voice_we <= '0';
            block_request <= '0';
            reverb_start <= '0';
            taken := false;
            if sample_tick = '1' and state /= s_idle and state /= s_clear then
                late <= '1';
            end if;

            fraction := v.fraction(11 downto 4);
            case state is
                when s_clear =>
                    voice_we <= '1';
                    voice_wd <= voice_off;
                    voice <= voice + 1;
                    if voice = 31 then
                        state <= s_idle;
                    end if;
                when s_idle =>
                    if sample_tick = '1' then
                        taken := true;
                        key_on_now <= key_on;
                        key_off_now <= key_off;
                        set_envx_now <= set_envx;
                        set_loop_now <= set_loop;
                        -- The noise steps 4 to 7 times in 20000h shr shift ticks.
                        case attr(9 downto 8) is
                            when "00" => noise_step := "10101010";
                            when "01" => noise_step := "11101010";
                            when "10" => noise_step := "11101110";
                            when others => noise_step := "11111110";
                        end case;
                        noise_pos := shift_left(noise_timer, to_integer(attr(13 downto 10)));
                        if noise_pos(13 downto 0) = 0 and
                           noise_step(to_integer(noise_pos(16 downto 14))) = '1' then
                            noise <= noise(14 downto 0) &
                                     (noise(15) xor noise(12) xor noise(11) xor noise(10) xor '1');
                        end if;
                        noise_timer <= noise_timer + 1;
                        capture_pos <= capture_pos + 1;
                        mix_l <= (others => '0');
                        mix_r <= (others => '0');
                        echo_l <= (others => '0');
                        echo_r <= (others => '0');
                        last_output <= (others => '0');
                        voice <= (others => '0');
                        state <= s_read;
                    end if;

                -- One voice
                when s_read =>
                    state <= s_load;
                when s_load =>
                    w := voice_rd;
                    if set_loop_now(n) = '1' then
                        w.loop_addr := new_loop_addr;
                        w.loop_locked := '1';
                    end if;
                    if set_envx_now(n) = '1' then
                        w.level := signed(new_envx);
                    end if;
                    start_block <= '0';
                    playing <= '0';
                    if key_on_now(n) = '1' then
                        w.active := '1';
                        w.phase := p_attack;
                        w.level := (others => '0');
                        w.counter := (others => '0');
                        w.delay := "100";
                        w.half := '1';
                        w.position := (others => '0');
                        w.fraction := (others => '0');
                        w.next_addr := start_addr;
                        w.loop_locked := '0';
                        ended(n) <= '0';
                        block_request <= '1';
                        block_addr <= start_addr;
                        block_half <= '0';
                        block_first <= '1';
                    elsif key_off_now(n) = '1' and w.active = '1' then
                        w.phase := p_release;
                        w.counter := (others => '0');
                    end if;
                    if w.active = '1' and w.delay = 0 then
                        playing <= '1';
                    elsif w.active = '1' then
                        w.delay := w.delay - 1;
                        if w.delay = 0 then
                            start_block <= '1';
                        end if;
                    end if;
                    v <= w;
                    state <= s_0;
                -- A sample and its weight come two clocks after their
                -- addresses, and their product one clock later.
                when s_0 =>
                    sample_ra <= voice & v.half & v.position;
                    gauss_addr <= '0' & not fraction;
                    state <= s_1;
                when s_1 =>
                    sample_ra <= sample_ra + 1;
                    gauss_addr <= '1' & not fraction;
                    state <= s_2;
                when s_2 =>
                    sample_ra <= sample_ra + 1;
                    gauss_addr <= '1' & fraction;
                    interpolated <= (others => '0');
                    state <= s_3;
                when s_3 =>
                    sample_ra <= sample_ra + 1;
                    gauss_addr <= '0' & fraction;
                    interpolated <= interpolated + scaled(product(31 downto 0));
                    if playing = '1' then
                        v.level <= new_level;
                        v.counter <= new_counter;
                        if v.phase = p_attack and new_level = 16#7fff# then
                            v.phase <= p_decay;
                            v.counter <= (others => '0');
                        elsif v.phase = p_decay and new_level <= (to_integer(adsr_low(3 downto 0)) + 1) * 16#800# then
                            v.phase <= p_sustain;
                            v.counter <= (others => '0');
                        end if;
                    end if;
                    state <= s_4;
                when s_4 =>
                    interpolated <= interpolated + scaled(product(31 downto 0));
                    v.level_l <= new_level;
                    v.counter_l <= new_counter;
                    state <= s_5;
                when s_5 =>
                    interpolated <= interpolated + scaled(product(31 downto 0));
                    v.level_r <= new_level;
                    v.counter_r <= new_counter;
                    state <= s_6;
                when s_6 =>
                    interpolated <= interpolated + scaled(product(31 downto 0));
                    state <= s_7;
                when s_7 =>
                    sample <= clamp16(interpolated);
                    if noisy(n) = '1' then
                        sample <= signed(noise);
                    end if;
                    speed := pitch;
                    -- No effect on voice 0, which gets a factor of 1.
                    if modulated(n) = '1' then
                        speed := unsigned(product(30 downto 15));
                    end if;
                    if speed > 16#3fff# then
                        speed := x"3fff";
                    end if;
                    step <= speed(13 downto 0);
                    state <= s_8;
                when s_8 =>
                    state <= s_9;
                when s_9 =>
                    output <= clamp16(scaled(product(31 downto 0)));
                    if playing = '0' then
                        output <= (others => '0');
                    end if;
                    state <= s_10;
                when s_10 =>
                    last_output <= output;
                    end_block <= '0';
                    if playing = '1' then
                        total := resize(v.fraction, 15) + step;
                        position := v.position + total(14 downto 12);
                        v.fraction <= total(11 downto 0);
                        if position >= 28 then
                            position := position - 28;
                            end_block <= '1';
                        end if;
                        v.position <= position;
                    end if;
                    state <= s_11;
                when s_11 =>
                    mix_l <= mix_l + scaled(product_l);
                    mix_r <= mix_r + scaled(product_r);
                    if echoing(n) = '1' then
                        echo_l <= echo_l + scaled(product_l);
                        echo_r <= echo_r + scaled(product_r);
                    end if;
                    w := v;
                    if end_block = '1' and w.at_end = '1' then
                        ended(n) <= '1';
                        if w.repeats = '0' then
                            w.phase := p_release;
                            w.level := (others => '0');
                            w.counter := (others => '0');
                        end if;
                    end if;
                    if end_block = '1' or start_block = '1' then
                        if block_ready = '0' then
                            underrun <= '1';
                        end if;
                        w.half := not w.half;
                        w.block_addr := w.next_addr;
                        w.at_end := block_flags(0);
                        w.repeats := block_flags(1);
                        if block_flags(2) = '1' and w.loop_locked = '0' then
                            w.loop_addr := w.next_addr;
                        end if;
                        if block_flags(0) = '1' then
                            w.next_addr := w.loop_addr;
                        else
                            w.next_addr := w.next_addr + 2;
                        end if;
                        block_request <= '1';
                        block_addr <= w.next_addr;
                        block_half <= not w.half;
                        block_first <= '0';
                    end if;
                    voice_wd <= w;
                    voice_we <= '1';
                    state <= s_12;
                when s_12 =>
                    if voice = 23 then
                        state <= s_main_0;
                    else
                        voice <= voice + 1;
                        state <= s_read;
                    end if;

                -- CD audio, main volumes and reverb
                when s_main_0 =>
                    state <= s_main_1;
                when s_main_1 =>
                    if attr(0) = '1' then
                        mix_l <= mix_l + scaled(product_l);
                        mix_r <= mix_r + scaled(product_r);
                        if attr(2) = '1' then
                            echo_l <= echo_l + scaled(product_l);
                            echo_r <= echo_r + scaled(product_r);
                        end if;
                    end if;
                    state <= s_main_2;
                when s_main_2 =>
                    state <= s_main_3;
                when s_main_3 =>
                    main_level_l <= new_level;
                    main_counter_l <= new_counter;
                    state <= s_main_4;
                when s_main_4 =>
                    main_level_r <= new_level;
                    main_counter_r <= new_counter;
                    state <= s_mix_0;
                when s_mix_0 =>
                    state <= s_mix_1;
                when s_mix_1 =>
                    dry_l <= scaled(product_l);
                    dry_r <= scaled(product_r);
                    state <= s_mix_2;
                when s_mix_2 =>
                    audio_l <= clamp16(dry_l + scaled(product_l));
                    audio_r <= clamp16(dry_r + scaled(product_r));
                    reverb_in_l <= clamp16(echo_l);
                    reverb_in_r <= clamp16(echo_r);
                    reverb_start <= '1';
                    state <= s_reverb;
                when s_reverb =>
                    if reverb_busy = '0' then
                        state <= s_idle;
                    end if;
            end case;

            -- A write in the clock of a sample tick is for the next one.
            if taken then
                key_on <= (others => '0');
                key_off <= (others => '0');
                set_envx <= (others => '0');
                set_loop <= (others => '0');
            end if;
            keys := (others => '0');
            if reg_we(0) = '1' then
                keys(15 downto 0) := std_logic_vector(reg_data(15 downto 0));
            end if;
            if reg_we(1) = '1' then
                keys(23 downto 16) := std_logic_vector(reg_data(23 downto 16));
            end if;
            for i in keys'range loop
                if keys(i) = '1' and reg_addr = x"62" then
                    key_on(i) <= '1';
                end if;
                if keys(i) = '1' and reg_addr = x"63" then
                    key_off(i) <= '1';
                end if;
                if reg_addr(9) = '0' and reg_addr(8 downto 4) = i and reg_addr(3 downto 2) = "11" then
                    if reg_we(0) = '1' then
                        set_envx(i) <= '1';
                    end if;
                    if reg_we(1) = '1' then
                        set_loop(i) <= '1';
                    end if;
                end if;
            end loop;

            if reset = '1' then
                state <= s_clear;
                voice <= (others => '0');
                key_on <= (others => '0');
                key_off <= (others => '0');
                set_envx <= (others => '0');
                set_loop <= (others => '0');
                ended <= (others => '0');
                late <= '0';
                underrun <= '0';
                noise <= (others => '0');
                noise_timer <= (others => '0');
                capture_pos <= (others => '0');
                main_level_l <= (others => '0');
                main_counter_l <= (others => '0');
                main_level_r <= (others => '0');
                main_counter_r <= (others => '0');
                audio_l <= (others => '0');
                audio_r <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
