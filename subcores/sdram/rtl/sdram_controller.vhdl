library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sdram_controller is
    port (
        clk         : in std_logic;
        reset       : in std_logic;
        mem_clk     : in std_logic;
        mem_reset   : in std_logic;

        -- High once the SDRAM is set up.
        initialized : out std_logic;

        -- Request signals from the host to the controller.
        req         : in std_logic;
        accept      : out std_logic;
        line        : in unsigned(17 downto 0);
        mask        : in std_logic_vector(15 downto 0);
        payload     : in unsigned(127 downto 0);
        word        : in unsigned(1 downto 0);

        -- Reply signals from the controller to the host.
        early       : out std_logic;
        done        : out std_logic;
        reply       : out unsigned(127 downto 0);

        -- Scanout requests.
        scan_toggle : in std_logic;
        scan_line   : in unsigned(15 downto 0);
        scan_bank   : in std_logic;
        scan_ack    : out std_logic;

        -- Scanout write port.
        scan_we     : out std_logic;
        scan_addr   : out unsigned(10 downto 0);
        scan_data   : out unsigned(15 downto 0);

        -- SDRAM pins
        pins        : out std_logic_vector(2 downto 0);
        ba          : out unsigned(1 downto 0);
        a           : out unsigned(12 downto 0);
        dqm         : out std_logic_vector(1 downto 0);
        oe          : out std_logic;
        dq_out      : out unsigned(15 downto 0);
        dq_in       : in unsigned(15 downto 0);
        tap         : in unsigned(1 downto 0)
    );
end entity;

architecture rtl of sdram_controller is
    constant nop        : std_logic_vector(2 downto 0) := "111";
    constant activate   : std_logic_vector(2 downto 0) := "011";
    constant precharge  : std_logic_vector(2 downto 0) := "010";
    constant refresh    : std_logic_vector(2 downto 0) := "001";
    constant mode_set   : std_logic_vector(2 downto 0) := "000";
    constant write_cmd  : std_logic_vector(2 downto 0) := "100";
    constant read_cmd   : std_logic_vector(2 downto 0) := "101";

    signal toggle       : std_logic;
    signal fire         : std_logic;
    signal sync         : std_logic_vector(1 downto 0);
    signal command      : std_logic_vector(2 downto 0);
    signal cmd_address  : unsigned(12 downto 0);
    signal held_address : unsigned(12 downto 0);
    signal cmd_bank     : unsigned(1 downto 0);
    signal held_bank    : unsigned(1 downto 0);
    signal cmd_video    : std_logic;
    signal cmd_start    : unsigned(1 downto 0);
    signal cmd_enables  : std_logic_vector(15 downto 0);
    signal cmd_data     : unsigned(127 downto 0);

    signal is_write     : std_logic;
    signal is_read      : std_logic;
    signal is_video     : std_logic;
    signal write_go     : std_logic;
    signal shifting     : std_logic;
    signal scan_final   : std_logic;
    signal first        : unsigned(1 downto 0);
    signal read_pipe    : std_logic_vector(13 downto 0);
    signal scan_pipe    : std_logic_vector(13 downto 0);
    signal read_beat    : std_logic;
    signal scan_beat    : std_logic;
    signal lane         : std_logic_vector(7 downto 0);
    signal write_pipe   : std_logic_vector(6 downto 0);
    signal incoming     : unsigned(15 downto 0);
    -- Capture read data in the ECP5's pins. The delay from there to the fabric
    -- is not checked, and changes by nanoseconds from one route to the next.
    attribute syn_useioff : boolean;
    attribute ioff_dir  : string;
    attribute syn_useioff of incoming : signal is true;
    attribute ioff_dir of incoming : signal is "input";
    signal data_shift   : unsigned(127 downto 0);
    signal mask_shift   : std_logic_vector(15 downto 0);
    signal scan_position: unsigned(9 downto 0);

    signal scan_sync    : std_logic_vector(1 downto 0);
    signal ack_sync     : std_logic_vector(1 downto 0);
    signal scanning     : std_logic;
    signal ticket       : std_logic;
    signal dest         : std_logic;
    signal source       : unsigned(15 downto 0);
    signal blocks       : unsigned(6 downto 0);
    signal quota        : unsigned(1 downto 0);

    type states is (power_up, run, pre_all, refresh_wait);
    signal state        : states;
    signal init_count   : unsigned(13 downto 0);
    signal refresh_count: unsigned(7 downto 0);
    signal delay        : unsigned(1 downto 0);
    type rows is array(0 to 3) of unsigned(9 downto 0);
    signal opened       : rows;
    signal active       : std_logic_vector(3 downto 0);
    signal have         : std_logic;
    -- This is used to differentiate HDMI framebuffer scanouts from other reads
    signal video        : std_logic;
    signal writing      : std_logic;
    signal target       : unsigned(17 downto 0);
    signal start        : unsigned(1 downto 0);
    signal enables      : std_logic_vector(15 downto 0);
    signal data         : unsigned(127 downto 0);
    signal bank         : unsigned(1 downto 0);
    signal row          : unsigned(9 downto 0);
    signal hit          : std_logic;
    signal column       : std_logic;
    signal can_take     : std_logic;
    signal start_scan   : std_logic;
    -- The last read or write command: clocks since, and what it was.
    signal age          : unsigned(2 downto 0);
    signal gap          : unsigned(2 downto 0);
    signal last_bank    : unsigned(1 downto 0);
    signal last_write   : std_logic;
    signal last_video   : std_logic;
    signal bank_ready   : std_logic;
    -- Reads on their way: bit n is set n clocks after the command left.
    signal flight       : std_logic_vector(5 downto 0);
