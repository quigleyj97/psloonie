// DMA channels 0 and 1 with the MDEC, as a movie player uses them: the CPU
// loads the tables and writes the decode command, DMA1 takes one column of
// macroblocks at a time into RAM while DMA0 streams the data. Memory replies
// with random latency.
//   ram.hex   RAM image (words). The CPU-written words are at word 'h800:
//             count, then the words. The data starts at byte 'h4000.
//   +in=N     words of data                +slice=N words per column
//   +slices=N columns                      +block=N words per DMA block
//   out.txt   the output region
module mdec_dma_tb;
    reg clk=0, reset=1;
    always #5 clk=!clk;
    reg access=0, wr=0;
    reg [6:0] addr=0;
    reg [31:0] wd=0;
    wire [31:0] rd, mw, gp_data, mdec_data, status;
    wire irq, busy, req, mdec_write, mdec_read, active;
    wire [3:0] we;
    wire [21:0] ma;
    wire [6:0] mdec_free, mdec_count;
    reg [31:0] mem[0:262143];
    reg [5:0] wait_n=0;
    wire done = req && wait_n==0;
    integer seed=1;
    always @(posedge clk) begin
        if (req && wait_n==0) wait_n <= $urandom(seed) % 6;
        else if (wait_n!=0) wait_n <= wait_n-1;
        if (done && |we) mem[ma[19:2]] <= mw;
    end
    dma transfer(.clk(clk),.reset(reset),.access_en(access),.wr(wr),.addr(addr),.wd(wd),.rd(rd),
        .irq(irq),.busy(busy),.req(req),.ma(ma),.we(we),.mw(mw),.done(done),.mr(mem[ma[19:2]]),
        .line_words(128'b0),.line_valid(4'b0),.line_early(1'b0),.reply(128'b0),
        .gp_write(),.gp_read(),.gp_data(gp_data),.gp_ready(1'b0),.gp_room(1'b0),.gp_valid(1'b0),
        .gp_result(32'b0),.spu_addr(19'b0),.spu_next(),.cd_data(32'b0),.cd_read(),
        .mdec_free(mdec_free),.mdec_count(mdec_count),.mdec_active(active),
        .mdec_write(mdec_write),.mdec_read(mdec_read),.mdec_data(mdec_data));
    reg cpu_data_wr=0, cpu_control_wr=0;
    reg [31:0] cpu_wd=0;
    mdec decoder(.clk(clk),.reset(reset),.data_wr(cpu_data_wr || mdec_write),.data_rd(mdec_read),
        .control_wr(cpu_control_wr),.wd(mdec_write ? gp_data : cpu_wd),.data(mdec_data),
        .status(status),.in_free(mdec_free),.out_count(mdec_count),.active(active));

    task setreg(input [6:0] a, input [31:0] value);
        begin
            while (busy) @(negedge clk);
            addr=a; wd=value; access=1; wr=1;
            @(negedge clk); access=0; wr=0;
        end
    endtask
    task write_data(input [31:0] value);
        begin
            while (busy || mdec_free==0) @(negedge clk);
            cpu_wd=value; cpu_data_wr=1; @(negedge clk); cpu_data_wr=0;
        end
    endtask
    task write_control(input [31:0] value);
        begin cpu_wd=value; cpu_control_wr=1; @(negedge clk); cpu_control_wr=0; end
    endtask
    task wait_channel(input [6:0] base);
        integer t;
        begin
            t=0;
            addr=base+8; #1;
            while (rd[24] && t<4000000) begin
                @(negedge clk); addr=base+8; #1; t=t+1;
            end
            if (t>=4000000) $fatal(1,"Channel at %x stuck, status %08x",base,status);
        end
    endtask

    integer i, n, words_in, slice, slices, block, out, s;
    initial begin
        $readmemh("ram.hex", mem);
        if (!$value$plusargs("in=%d", words_in)) words_in=0;
        if (!$value$plusargs("slice=%d", slice)) slice=0;
        if (!$value$plusargs("slices=%d", slices)) slices=1;
        if (!$value$plusargs("block=%d", block)) block=32;
        repeat(4) @(negedge clk); reset=0;
        setreg('h70,32'h00000088 | 32'h07654321);   // enable DMA0 and DMA1
        write_control(32'h80000000); write_control(32'h60000000);
        n=mem['h800];
        for (i=0;i<n;i=i+1) write_data(mem['h801+i]);
        // The output channel first, as the movie library does, then the input.
        setreg('h10,32'h00080000); setreg('h14,(slice/block)<<16 | block); setreg('h18,32'h01000200);
        setreg('h00,32'h00004000); setreg('h04,(words_in/block)<<16 | block); setreg('h08,32'h01000201);
        for (s=1;s<slices;s=s+1) begin
            wait_channel('h10);
            // The CPU copies the column out here; take a while.
            repeat(200) @(negedge clk);
            setreg('h10,32'h00080000+s*slice*4); setreg('h14,(slice/block)<<16 | block); setreg('h18,32'h01000200);
        end
        wait_channel('h10);
        wait_channel('h00);
        if (mdec_count!=0) $fatal(1,"%0d words left over",mdec_count);
        out=$fopen("out.txt","w");
        for (i=0;i<slice*slices;i=i+1) $fwrite(out,"%08x\n",mem['h20000+i]);
        $fclose(out);
        $finish;
    end
endmodule
