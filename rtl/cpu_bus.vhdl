library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity cpu_bus is
    port (
        clk         : in std_logic;
        reset       : in std_logic;

        dma_busy    : in std_logic;
        dma_req     : in std_logic;
        dma_ma      : in unsigned(21 downto 0);
        dma_we      : in std_logic_vector(3 downto 0);
        dma_mw      : in unsigned(31 downto 0);
        dma_ack     : out std_logic;

        -- The oldest store the CPU has moved on from.
        queued      : in std_logic;
        queue_addr  : in unsigned(20 downto 0);
        queue_data  : in unsigned(31 downto 0);
        queue_lanes : in std_logic_vector(3 downto 0);
        queue_ack   : out std_logic;

        fetch       : in std_logic;
        fetch_addr  : in unsigned(21 downto 0);
        fetch_ack   : out std_logic;

        -- The latest access. posted: a store that may still join the queue.
        data_req    : in std_logic;
        posted      : in std_logic;
        data_addr   : in unsigned(21 downto 0);
        data_we     : in std_logic_vector(3 downto 0);
        data_mw     : in unsigned(31 downto 0);
        data_ack    : out std_logic;

        -- The memory port.
        req         : out std_logic;
        ma          : out unsigned(21 downto 0);
        -- Zero without req, as the cache needs.
        we          : out std_logic_vector(3 downto 0);
        mw          : out unsigned(31 downto 0);
        ack         : in std_logic
    );
end entity;

architecture rtl of cpu_bus is
    signal held         : std_logic;
    signal held_dma     : std_logic;
    signal dma_owner    : std_logic;
    signal fetching     : std_logic;
begin
    dma_owner <= held_dma when held = '1' else
                 dma_busy and not queued and not posted;
    fetching <= fetch and not queued and not posted;
    req <= dma_req when dma_owner = '1' else
           queued or fetch or data_req;

    process(clk)
    begin
        if rising_edge(clk) then
            held <= not reset and req and not ack;
            held_dma <= dma_owner;
        end if;
    end process;

    ma <= dma_ma when dma_owner = '1' else
          '0' & queue_addr when queued = '1' else
          fetch_addr when fetching = '1' else
          data_addr;
    we <= dma_we when dma_owner = '1' else
          queue_lanes when queued = '1' else
          "0000" when fetching = '1' else
          data_we when data_req = '1' else
          "0000";
    mw <= dma_mw when dma_owner = '1' else
          queue_data when queued = '1' else
          data_mw;

    dma_ack <= ack and dma_owner;
    queue_ack <= ack and not dma_owner and queued;
    fetch_ack <= ack and not dma_owner and fetching;
    data_ack <= ack and not dma_owner and data_req and not queued and not fetching;
end architecture;
