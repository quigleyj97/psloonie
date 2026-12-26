library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity fabric is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        cpu_req     : in std_logic;
        cpu_line    : in unsigned(17 downto 0);
        cpu_mask    : in std_logic_vector(15 downto 0);
        cpu_payload : in unsigned(127 downto 0);
        cpu_taken   : out std_logic;
        cpu_done    : out std_logic;

        gpu_req     : in std_logic;
        gpu_line    : in unsigned(17 downto 0);
        gpu_mask    : in std_logic_vector(15 downto 0);
        gpu_payload : in unsigned(127 downto 0);
        gpu_taken   : out std_logic;
        gpu_done    : out std_logic;

        spu_req     : in std_logic;
        spu_line    : in unsigned(17 downto 0);
        spu_done    : out std_logic;

        -- The memory controller.
        req         : out std_logic;
        line        : out unsigned(17 downto 0);
        mask        : out std_logic_vector(15 downto 0);
        payload     : out unsigned(127 downto 0);
        accept      : in std_logic;
        done        : in std_logic;

        -- The word a CPU read wants
        cpu_word    : in unsigned(1 downto 0);
        cpu_early   : out std_logic;
        word        : out unsigned(1 downto 0);
        early       : in std_logic
    );
end entity;

architecture rtl of fabric is
    subtype requester is unsigned(1 downto 0);
    constant nobody         : requester := "00";
    constant cpu            : requester := "01";
    constant gpu            : requester := "10";
    constant spu            : requester := "11";
    type requesters is array(0 to 2) of requester;
    -- Whose reads are under way, oldest first.
    signal waiting          : requesters;
    signal busy             : std_logic_vector(3 downto 1);
    signal wants            : std_logic_vector(3 downto 1);
    signal pick             : requester;
    signal prefer_graphics  : std_logic;
    signal writing          : std_logic;
begin
    wants <= (spu_req & gpu_req & cpu_req) and not busy;
    pick <= spu when wants(3) = '1' else
            gpu when wants(2) = '1' and (wants(1) = '0' or prefer_graphics = '1') else
            cpu when wants(1) = '1' else
            nobody;
    req <= or wants;
    line <= cpu_line when pick = cpu else
            gpu_line when pick = gpu else
            spu_line;
    mask <= cpu_mask when pick = cpu else
            gpu_mask when pick = gpu else
            (others => '0');
    payload <= cpu_payload when pick = cpu else gpu_payload;
    word <= cpu_word when pick = cpu else "00";
    writing <= or mask;

    cpu_taken <= '1' when accept = '1' and writing = '1' and pick = cpu else '0';
    gpu_taken <= '1' when accept = '1' and writing = '1' and pick = gpu else '0';
    cpu_early <= '1' when early = '1' and waiting(0) = cpu else '0';
    cpu_done <= '1' when done = '1' and waiting(0) = cpu else '0';
    gpu_done <= '1' when done = '1' and waiting(0) = gpu else '0';
    spu_done <= '1' when done = '1' and waiting(0) = spu else '0';

    process(clk)
        variable queue : requesters;
    begin
        if rising_edge(clk) then
            queue := waiting;
            if done = '1' then
                for i in 1 to 3 loop
                    if queue(0) = i then
                        busy(i) <= '0';
                    end if;
                end loop;
                queue := (queue(1),queue(2),nobody);
            end if;
            if accept = '1' then
                if pick /= spu then
                    prefer_graphics <= not pick(1);
                end if;
                if writing = '0' then
                    for i in 1 to 3 loop
                        if pick = i then
                            busy(i) <= '1';
                        end if;
                    end loop;
                    if queue(0) = nobody then
                        queue(0) := pick;
                    elsif queue(1) = nobody then
                        queue(1) := pick;
                    else
                        queue(2) := pick;
                    end if;
                end if;
            end if;
            waiting <= queue;
            if reset = '1' then
                waiting <= (others => nobody);
                busy <= "000";
                prefer_graphics <= '0';
            end if;
        end if;
    end process;
end architecture;
