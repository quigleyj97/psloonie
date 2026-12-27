// Which sectors reach the XA decoder, the host or neither, and the volume
// controls. Every sector holds a constant level, so its output is easy to tell.
module cdrom_audio_tb;
    reg clk=0, reset=1, access=0, wr=0;
    always #5 clk=!clk;
    reg [1:0] addr=0;
    reg [7:0] wd=0;
    wire [7:0] rd;
    wire irq, request, host_wait, deliver, filter_xa;
    wire [23:0] msf;
    wire signed [15:0] cd_l, cd_r;
    reg [9:0] index=0;
    reg [31:0] word=0;
    reg push=0, complete=0;
    // Samples are as fast as the resampler allows, to empty its queue sooner.
    reg [6:0] divider=0;
    always @(posedge clk) divider<=divider+1'b1;
    cdrom drive(.tick(!host_wait),.sample_tick(&divider),.present(1'b1),.access_en(access),
        .sector_index(index),.sector_word(word),.sector_write(push),.sector_done(complete),
        .dma_data(),.dma_read(1'b0),.*);

    // Left at 1000h and right at 2000h, from sound groups with shift and filter 0.
    reg [31:0] subheader;
    reg short_sector=0;
    initial forever begin
        @(negedge clk);
        if (request) begin
            for (integer i=0;i<(short_sector ? 3 : 585);i=i+1) begin
                index=i; push=1; complete=i==(short_sector ? 2 : 584);
                word=i==0 ? {8'h02,msf[7:0],msf[15:8],msf[23:16]} :
                     i==1 ? subheader :
                     i<3 || (i-3)%32<4 ? 0 : 32'h21212121;
                @(negedge clk);
            end
            push=0; complete=0; @(negedge clk);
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
    // The resampler passes 0.905 of a constant level.
    function near(input signed [15:0] value,input integer level);
        near=value*1000>=level*905-1000*(level/32) && value*1000<=level*905+1000*(level/32);
    endfunction
    task expect_level(input integer left,right);
        begin
            repeat(6000) @(negedge clk);
            if (!near(cd_l,left) || !near(cd_r,right))
                $fatal(1,"Output %0d %0d, not from %0d %0d",cd_l,cd_r,left,right);
        end
    endtask
    // Read one sector from silence, and leave the drive reading.
    task read(input [7:0] mode,input [31:0] sub);
        begin
            put(1,'h09); ack(3); ack(2);
            put(2,mode); put(1,'h0e); ack(3);
            if (filter_xa!==(mode[6] || mode[3])) $fatal(1,"filter_xa in mode %x",mode);
            expect_level(0,0);
            subheader=sub;
            put(1,'h06); ack(3);
            @(posedge deliver); repeat(25000) @(negedge clk);
        end
    endtask
    task volumes(input [7:0] ll,lr,rr,rl,adpctl);
        begin
            put(0,2); put(2,ll); put(3,lr);
            put(0,3); put(1,rr); put(2,rl); put(3,adpctl); put(0,0);
        end
    endtask

    localparam AUDIO=8'h64, DATA=8'h08;
    initial begin
        repeat(3) @(negedge clk); reset=0;
        put(0,1); put(2,31); put(0,0);
        put(2,1); put(2,5); put(1,'h0d); ack(3);

        // Only audio of file 1, channel 5 plays, and none reaches the host.
        read('hc8,{8'h01,AUDIO,16'h0601}); expect_level(0,0);
        if (irq) $fatal(1,"Audio of another channel sent to the host");
        read('hc8,{8'h01,AUDIO,16'h0502}); expect_level(0,0);
        if (irq) $fatal(1,"Audio of another file sent to the host");
        read('hc8,{8'h01,AUDIO,16'h0501}); expect_level('h1000,'h2000);
        if (irq) $fatal(1,"Audio sent to the host");

        // New volumes wait for ADPCTL.5. ADPCTL.0 and Mute silence them.
        volumes('h80,'h40,'h20,'h10,'h00); expect_level('h1000,'h2000);
        put(0,3); put(3,'h20); put(0,0); expect_level('h1400,'h1000);
        put(0,3); put(3,'h01); put(0,0); expect_level(0,0);
        put(0,3); put(3,'h00); put(0,0); expect_level('h1400,'h1000);
        put(1,'h0b); ack(3); expect_level(0,0);
        put(1,'h0c); ack(3); expect_level('h1400,'h1000);
        volumes('h80,'h00,'h80,'h00,'h20); expect_level('h1000,'h2000);

        // Without the filter every channel plays.
        read('hc0,{8'h01,AUDIO,16'h0601}); expect_level('h1000,'h2000);
        // The filter alone drops audio.
        read('h88,{8'h01,AUDIO,16'h0501}); expect_level(0,0);
        if (irq) $fatal(1,"Filtered audio sent to the host");
        // With neither, audio is data.
        read('h80,{8'h01,AUDIO,16'h0501}); ack(1); expect_level(0,0);
        // Data goes to the host in any mode.
        read('hc8,{8'h01,DATA,16'h0501}); ack(1); expect_level(0,0);

        // A sector cut short after its header does not play old data.
        short_sector=1;
        read('hc8,{8'h01,AUDIO,16'h0501}); expect_level(0,0);
        if (irq) $fatal(1,"Short sector sent to the host");
        $finish;
    end
    initial #60000000 $fatal(1,"Timeout");
endmodule
