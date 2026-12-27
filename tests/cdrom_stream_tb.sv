module cdrom_stream_tb;
    reg clk=0, reset=1, access=0, wr=0;
    always #5 clk=!clk;
    reg [1:0] addr;
    reg [7:0] wd;
    wire [7:0] rd;
    wire irq, request, host_wait, tick, sample_tick, deliver;
    wire [23:0] msf;
    wire signed [15:0] cd_l, cd_r;
    reg [9:0] index=0;
    reg push=0, complete=0, audio=1;
    reg [31:0] word;
    timebase clocks(clk,reset,host_wait,tick,sample_tick);
    cdrom drive(.present(1'b1),.access_en(access),.sector_index(index),.sector_word(word),
        .sector_write(push),.sector_done(complete),.dma_data(),.dma_read(1'b0),.filter_xa(),.*);

    // A sector takes 100,000 of the 233,333 clocks between two of them.
    initial forever begin
        @(negedge clk);
        if (request) begin
            repeat(100000) @(negedge clk);
            for (integer i=0;i<585;i=i+1) begin
                index=i; push=1; complete=i==584;
                word=i==0 ? {8'h02,msf[7:0],msf[15:8],msf[23:16]} :
                     i==1 ? {8'h01,audio ? 8'h64 : 8'h08,16'h0501} : 0;
                @(negedge clk);
            end
            push=0; complete=0; @(negedge clk);
        end
    end
    // The next request waits while the decoder reads a sector that plays.
    integer played=0, delivered=0, since=0;
    reg ready=0;
    reg [23:0] position;
    always @(posedge clk) begin
        since<=since+1;
        if (since==1000 && !request) played<=played+1;
        if (complete) ready<=1;
        if (deliver) begin
            delivered<=delivered+1; position<=msf;
            since<=0; ready<=0;
        end
    end

    task put(input [1:0] a,input [7:0] b);
        begin
            while (deliver) @(negedge clk);
            addr=a; wd=b; access=1; wr=1;
            @(negedge clk); access=0; wr=0;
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
    task setloc(input [23:0] to);
        begin put(2,to[23:16]); put(2,to[15:8]); put(2,to[7:0]); put(1,2); ack(3); end
    endtask
    task next_sector;
        begin @(posedge deliver); repeat(1010) @(negedge clk); end
    endtask
    task expect_at(input [23:0] where);
        if (position!==where) $fatal(1,"At %x, not %x",position,where);
    endtask

    integer prior;
    initial begin
        repeat(3) @(negedge clk); reset=0;
        put(0,1); put(2,31); put(0,0);
        put(2,'hc8); put(1,'h0e); ack(3);
        put(2,1); put(2,5); put(1,'h0d); ack(3);
        setloc(24'h002020); put(1,'h1b); ack(3);
        next_sector; expect_at(24'h002020);

        // Setloc with the next sector on its way: the read goes on until
        // ReadS, here with a sector on its way too.
        repeat(20000) @(negedge clk);
        setloc(24'h004230);
        next_sector; expect_at(24'h002021);
        next_sector; expect_at(24'h002022);
        put(1,'h1b); ack(3);
        next_sector; expect_at(24'h004230);
        next_sector; expect_at(24'h004231);

        // Setloc and ReadS with the next sector ready and waiting.
        repeat(130000) @(negedge clk);
        if (!ready) $fatal(1,"No sector waiting");
        setloc(24'h001010); put(1,'h1b); ack(3);
        next_sector; expect_at(24'h001010);

        // ReadS as the old sector falls due: it must not play.
        setloc(24'h003030);
        repeat(211000) @(negedge clk);
        prior=delivered;
        if (since<213333 || since>=233000) $fatal(1,"ReadS mistimed: %0d",since);
        put(1,'h1b);
        ack(3);
        if (delivered!=prior) $fatal(1,"Old sector delivered after ReadS");
        next_sector; expect_at(24'h003030);

        // SeekL uses the stored position, and so does the read after it.
        setloc(24'h005050); put(1,'h15); ack(3); ack(2);
        put(1,'h1b); ack(3);
        next_sector; expect_at(24'h005050);

        // XA keeps playing while an interrupt waits for the CPU...
        put(1,'h11); wait(irq);
        prior=played;
        repeat(3) next_sector;
        expect_at(24'h005053);
        if (played!=prior+3) $fatal(1,"XA waited for the CPU");
        // ...but a sector for the CPU does wait.
        audio=0;
        wait(request); wait(!request);
        prior=delivered;
        repeat(260000) @(negedge clk);
        if (delivered!=prior || !ready) $fatal(1,"Data sector did not wait");
        ack(3);
        ack(1);
        $finish;
    end
    initial #60000000 $fatal(1,"CD stream timeout");
endmodule
