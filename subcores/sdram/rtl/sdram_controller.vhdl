library ieee;
use ieee.std_logic_1164.all;

-- SDRAM controller.
-- TODO: scaffolding only. The host and SDRAM chip ports are still to be defined.
entity sdram_controller is
    port (
        clk                 : in std_logic;
        reset               : in std_logic
    );
end entity;

architecture rtl of sdram_controller is
begin
end architecture;
