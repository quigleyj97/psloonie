// The controller wired to the chip model, as the toplevel for sdram_tb.py.
// TAP is the clock edge that read data is captured on. The chip model delays
// its data to match.
module sdram_sim #(parameter TAP=0)(
    input clk, mem_clk, reset, mem_reset,
    input req, input [17:0] line, input [15:0] mask, input [127:0] payload, input [1:0] word,
    output accept, early, done, initialized, output [127:0] reply,
    input scan_toggle, scan_bank, input [15:0] scan_line,
    output scan_ack, scan_we, output [10:0] scan_addr, output [15:0] scan_data
);
    wire [2:0] pins;
    wire [12:0] a;
    wire [1:0] ba, dqm;
    wire oe;
    wire [15:0] dq_out, dq_in;

    sdram_controller controller(.*, .tap(2'(TAP)));
    sdram_chip #(.TAP(TAP)) chip(.clk(mem_clk), .reset(mem_reset), .corrupt(1'b0),
        .dq_in(dq_out), .dq(dq_in), .*);
endmodule
