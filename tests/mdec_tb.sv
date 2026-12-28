// Drives rtl/mdec/mdec.vhdl from in.txt and logs to out.txt for comparison with
// tests/mdec_model.py. Each line of input is "op hex":
//   W word   write 1F801820h, once there is room
//   C word   write 1F801824h, and log "R status" if that is a reset
//   S 0      log "S status"
//   N count  wait for that many clocks
//   D 0      wait until everything is decoded and read, and log "D status"
// Words that come out are read with random stalls and logged as "O word".
module mdec_tb;
    reg clk=0, reset=1, data_wr=0, data_rd=0, control_wr=0;
    always #5 clk=!clk;
    reg [31:0] wd=0;
    wire [31:0] data, status;
    wire [6:0] in_free, out_count;
    wire active;
    mdec dut(.*);

    integer fin, fout, n, seed, stall_in, stall_out;
    reg [7:0] op;
    reg [31:0] value;
    // Nothing may come out after active goes low, until there is new input.
    reg drained=0;

    always @(negedge clk)
        data_rd <= !reset && out_count!=0 && ($urandom(seed) % 100) >= stall_out;
    always @(posedge clk) begin
        if (data_rd && !(control_wr && wd[31])) $fwrite(fout,"O %08x\n",data);
        if (drained && (active || out_count!=0)) $fatal(1,"A word came late");
        if (!reset && status[31]!==(out_count==0)) $fatal(1,"Status says empty with %0d words",out_count);
        if (!reset && status[30]!==(in_free==0)) $fatal(1,"Status says full with room for %0d",in_free);
    end

    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed=1;
        if (!$value$plusargs("stall_in=%d", stall_in)) stall_in=30;
        if (!$value$plusargs("stall_out=%d", stall_out)) stall_out=40;
        fin=$fopen("in.txt","r");
        fout=$fopen("out.txt","w");
        repeat(4) @(negedge clk); reset=0;
        @(negedge clk);
        while ($fscanf(fin,"%c %h\n",op,value)==2) begin
            if (op=="W") begin
                while (in_free==0 || ($urandom(seed) % 100) < stall_in) @(negedge clk);
                drained=0; wd=value; data_wr=1; @(negedge clk); data_wr=0;
            end else if (op=="C") begin
                wd=value; control_wr=1; @(negedge clk); control_wr=0;
                if (value[31]) $fwrite(fout,"R %08x\n",status);
            end else if (op=="S") begin
                $fwrite(fout,"S %08x\n",status);
            end else if (op=="N") begin
                repeat(value) @(negedge clk);
            end else if (op=="D") begin
                n=0;
                while ((active || out_count!=0) && n<2000000) begin @(negedge clk); n=n+1; end
                if (n>=2000000) $fatal(1,"Decoder did not finish, status %08x",status);
                drained=1;
                repeat(8) @(negedge clk);
                $fwrite(fout,"D %08x\n",status);
            end
        end
        $fclose(fout);
        $finish;
    end
endmodule