begin
    fire <= sync(1) xor sync(0);

    process(mem_clk)
        variable launch : std_logic;
    begin
        if rising_edge(mem_clk) then
            sync <= sync(0) & toggle;
            is_write <= '0';
            is_read <= '0';
            if command = write_cmd then
                is_write <= '1';
            end if;
            if command = read_cmd then
                is_read <= '1';
            end if;
            is_video <= cmd_video;

            pins <= nop;
            if write_go = '1' then
                pins <= write_cmd;
            elsif fire = '1' and is_write = '0' then
                pins <= command;
            end if;
            -- By the edge a write leaves on, the next command may be here.
            held_address <= cmd_address;
            held_bank <= cmd_bank;
            if write_go = '1' then
                a <= held_address;
                ba <= held_bank;
            else
                a <= cmd_address;
                ba <= cmd_bank;
            end if;

            write_go <= fire and is_write;
            write_pipe <= write_pipe(5 downto 0) & write_go;
            shifting <= (fire and is_write) or (shifting and not write_pipe(6));
            oe <= (fire and is_write) or shifting;
            dq_out <= data_shift(15 downto 0);
            dqm <= "00";
            if shifting = '1' then
                dqm <= not mask_shift(1 downto 0);
                data_shift <= x"0000" & data_shift(127 downto 16);
                mask_shift <= "00" & mask_shift(15 downto 2);
            else
                data_shift <= cmd_data;
                mask_shift <= cmd_enables;
            end if;

            launch := fire and is_read;
            read_pipe <= read_pipe(12 downto 0) & (launch and not is_video);
            scan_pipe <= scan_pipe(12 downto 0) & (launch and is_video);
            if launch = '1' then
                first <= cmd_start;
            end if;
            case tap is
                when "00" =>
                    read_beat <= or read_pipe(10 downto 3);
                    scan_beat <= or scan_pipe(10 downto 3);
                when "01" =>
                    read_beat <= or read_pipe(11 downto 4);
                    scan_beat <= or scan_pipe(11 downto 4);
                when "10" =>
                    read_beat <= or read_pipe(12 downto 5);
                    scan_beat <= or scan_pipe(12 downto 5);
                when others =>
                    read_beat <= or read_pipe(13 downto 6);
                    scan_beat <= or scan_pipe(13 downto 6);
            end case;
            incoming <= dq_in;
            if read_beat = '1' then
                lane <= lane(6 downto 0) & lane(7);
            else
                lane <= (others => '0');
                lane(to_integer(first & '0')) <= '1';
            end if;
            for i in 0 to 7 loop
                if read_beat = '1' and lane(i) = '1' then
                    reply(16*i+15 downto 16*i) <= incoming;
                end if;
            end loop;

            scan_we <= scan_beat;
            scan_addr <= dest & scan_position;
            scan_data <= incoming;
            if scan_beat = '1' then
                scan_position <= scan_position+1;
                if scan_position(2 downto 0) = 7 and scan_final = '1' then
                    scan_position <= (others => '0');
                    scan_ack <= ticket;
                end if;
            end if;
            -- Set well before the last beat: position 640 to 647.
            scan_final <= '0';
            if scan_position(9 downto 3) = 80 then
                scan_final <= '1';
            end if;
            if mem_reset = '1' then
                sync <= "00";
                pins <= nop;
                oe <= '0';
                write_go <= '0';
                shifting <= '0';
                write_pipe <= (others => '0');
                read_pipe <= (others => '0');
                scan_pipe <= (others => '0');
                scan_position <= (others => '0');
                read_beat <= '0';
                scan_beat <= '0';
                scan_ack <= '0';
                scan_we <= '0';
            end if;
        end if;
    end process;

    -- Line bit 7 (VRAM row parity) picks the bank's low bit, so scanout of
    -- one 480i field and drawing into the other keep separate rows open.
    -- Swapping two address bits keeps the mapping one-to-one.
    bank <= target(17) & target(7);
    row <= target(15 downto 8) & target(16) & target(6);
    hit <= '1' when active(to_integer(bank)) = '1' and opened(to_integer(bank)) = row
               else '0';

    -- Slow clocks between read and write commands.
    gap <= "011" when last_write = '1' else
           "101" when writing = '1' else
           "011" when last_video = '1' or video = '1' else
           "100" when tap(1) = '0'
                 else "101";
    column <= '1' when have = '1'
                   and hit = '1'
                   and age >= gap
                  else '0';
    bank_ready <= '1' when bank /= last_bank
                        or age >= 4
                        or (age = 3 and last_write = '0')
                      else '0';

    can_take <= '1' when state = run
                     and refresh_count /= 0
                     and (have = '0' or column = '1')
                    else '0';
    start_scan <= '1' when scanning = '1'
                       and (req = '0' or quota /= 0)
                      else '0';
    accept <= can_take and req and not start_scan;

    process(clk)
        procedure issue(op : std_logic_vector(2 downto 0); address : unsigned(12 downto 0)) is
        begin
            command <= op;
            cmd_address <= address;
            cmd_bank <= bank;
            toggle <= not toggle;
        end procedure;
    begin
        if rising_edge(clk) then
            scan_sync <= scan_sync(0) & scan_toggle;
            ack_sync <= ack_sync(0) & scan_ack;
            if scanning = '0' and scan_sync(1) /= ticket and ack_sync(1) = ticket then
                scanning <= '1';
                source <= scan_line;
                dest <= scan_bank;
                ticket <= scan_sync(1);
                blocks <= to_unsigned(81,7);
            end if;
            if refresh_count /= 0 then
                refresh_count <= refresh_count-1;
            end if;
            if age /= 7 then
                age <= age+1;
            end if;
            flight <= flight(4 downto 0) & (column and not writing and not video);
            -- At least two fast clocks lie between a word and its use.
            if tap = "00" then
                early <= flight(2);
            else
                early <= flight(3);
            end if;
            if tap(1) = '0' then
                done <= flight(4);
            else
                done <= flight(5);
            end if;

            case state is
                when power_up =>
                    init_count <= init_count + 1;
                    case to_integer(init_count) is
                        when 7400 =>
                            issue(precharge,to_unsigned(1024,13));
                        when 7404 | 7408 | 7412 | 7416 | 7420 | 7424 | 7428 | 7432 =>
                            issue(refresh,to_unsigned(0,13));
                        when 7436 =>
                            issue(mode_set,to_unsigned(16#33#,13));
                        when 7440 =>
                            initialized <= '1';
                            refresh_count <= to_unsigned(238,8);
                            state <= run;
                        when others =>
                            null;
                    end case;
                when run =>
                    if column = '1' then
                        have <= '0';
                        age <= "001";
                        last_bank <= bank;
                        last_write <= writing;
                        last_video <= video;
                        cmd_video <= video;
                        cmd_start <= start;
                        cmd_enables <= enables;
                        cmd_data <= data;
                        if writing = '1' then
                            issue(write_cmd,"0000" & target(5 downto 0) & "000");
                        else
                            issue(read_cmd,"0000" & target(5 downto 0) & start & '0');
                        end if;
                    elsif have = '1' and active(to_integer(bank)) = '0' then
                        issue(activate,"000" & row);
                        opened(to_integer(bank)) <= row;
                        active(to_integer(bank)) <= '1';
                    elsif have = '1' and hit = '0' and bank_ready = '1' then
                        issue(precharge,to_unsigned(0,13));
                        active(to_integer(bank)) <= '0';
                    elsif have = '0' and refresh_count = 0 and age >= 4 then
                        issue(precharge,to_unsigned(1024,13));
                        active <= "0000";
                        delay <= "01";
                        state <= pre_all;
                    end if;
                    if can_take = '1' and start_scan = '1' then
                        have <= '1';
                        video <= '1';
                        writing <= '0';
                        target <= "10" & source;
                        start <= "00";
                        source(6 downto 0) <= source(6 downto 0) + 1;
                        blocks <= blocks - 1;
                        if blocks = 1 then
                            scanning <= '0';
                        end if;
                        if quota /= 0 then
                            quota <= quota-1;
                        end if;
                    elsif accept = '1' then
                        have <= '1';
                        video <= '0';
                        writing <= or mask;
                        target <= line;
                        start <= word;
                        data <= payload;
                        enables <= mask;
                        quota <= "11";
                    end if;
                when pre_all =>
                    if delay = 0 then
                        issue(refresh,to_unsigned(0,13));
                        delay <= "10";
                        state <= refresh_wait;
                        refresh_count <= to_unsigned(238,8);
                    else
                        delay <= delay-1;
                    end if;
                when refresh_wait =>
                    if delay = 0 then
                        state <= run;
                    else
                        delay <= delay-1;
                    end if;
            end case;
            if reset = '1' then
                state <= power_up;
                initialized <= '0';
                active <= "0000";
                toggle <= '0';
                init_count <= (others => '0');
                refresh_count <= (others => '0');
                have <= '0';
                video <= '0';
                writing <= '0';
                age <= "111";
                last_write <= '0';
                last_video <= '0';
                last_bank <= "00";
                target <= (others => '0');
                scan_sync <= "00";
                ack_sync <= "00";
                scanning <= '0';
                ticket <= '0';
                quota <= "11";
                flight <= (others => '0');
                done <= '0';
                early <= '0';
            end if;
        end if;
    end process;
end architecture;
