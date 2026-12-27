library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- XA-ADPCM audio for the CD controller
--
-- start decodes the 18 sound groups of the sector in the controller's
-- buffer into a ring of 37.8 kHz stereo frames: mono samples go to both
-- sides, and 18.9 kHz frames are written twice.
--
-- At each 44.1 kHz sample tick the resampler takes six frames from the
-- ring on every seventh tick (or silence if the ring is empty), applies
-- one of seven 29-tap zigzag tables, then the ATV volume matrix.
entity xa is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        sample_tick : in std_logic;

        -- coding is the subheader byte, sampled with start. flush drops the
        -- frames that are waiting in the ring.
        start       : in std_logic;
        flush       : in std_logic;
        coding      : in unsigned(7 downto 0);
        busy        : out std_logic;

        -- Word 0 is the header, right after the sync pattern.
        rd_addr     : out unsigned(9 downto 0);
        rd_data     : in unsigned(31 downto 0);

        -- 80h is full volume: left to left, left to right, right to right and
        -- right to left.
        mute        : in std_logic;
        atv0        : in unsigned(7 downto 0);
        atv1        : in unsigned(7 downto 0);
        atv2        : in unsigned(7 downto 0);
        atv3        : in unsigned(7 downto 0);
        out_l       : out signed(15 downto 0);
        out_r       : out signed(15 downto 0)
    );
end entity;

