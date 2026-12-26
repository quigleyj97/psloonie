library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Simulator test bench for the frontend
entity frontend_sim is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        -- CPU
        tick        : in std_logic;
        hold        : in std_logic;
        pc          : in unsigned(31 downto 0);
        da          : in unsigned(31 downto 0);
        dw          : in unsigned(31 downto 0);
        lanes       : in std_logic_vector(3 downto 0);
        rd          : in std_logic;
        cached      : in std_logic;
        isolated    : in std_logic;
        init        : out std_logic;
        step        : out std_logic;
        insn        : out unsigned(31 downto 0);
        load_data   : out unsigned(31 downto 0);

        dma_busy    : in std_logic;
        dma_req     : in std_logic;
        dma_ma      : in unsigned(21 downto 0);
        dma_we      : in std_logic_vector(3 downto 0);
        dma_mw      : in unsigned(31 downto 0);

        -- Bus monitor
        device      : out std_logic;
        ack         : out std_logic;
        dma_ack     : out std_logic;
        fetch_ack   : out std_logic;
        data_ack    : out std_logic;
        ma          : out unsigned(21 downto 0);
        we          : out std_logic_vector(3 downto 0);
        mw          : out unsigned(31 downto 0);
        mr          : out unsigned(31 downto 0);

        -- Memory
        valid       : out std_logic;
        line        : out unsigned(17 downto 0);
        mask        : out std_logic_vector(15 downto 0);
        payload     : out unsigned(127 downto 0);
        first_word  : out unsigned(1 downto 0);
        idle        : out std_logic;
        taken       : in std_logic;
        done        : in std_logic;
        early       : in std_logic;
        reply       : in unsigned(127 downto 0)
    );
end entity;

architecture sim of frontend_sim is
    signal pending      : std_logic;
    signal is_ram       : std_logic;
    signal a            : unsigned(31 downto 0);
    signal w            : unsigned(31 downto 0);
    signal be           : std_logic_vector(3 downto 0);
    signal response     : unsigned(31 downto 0);
    signal fetch        : std_logic;
    signal fetch_addr   : unsigned(21 downto 0);
    signal posted       : std_logic;
    signal queued       : std_logic;
    signal queue_ack    : std_logic;
    signal queue_addr   : unsigned(20 downto 0);
    signal queue_data   : unsigned(31 downto 0);
    signal queue_lanes  : std_logic_vector(3 downto 0);
    signal req          : std_logic;
    signal line_we      : std_logic_vector(15 downto 0);
    signal line_words   : unsigned(127 downto 0);
    signal line_valid   : std_logic_vector(3 downto 0);
begin
    is_ram <= '1' when a(31 downto 23) = 0 else '0';
    device <= pending and not dma_busy and not queued and not is_ram;
    response <= mr when is_ram = '1' else not a;

    dut : entity work.frontend
        port map (
            clk => clk,
            reset => reset,
            tick => tick,
            stop_cpu => dma_busy or hold,
            pc => pc,
            da => da,
            dw => dw,
            lanes => lanes,
            rd => rd,
            cached => cached,
            isolated => isolated,
            init => init,
            step => step,
            insn => insn,
            load_data => load_data,
            pending => pending,
            a => a,
            w => w,
            be => be,
            complete => device or data_ack,
            response => response,
            fetch => fetch,
            fetch_addr => fetch_addr,
            fetch_done => fetch_ack,
            fetch_data => mr,
            fetch_line => line_words,
            fetch_valid => line_valid,
            fetch_early => early,
            reply => reply,
            reply_done => done,
            invalidate => ack and (or we) and not ma(21),
            write_addr => ma(20 downto 0),
            posted => posted,
            queue_done => queue_ack,
            queued => queued,
            queue_addr => queue_addr,
            queue_data => queue_data,
            queue_lanes => queue_lanes
        );

    bus_port : entity work.cpu_bus
        port map (
            clk => clk,
            reset => reset,
            dma_busy => dma_busy,
            dma_req => dma_req,
            dma_ma => dma_ma,
            dma_we => dma_we,
            dma_mw => dma_mw,
            dma_ack => dma_ack,
            queued => queued,
            queue_addr => queue_addr,
            queue_data => queue_data,
            queue_lanes => queue_lanes,
            queue_ack => queue_ack,
            fetch => fetch,
            fetch_addr => fetch_addr,
            fetch_ack => fetch_ack,
            data_req => pending and is_ram,
            posted => posted,
            data_addr => '0' & a(20 downto 0),
            data_we => be,
            data_mw => w,
            data_ack => data_ack,
            req => req,
            ma => ma,
            we => we,
            mw => mw,
            ack => ack
        );

    lanes_of_line : for i in 0 to 3 generate
        line_we(i*4+3 downto i*4) <= we when ma(3 downto 2) = i else "0000";
    end generate;

    cache : entity work.line_cache
        port map (
            clk => clk,
            reset => reset,
            video => '0',
            req => req,
            addr => ma,
            we => line_we,
            wd => mw & mw & mw & mw,
            ack => ack,
            rd => mr,
            valid => valid,
            line => line,
            mask => mask,
            payload => payload,
            taken => taken,
            done => done,
            reply => reply,
            idle => idle,
            line_words => line_words,
            line_valid => line_valid,
            first_word => first_word,
            early => early
        );
end architecture;
