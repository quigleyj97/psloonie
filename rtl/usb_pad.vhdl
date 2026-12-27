library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- A low-speed USB gamepad as the PlayStation's digital pad.
--
-- HID reports have no fixed layout, and the descriptor is not parsed. The
-- generics say where each button is in the report, as 8*byte+bit or -1 for
-- none, and which bytes hold the axes of the D-pad. The defaults are for the
-- DragonRise SNES-style gamepad (0079:0011), with its buttons where the
-- PlayStation has them: Y, X, A and B are Square, Triangle, Circle and Cross,
-- and L and R are L1 and R1.
entity usb_pad is
    generic (
        clock_frequency     : positive := 25_000_000;
        -- Test benches shorten these. See usb_host.
        frame_rate          : positive := 1000;
        attach_frames       : positive := 100;
        reset_frames        : positive := 50;
        recovery_frames     : positive := 10;
        request_gap_frames  : positive := 3;
        poll_frames         : positive := 4;

        x_byte              : natural range 0 to 7 := 3;
        y_byte              : natural range 0 to 7 := 4;
        select_bit          : integer range -1 to 63 := 52;
        start_bit           : integer range -1 to 63 := 53;
        l2_bit              : integer range -1 to 63 := -1;
        r2_bit              : integer range -1 to 63 := -1;
        l1_bit              : integer range -1 to 63 := 48;
        r1_bit              : integer range -1 to 63 := 49;
        triangle_bit        : integer range -1 to 63 := 44;
        circle_bit          : integer range -1 to 63 := 45;
        cross_bit           : integer range -1 to 63 := 46;
        square_bit          : integer range -1 to 63 := 47
    );
    port (
        clk                 : in std_logic;
        reset               : in std_logic;

        dp_in               : in std_logic;
        dn_in               : in std_logic;
        dp_out              : out std_logic;
        dn_out              : out std_logic;
        output_enable       : out std_logic;

        connected           : out std_logic;
        -- High while pressed, unlike the controller port, in the order the pad
        -- sends them: Select, L3, R3, Start, Up, Right, Down, Left, L2, R2, L1,
        -- R1, Triangle, Circle, Cross and Square. All low without a gamepad.
        pressed             : out unsigned(15 downto 0)
    );
end entity;

architecture rtl of usb_pad is
    constant pad_up         : natural := 4;
    constant pad_right      : natural := 5;
    constant pad_down       : natural := 6;
    constant pad_left       : natural := 7;

    type bit_map is array(0 to 15) of integer range -1 to 63;
    constant report_bits    : bit_map := (
        0       => select_bit,
        3       => start_bit,
        8       => l2_bit,
        9       => r2_bit,
        10      => l1_bit,
        11      => r1_bit,
        12      => triangle_bit,
        13      => circle_bit,
        14      => cross_bit,
        15      => square_bit,
        others  => -1
    );

    function bytes_needed return positive is
        variable last : natural := maximum(x_byte,y_byte);
    begin
        for i in report_bits'range loop
            if report_bits(i) >= 0 then
                last := maximum(last,report_bits(i)/8);
            end if;
        end loop;
        return last+1;
    end function;
    constant min_length     : positive := bytes_needed;

    signal report_data      : std_logic_vector(63 downto 0);
    signal report_length    : natural range 0 to 8;
    signal report_valid     : std_logic;
    signal x                : unsigned(7 downto 0);
    signal y                : unsigned(7 downto 0);
begin
    host : entity work.usb_host
        generic map (
            clock_frequency     => clock_frequency,
            frame_rate          => frame_rate,
            attach_frames       => attach_frames,
            reset_frames        => reset_frames,
            recovery_frames     => recovery_frames,
            request_gap_frames  => request_gap_frames,
            poll_frames         => poll_frames
        )
        port map (
            clock               => clk,
            reset               => reset,
            dp_in               => dp_in,
            dn_in               => dn_in,
            dp_out              => dp_out,
            dn_out              => dn_out,
            output_enable       => output_enable,
            connected           => connected,
            report_data         => report_data,
            report_length       => report_length,
            report_valid        => report_valid
        );

    x <= unsigned(report_data(8*x_byte+7 downto 8*x_byte));
    y <= unsigned(report_data(8*y_byte+7 downto 8*y_byte));

    process(clk)
    begin
        if rising_edge(clk) then
            -- Reports too short to hold every button are ignored.
            if report_valid = '1' and report_length >= min_length then
                pressed <= (others => '0');
                for i in report_bits'range loop
                    if report_bits(i) >= 0 then
                        pressed(i) <= report_data(report_bits(i));
                    end if;
                end loop;
                pressed(pad_left) <= '1' when x < x"40" else '0';
                pressed(pad_right) <= '1' when x >= x"c0" else '0';
                pressed(pad_up) <= '1' when y < x"40" else '0';
                pressed(pad_down) <= '1' when y >= x"c0" else '0';
            end if;
            if reset = '1' or connected = '0' then
                pressed <= (others => '0');
            end if;
        end if;
    end process;
end architecture;
