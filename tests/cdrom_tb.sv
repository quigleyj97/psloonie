// A read through the DMA controller: BCD rollover, GetlocP track time, a late
// transport, SCEx counters and a Pause with a sector on its way.
module cdrom_tb;
    reg clk=0, reset=1, access=0, wr=0;
    always #5 clk=!clk;
    reg [1:0] addr;
    reg [7:0] wd;
    wire [7:0] rd;
    wire irq, request, pop, host_wait;
    wire [23:0] msf;
    wire [31:0] data;
    reg [9:0] index;
    reg push=0, complete=0;
    wire tick, sample_tick, deliver;
    wire [15:0] cd_l, cd_r;
    timebase clocks(clk,reset,host_wait,tick,sample_tick);
    cdrom drive(.present(1'b1),.access_en(access),.sector_index(index),
        .sector_word(32'h43210000+index),.sector_write(push),.sector_done(complete),
        .dma_data(data),.dma_read(pop),.filter_xa(),.*);

    reg write_dma=0;
    reg [6:0] regno;
    reg [31:0] value;
    wire busy,req;
    wire [21:0] ma;
    wire [31:0] mw;
    wire [3:0] we;
    integer cycles=0, words=0;
    wire done=req && cycles%7==0;
    dma transfer(.clk(clk),.reset(reset),.access_en(write_dma),.wr(write_dma),
        .addr(regno),.wd(value),.rd(),.irq(),.busy(busy),.req(req),.ma(ma),.we(we),.mw(mw),
        .done(done),.mr(32'b0),.line_words(128'b0),.line_valid(4'b0),.line_early(1'b0),.reply(128'b0),
        .gp_write(),.gp_data(),.gp_ready(1'b0),.gp_room(1'b0),.gp_read(),.gp_valid(1'b0),.gp_result(32'b0),
        .spu_addr(19'b0),.spu_next(),.cd_data(data),.cd_read(pop),
        .mdec_free(7'b0),.mdec_count(7'b0),.mdec_active(1'b0),.mdec_write(),.mdec_read(),.mdec_data(32'b0));
    always @(posedge clk) begin
        cycles<=cycles+1;
        if (done) begin
            if (we!==15 || ma!==4096+words*4 || mw!==32'h43210003+words)
                $fatal(1,"DMA word %d addr %x data %x",words,ma,mw);
            words<=words+1;
        end
    end
    task put(input [1:0] a,input [7:0] b);
        begin
            while (deliver) @(negedge clk);
            addr=a; wd=b; access=1; wr=1;
            @(negedge clk); access=0; wr=0;
        end
    endtask
    task set_dma(input [6:0] a,input [31:0] b);
        begin
            regno=a; value=b; write_dma=1;
            @(negedge clk); write_dma=0;
        end
    endtask
    // GetlocP: track, index, track-relative MSF, then absolute MSF.
    task getlocp(input [47:0] expected);
        reg [63:0] got;
        begin
            put(1,'h11); ack(3);
            addr=1;
            for (integer i=0;i<8;i=i+1) begin
                #1 got[i*8+:8]=rd;
                access=1; @(negedge clk); access=0;
            end
            if (got!=={expected[7:0],expected[15:8],expected[23:16],
                       expected[31:24],expected[39:32],expected[47:40],16'h0101})
                $fatal(1,"GetlocP %x",got);
        end
    endtask
    task ack(input [2:0] code);
        begin
            wait(irq); @(negedge clk);
            put(0,1); addr=3; #1;
            if (rd!=={5'b11100,code}) $fatal(1,"Unexpected interrupt %x",rd);
            put(3,31); put(0,0);
        end
    endtask
    initial begin
        repeat(3) @(negedge clk); reset=0;
        put(0,1); put(2,31); put(0,0);
        put(2,'h80); put(1,'h0e); ack(3);
        put(2,'h09); put(2,'h59); put(2,'h74); put(1,2); ack(3);
        put(1,6); ack(3);
        if (!request || msf!==24'h095974) $fatal(1,"Wrong address");
        for (integer i=0;i<585;i=i+1) begin
            index=i; push=1; complete=i==584; @(negedge clk);
        end
        push=0; complete=0;
        if (irq) $fatal(1,"Early DataReady");
        ack(1);
        if (!request || msf!==24'h100000) $fatal(1,"BCD rollover");
        put(3,'h80); addr=0; #1;
        if (!rd[6]) $fatal(1,"Empty after BFRD");
        set_dma('h70,'h8000); set_dma('h30,4096);
        set_dma('h34,'h10200); set_dma('h38,'h11000000);
        wait(busy); wait(!busy); @(negedge clk);
        if (words!=512 || rd[6]) $fatal(1,"Wrong length");
        getlocp(48'h095774_095974);
        // A slow transport can exceed a sector interval. Emulated time
        // must stop while the serial link can still complete the transfer.
        wait(host_wait);
        repeat(1000) begin
            @(negedge clk);
            if (tick || irq || !request) $fatal(1,"Incorrect host wait");
        end
        complete=1; @(negedge clk); complete=0;
        ack(1);
        if (host_wait || !request || msf!==24'h100001) $fatal(1,"Host recovery");
        getlocp(48'h095800_100000);
        // Test 19h,05h: SCEx counters 00h,00h, as on an unmodified console.
        put(2,5); put(1,'h19); ack(3);
        for (integer i=0;i<2;i=i+1) begin
            addr=0; #1 if (!rd[5]) $fatal(1,"SCEx counters short");
            addr=1; #1 if (rd!==0) $fatal(1,"SCEx counter %x",rd);
            access=1; @(negedge clk); access=0;
        end
        addr=0; #1 if (rd[5]) $fatal(1,"SCEx counters long");
        put(1,9); ack(3); ack(2);
        complete=1; @(negedge clk); complete=0;
        repeat(230000) @(negedge clk);
        if (irq || request) $fatal(1,"Cancelled sector delivered");
        $finish;
    end
    initial #9000000 $fatal(1,"CD timeout");
endmodule
