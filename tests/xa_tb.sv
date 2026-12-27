// Drives rtl/xa.vhdl from files and logs one "left right" line per tick
// for comparison with tests/xa_model.py:
//   sectors.hex  585 words per sector (the 2340 bytes after the sync)
//   stim.txt     "tick op a b c d e" before that tick:
//                S sector coding / F (flush) / V atv0 atv1 atv2 atv3 mute
module xa_tb;
    reg clk=0, reset=1, sample_tick=0, start=0, flush=0, mute=0;
    always #5 clk=!clk;
    reg [7:0] coding=0, atv0=8'h80, atv1=0, atv2=8'h80, atv3=0;
    wire busy;
    wire [9:0] rd_addr;
    reg [31:0] rd_data, sectors[0:65535];
    wire signed [15:0] l, r;
    integer base=0;
    xa dut(clk,reset,sample_tick,start,flush,coding,busy,rd_addr,rd_data,mute,
        atv0,atv1,atv2,atv3,l,r);
    always @(posedge clk) rd_data <= sectors[base+rd_addr];

    integer stim, out, n, tick, ticks, t_next, a, b, c, d, e;
    reg [7:0] op;
    initial begin
        if (!$value$plusargs("ticks=%d", ticks)) ticks=100;
        $readmemh("sectors.hex", sectors);
        stim=$fopen("stim.txt","r");
        out=$fopen("out.txt","w");
        repeat(4) @(negedge clk); reset=0;
        n=$fscanf(stim,"%d %c %d %d %d %d %d",t_next,op,a,b,c,d,e);
        for (tick=0;tick<ticks;tick=tick+1) begin
            while (n==7 && t_next==tick) begin
                if (op=="S") begin
                    base=a*585; coding=b; start=1; @(negedge clk); start=0;
                    while (busy) @(negedge clk);
                end else if (op=="F") begin
                    flush=1; @(negedge clk); flush=0;
                end else begin
                    atv0=a; atv1=b; atv2=c; atv3=d; mute=e;
                end
                n=$fscanf(stim,"%d %c %d %d %d %d %d",t_next,op,a,b,c,d,e);
            end
            sample_tick=1; @(negedge clk); sample_tick=0;
            repeat(120) @(negedge clk);
            $fwrite(out,"%0d %0d\n",l,r);
        end
        $fclose(out);
        $finish;
    end
endmodule
