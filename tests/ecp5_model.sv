`timescale 1ps/1ps
// Models of the ECP5 primitives in targets/ulx3s, for simulation.

// Sends D0, then D1, in each clock. Both are captured on the rising edge.
module ODDRX1F(input SCLK,RST,D0,D1,output reg Q);
    reg next_bit;
    always @(posedge SCLK) begin Q<=D0; next_bit<=D1; end
    always @(negedge SCLK) Q<=next_bit;
endmodule

// A PLL with its feedback from CLKOP. All CPHASE and FPHASE must be the same.
// PHASESTEP's falling edge moves CLKOS3 by an eighth of the VCO's period.
module EHXPLLL #(
    parameter PLLRST_ENA="", INTFB_WAKE="", STDBY_ENABLE="", DPHASE_SOURCE="DISABLED",
              OUTDIVIDER_MUXA="", OUTDIVIDER_MUXB="", OUTDIVIDER_MUXC="", OUTDIVIDER_MUXD="", FEEDBK_PATH="",
              CLKOP_ENABLE="", CLKOS_ENABLE="", CLKOS3_ENABLE="",
    parameter int CLKI_DIV=1, CLKFB_DIV=1, CLKOP_DIV=1, CLKOS_DIV=1, CLKOS3_DIV=1,
              CLKOP_CPHASE=0, CLKOS_CPHASE=0, CLKOS3_CPHASE=0, CLKOP_FPHASE=0, CLKOS_FPHASE=0, CLKOS3_FPHASE=0
)(
    input RST,STDBY,CLKI,CLKFB,PHASESEL0,PHASESEL1,PHASEDIR,PHASESTEP,PHASELOADREG,PLLWAKESYNC,ENCLKOP,
    output bit CLKOP,CLKOS,CLKOS3,LOCK
);
    localparam real VCO=40000.0*CLKI_DIV/(CLKFB_DIV*CLKOP_DIV), START=100000;
    int ahead=0;
    initial if (CLKOS_CPHASE!=CLKOP_CPHASE || (CLKOS3_ENABLE=="ENABLED" && CLKOS3_CPHASE!=CLKOP_CPHASE))
        $fatal(1,"The model starts with all outputs in phase");
    // Edge n of an output, from the start each time so that the outputs do
    // not drift apart.
    initial for (longint n=1;;n++) begin #(START+real'(n*CLKOP_DIV)*VCO/2-$realtime) CLKOP=!CLKOP; end
    initial for (longint n=1;;n++) begin #(START+real'(n*CLKOS_DIV)*VCO/2-$realtime) CLKOS=!CLKOS; end
    initial if (CLKOS3_ENABLE=="ENABLED")
        for (longint n=1;;n++) begin #(START+real'(n*CLKOS3_DIV)*VCO/2-real'(ahead)*VCO/8-$realtime) CLKOS3=!CLKOS3; end
    initial #1000000 LOCK=1;
    always @(negedge PHASESTEP) if (LOCK && DPHASE_SOURCE=="ENABLED") begin
        if ({PHASESEL1,PHASESEL0}!=2) $fatal(1,"Not CLKOS3");
        if (PHASEDIR) ahead++; else ahead--;
    end
endmodule