architecture rtl of xa is
    subtype s16 is signed(15 downto 0);
    type s16_array is array(natural range <>) of s16;
    type integers is array(natural range <>) of integer;
    type table_set is array(0 to 6) of integers(0 to 28);
    constant ZIGZAG : table_set := (
        (0, 0, 0, 0, 0, -2, 10, -34, 65, -84, 52, 9, -266, 1024, -2680, 9036, 26516, -6016, 3021, -1571, 848, -365, 107, 10, -16, 17, -8, 3, -1),
        (0, 0, 0, -2, 0, 3, -19, 60, -75, 162, -227, 306, -67, -615, 3229, 29883, -4532, 2488, -1471, 882, -424, 166, -27, 5, 6, -8, 3, -1, 0),
        (0, 0, -1, 3, -2, -5, 31, -74, 179, -402, 689, -926, 1272, -1446, 31033, -1446, 1272, -926, 689, -402, 179, -74, 31, -5, -2, 3, -1, 0, 0),
        (0, -1, 3, -8, 6, 5, -27, 166, -424, 882, -1471, 2488, -4532, 29883, 3229, -615, -67, 306, -227, 162, -75, 60, -19, 3, 0, -2, 0, 0, 0),
        (-1, 3, -8, 17, -16, 10, 107, -365, 848, -1571, 3021, -6016, 26516, 9036, -2680, 1024, -266, 9, 52, -84, 65, -34, 10, -1, 0, 1, 0, 0, 0),
        (2, -8, 16, -35, 43, 26, -235, 635, -1352, 2810, -5882, 21472, 15367, -4681, 2062, -839, 347, -68, -23, 70, -35, 17, -5, 0, 0, 0, 0, 0, 0),
        (-5, 17, -35, 70, -23, -68, 347, -839, 2062, -4681, 15367, 21472, -5882, 2810, -1352, 635, -235, 26, 43, -35, 16, -8, 2, 0, 0, 0, 0, 0, 0)
    );
    constant POS : integers(0 to 3) := (0, 60, 115, 98);
    constant NEG : integers(0 to 3) := (0, 0, -52, -55);

    function clamp16(a : signed) return s16 is
        alias aa        : signed(a'length-1 downto 0) is a;
        variable fits   : boolean := true;
    begin
        for i in aa'left - 1 downto 15 loop
            if aa(i) /= aa(aa'left) then
                fits := false;
            end if;
        end loop;
        if fits then
            return aa(15 downto 0);
        end if;
        if aa(aa'left) = '0' then
            return to_signed(32767, 16);
        end if;
        return to_signed(-32768, 16);
    end function;

    -- Frame ring: left in the high half.
    type frame_ram is array(0 to 8191) of std_logic_vector(31 downto 0);
    signal ring             : frame_ram;
    signal wp               : unsigned(12 downto 0);
    signal rp               : unsigned(12 downto 0);
    signal ring_ra          : unsigned(12 downto 0);
    signal ring_q           : std_logic_vector(31 downto 0);
    signal frame            : std_logic_vector(31 downto 0);
    signal ring_we          : std_logic;

    type xstates is (x_idle, x_head, x_head_wait, x_head_data, x_addr, x_wait, x_pred,
                     x_sample, x_again, x_next);
    signal xstate           : xstates;
    signal stereo           : std_logic;
    signal half_rate        : std_logic;
    signal grp              : integer range 0 to 17;
    signal blk              : integer range 0 to 3;
    signal nib              : integer range 0 to 1;
    signal j                : integer range 0 to 27;
    signal shift            : integer range 0 to 12;
    signal filter           : integer range 0 to 3;
    signal t                : signed(3 downto 0);
    signal pred             : signed(23 downto 0);
    signal old_l            : s16;
    signal older_l          : s16;
    signal old_r            : s16;
    signal older_r          : s16;
    signal lbuf             : s16_array(0 to 27);

    type zstates is (z_idle, z_pull, z_pull_wait, z_pull_data, z_mac, z_sum, z_prod, z_vol);
    signal zstate           : zstates;
    signal phase            : integer range 0 to 6;
    signal pulls            : integer range 0 to 5;
    signal tap              : integer range 0 to 30;
    signal sl               : s16;
    signal sr               : s16;
    signal co               : s16;
    signal zl               : s16_array(0 to 31);
    signal zr               : s16_array(0 to 31);
    signal zp               : unsigned(4 downto 0);
    signal ml               : signed(31 downto 0);
    signal mr               : signed(31 downto 0);
    signal acc_l            : signed(39 downto 0);
    signal acc_r            : signed(39 downto 0);
    signal lv               : s16;
    signal rv               : s16;
    signal vl0              : signed(24 downto 0);
    signal vl1              : signed(24 downto 0);
    signal vr0              : signed(24 downto 0);
    signal vr1              : signed(24 downto 0);
begin
    busy <= '1' when xstate /= x_idle or start = '1' else '0';

    process(clk)
    begin
        if rising_edge(clk) then
            if ring_we = '1' then
                ring(to_integer(wp)) <= frame;
            end if;
            ring_q <= ring(to_integer(ring_ra));
        end if;
    end process;

    -- Decoder.
    process(clk)
        variable b      : integer range 0 to 7;
        variable hdr    : unsigned(7 downto 0);
        variable s      : s16;
        variable sh     : integer range 0 to 15;
        variable older  : s16;
        variable old    : s16;
        procedure put(l, r : s16) is
        begin
            frame <= std_logic_vector(l) & std_logic_vector(r);
            ring_we <= '1';
        end procedure;
    begin
        if rising_edge(clk) then
            ring_we <= '0';
            if ring_we = '1' and wp + 1 /= rp then
                wp <= wp + 1;
            end if;
            case xstate is
                when x_idle =>
                    if start = '1' and coding(5 downto 4) = "00" then
                        stereo <= coding(0);
                        half_rate <= coding(2);
                        grp <= 0;
                        blk <= 0;
                        nib <= 0;
                        xstate <= x_head;
                    end if;
                when x_head =>
                    b := blk * 2 + nib;
                    rd_addr <= to_unsigned(3 + 32 * grp + 1 + b / 4, 10);
                    xstate <= x_head_wait;
                when x_head_wait =>
                    xstate <= x_head_data;
                when x_head_data =>
                    b := (blk * 2 + nib) mod 4;
                    hdr := resize(shift_right(rd_data, 8 * b), 8);
                    sh := to_integer(hdr(3 downto 0));
                    if sh > 12 then
                        sh := 9;
                    end if;
                    shift <= sh;
                    filter <= to_integer(hdr(5 downto 4));
                    j <= 0;
                    xstate <= x_addr;
                when x_addr =>
                    rd_addr <= to_unsigned(3 + 32 * grp + 4 + j, 10);
                    xstate <= x_wait;
                when x_wait =>
                    xstate <= x_pred;
                when x_pred =>
                    t <= signed(resize(shift_right(rd_data, 8 * blk + 4 * nib), 4));
                    if stereo = '1' and nib = 1 then
                        old := old_r;
                        older := older_r;
                    else
                        old := old_l;
                        older := older_l;
                    end if;
                    pred <= resize(old * to_signed(POS(filter), 8), 24) +
                            resize(older * to_signed(NEG(filter), 8), 24);
                    xstate <= x_sample;
                when x_sample =>
                    s := clamp16(resize(shift_right(t & x"000", shift), 24) + shift_right(pred + 32, 6));
                    if stereo = '1' and nib = 1 then
                        old_r <= s;
                        older_r <= old_r;
                        put(lbuf(j), s);
                    else
                        old_l <= s;
                        older_l <= old_l;
                        if stereo = '1' then
                            lbuf(j) <= s;
                        else
                            put(s, s);
                        end if;
                    end if;
                    if half_rate = '1' and (stereo = '0' or nib = 1) then
                        xstate <= x_again;
                    else
                        xstate <= x_next;
                    end if;
                when x_again =>
                    ring_we <= '1';   -- second copy of an 18.9 kHz frame
                    xstate <= x_next;
                when x_next =>
                    xstate <= x_head;
                    if j /= 27 then
                        j <= j + 1;
                        xstate <= x_addr;
                    elsif nib = 0 then
                        nib <= 1;
                    elsif blk /= 3 then
                        nib <= 0;
                        blk <= blk + 1;
                    elsif grp /= 17 then
                        nib <= 0;
                        blk <= 0;
                        grp <= grp + 1;
                    else
                        xstate <= x_idle;
                    end if;
            end case;
            if reset = '1' then
                xstate <= x_idle;
                wp <= (others => '0');
                old_l <= (others => '0');
                older_l <= (others => '0');
                old_r <= (others => '0');
                older_r <= (others => '0');
            end if;
        end if;
    end process;

    -- Resampler and volume.
    process(clk)
        variable idx    : unsigned(4 downto 0);
    begin
        if rising_edge(clk) then
            case zstate is
                when z_idle =>
                    if sample_tick = '1' then
                        pulls <= 0;
                        if phase = 0 then
                            zstate <= z_pull;
                        else
                            zstate <= z_mac;
                        end if;
                        tap <= 0;
                        acc_l <= (others => '0');
                        acc_r <= (others => '0');
                    end if;
                when z_pull =>
                    ring_ra <= rp;
                    zstate <= z_pull_wait;
                when z_pull_wait =>
                    zstate <= z_pull_data;
                when z_pull_data =>
                    if rp /= wp then
                        zl(to_integer(zp)) <= signed(ring_q(31 downto 16));
                        zr(to_integer(zp)) <= signed(ring_q(15 downto 0));
                        rp <= rp + 1;
                    else
                        zl(to_integer(zp)) <= (others => '0');
                        zr(to_integer(zp)) <= (others => '0');
                    end if;
                    zp <= zp + 1;
                    if pulls = 5 then
                        zstate <= z_mac;
                    else
                        pulls <= pulls + 1;
                        zstate <= z_pull;
                    end if;
                when z_mac =>
                    -- Three stages: fetch ringbuf[(p - 1 - tap) AND 1Fh] and
                    -- Table[1 + tap], multiply, accumulate.
                    if tap <= 28 then
                        idx := zp - 1 - tap;
                        sl <= zl(to_integer(idx));
                        sr <= zr(to_integer(idx));
                        co <= to_signed(ZIGZAG(phase)(tap), 16);
                    end if;
                    if tap >= 1 and tap <= 29 then
                        ml <= sl * co;
                        mr <= sr * co;
                    end if;
                    if tap >= 2 then
                        acc_l <= acc_l + ml;
                        acc_r <= acc_r + mr;
                    end if;
                    if tap = 30 then
                        zstate <= z_sum;
                    else
                        tap <= tap + 1;
                    end if;
                when z_sum =>
                    lv <= clamp16(shift_right(acc_l, 15));
                    rv <= clamp16(shift_right(acc_r, 15));
                    if phase = 6 then
                        phase <= 0;
                    else
                        phase <= phase + 1;
                    end if;
                    zstate <= z_prod;
                when z_prod =>
                    vl0 <= resize(lv * signed('0' & atv0), 25);
                    vr1 <= resize(lv * signed('0' & atv1), 25);
                    vr0 <= resize(rv * signed('0' & atv2), 25);
                    vl1 <= resize(rv * signed('0' & atv3), 25);
                    zstate <= z_vol;
                when z_vol =>
                    if mute = '1' then
                        out_l <= (others => '0');
                        out_r <= (others => '0');
                    else
                        out_l <= clamp16(shift_right(resize(vl0, 26) + vl1, 7));
                        out_r <= clamp16(shift_right(resize(vr0, 26) + vr1, 7));
                    end if;
                    zstate <= z_idle;
            end case;
            if flush = '1' then
                rp <= wp;
            end if;
            if reset = '1' then
                zstate <= z_idle;
                phase <= 0;
                rp <= (others => '0');
                zp <= (others => '0');
                zl <= (others => (others => '0'));
                zr <= (others => (others => '0'));
                out_l <= (others => '0');
                out_r <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
