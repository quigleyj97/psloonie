// Command responses with and without a disc, the parameter and result FIFOs,
// interrupt flags, reading sectors as the CPU does, and the sector rate.
module cdrom_commands_tb;
    reg clk=0, reset=1, access=0, wr=0, present=1;
    always #5 clk=!clk;
    reg [1:0] addr=0;
    reg [7:0] wd=0;
    wire [7:0] rd;
    wire irq, request, host_wait, deliver;
    wire [23:0] msf;
    reg [9:0] index=0;
    reg [31:0] word=0;
    reg push=0, complete=0;
    cdrom drive(.tick(!host_wait),.sample_tick(1'b0),.access_en(access),
        .sector_index(index),.sector_word(word),.sector_write(push),.sector_done(complete),
        .dma_data(),.dma_read(1'b0),.filter_xa(),.cd_l(),.cd_r(),.*);

    // Byte n of a sector after its two header words.
    function [7:0] payload(input integer n); payload=n*7+n/256; endfunction
    initial forever begin
        @(negedge clk);
        if (request) begin
            for (integer i=0;i<585;i=i+1) begin
                index=i; push=1; complete=i==584;
                for (integer j=0;j<4;j=j+1) word[j*8+:8]=payload(i*4+j);
                if (i==0) word={8'h02,msf[7:0],msf[15:8],msf[23:16]};
                if (i==1) word=32'h00080201;
                @(negedge clk);
            end
            push=0; complete=0; @(negedge clk);
        end
    end
    integer now=0, delivered_at=0;
    always @(posedge clk) begin
        now<=now+1;
        if (deliver) delivered_at<=now;
    end

    task put(input [1:0] a,input [7:0] b);
        begin
            while (deliver) @(negedge clk);
            addr=a; wd=b; access=1; wr=1;
            @(negedge clk); access=0; wr=0;
            // The bus leaves gaps, in which the sector buffer is read.
            @(negedge clk);
        end
    endtask
    task get(input [1:0] a,output [7:0] b);
        begin
            while (deliver) @(negedge clk);
            addr=a; access=1; #1 b=rd;
            @(negedge clk); access=0;
            @(negedge clk);
        end
    endtask
    reg [7:0] got;
    task expect_status(input [7:0] want);
        begin addr=0; #1; if (rd!==want) $fatal(1,"HSTS %x, not %x",rd,want); end
    endtask
    // Take an interrupt with its response, first byte lowest.
    task response(input [4:0] code,input integer bytes,input [63:0] want);
        begin
            wait(irq); @(negedge clk);
            put(0,1); get(3,got);
            if (got!=={3'b111,code}) $fatal(1,"HINTSTS %x, not INT%0d, for %x",got,code,want);
            for (integer i=0;i<bytes;i=i+1) begin
                get(0,got); if (!got[5]) $fatal(1,"Response %x ends at byte %0d",want,i);
                get(1,got); if (got!==want[i*8+:8]) $fatal(1,"Byte %0d of %x is %x",i,want,got);
            end
            get(0,got); if (got[5]) $fatal(1,"Response %x is too long",want);
            put(3,31); if (irq) $fatal(1,"Interrupt not cleared");
            put(0,0);
        end
    endtask
    task command(input [7:0] op,input [4:0] code,input integer bytes,input [63:0] want);
        begin put(1,op); response(code,bytes,want); end
    endtask
    task setloc(input [23:0] to);
        begin
            put(2,to[23:16]); put(2,to[15:8]); put(2,to[7:0]);
            command('h02,3,1,'h02);
        end
    endtask
    task read_byte(input [7:0] want);
        begin get(2,got); if (got!==want) $fatal(1,"RDDATA %x, not %x",got,want); end
    endtask
    // SeekL, then GetlocP: track, index, time in the track, time on the disc.
    task locate(input [23:0] to,input [23:0] track);
        begin
            setloc(to); command('h15,3,1,'h02); response(2,1,'h02);
            command('h11,3,8,{to[7:0],to[15:8],to[23:16],track[7:0],track[15:8],track[23:16],16'h0101});
        end
    endtask

    integer latency, first, last;
    reg early;
    initial begin
        repeat(3) @(negedge clk); reset=0;
        expect_status('h18);

        // A masked interrupt is flagged but not signalled.
        get(3,got); if (got!=='he0) $fatal(1,"HINTMSK %x after reset",got);
        put(1,'h01);
        expect_status('h98);
        repeat(12010) @(negedge clk);
        expect_status('h38);
        if (irq) $fatal(1,"Masked interrupt");
        put(0,1); put(2,'hff); put(0,0);
        get(3,got); if (got!=='hff) $fatal(1,"HINTMSK %x",got);
        if (!irq) $fatal(1,"No interrupt once unmasked");
        response(3,1,'h02);

        // Parameters, and CLRPRM.
        put(2,'h55); expect_status('h10);
        put(0,1); put(3,'h40); put(0,0); expect_status('h18);
        put(2,'h07); put(2,'h1f); command('h0d,3,1,'h02);
        expect_status('h18);
        put(2,'h28); command('h0e,3,1,'h02);
        command('h0f,3,5,'h1f_07_00_28_02);
        command('h0a,3,1,'h02); response(2,1,'h02);
        command('h0f,3,5,'h1f_07_00_20_02);

        command('h13,3,3,'h01_01_02);
        put(2,1); command('h14,3,3,'h02_00_02);
        put(2,'h20); command('h19,3,4,'hc1_16_05_95);
        put(2,'h22); command('h19,3,7,"C/U rof");
        command('h1a,3,1,'h02); response(2,8,{"AECS",32'h00200002});

        // Neither clearing the parameters nor reading an old response may
        // disturb one that arrives in the same clock.
        put(1,'h01);
        latency=0;
        while (!irq) begin @(negedge clk); latency=latency+1; end
        response(3,1,'h02);
        for (integer i=latency-3;i<latency+2;i=i+1) begin
            put(1,'h01); put(0,1);
            repeat(i-4) @(negedge clk);
            put(3,'h40);
            repeat(5) @(negedge clk);
            if (!irq) $fatal(1,"Interrupt lost to CLRPRM, %0d of %0d",i,latency);
            put(0,0); response(3,1,'h02);

            put(1,'h13); wait(irq); @(negedge clk);
            put(0,1); put(3,31); put(0,0);
            put(1,'h01);
            repeat(i-1) @(negedge clk);
            early=!irq;
            get(1,got);
            repeat(5) @(negedge clk);
            if (early) response(3,1,'h02); else response(3,0,0);
        end

        // Track time borrows from the minutes, and stops at zero.
        locate(24'h010000,24'h005800);
        locate(24'h100174,24'h095974);
        locate(24'h120215,24'h120015);
        locate(24'h000100,24'h000000);

        // 2048 bytes at double speed.
        put(2,'h80); command('h0e,3,1,'h02);
        setloc(24'h005974); command('h06,3,1,'h02);
        response(1,1,'h22);
        expect_status('h18);
        command('h10,3,8,'h00080201_02745900);
        put(3,'h80); expect_status('h58);
        for (integer i=12;i<2060;i=i+1) read_byte(payload(i));
        expect_status('h18);
        put(3,'h00); put(3,'h80); expect_status('h18);

        // The whole sector, given up part way.
        response(1,1,'h22);
        put(2,'ha0); command('h0e,3,1,'h22);
        command('h11,3,8,'h000001_005800_0101);
        put(3,'h80);
        read_byte('h01); read_byte('h00); read_byte('h00); read_byte('h02);
        read_byte('h01); read_byte('h02); read_byte('h08); read_byte('h00);
        for (integer i=8;i<100;i=i+1) read_byte(payload(i));
        put(3,'h00); expect_status('h18);
        response(1,1,'h22);
        put(3,'h80);
        for (integer i=0;i<2340;i=i+1) if (i<8) get(2,got); else read_byte(payload(i));
        expect_status('h18);

        // The time a sector waits for the host comes off the next period.
        response(1,1,'h22); first=delivered_at;
        response(1,1,'h22); last=delivered_at;
        if (last-first!=225792) $fatal(1,"Period of %0d at double speed",last-first);
        wait(irq); repeat(225792+40000) @(negedge clk);
        response(1,1,'h22); first=last;
        response(1,1,'h22); last=delivered_at;
        if (last-first<=2*225792) $fatal(1,"Sector did not wait");
        response(1,1,'h22); last=delivered_at;
        if (last-first!=3*225792) $fatal(1,"Fell behind to %0d",last-first);
        // But no more than a quarter of it.
        wait(irq); repeat(2*225792) @(negedge clk);
        response(1,1,'h22);
        response(1,1,'h22); first=delivered_at;
        response(1,1,'h22); last=delivered_at;
        if (last-first<3*56448 || last-first>3*56448+4) $fatal(1,"Catching up in %0d",last-first);

        put(2,'h00); command('h0e,3,1,'h22);
        response(1,1,'h22); first=delivered_at;
        response(1,1,'h22); last=delivered_at;
        if (last-first!=451584) $fatal(1,"Period of %0d at single speed",last-first);
        command('h09,3,1,'h02); response(2,1,'h02);
        repeat(460000) @(negedge clk);
        if (irq || request) $fatal(1,"Reading after Pause");

        // Without a disc.
        present=0;
        command('h01,3,1,'h10);
        command('h06,5,2,'h80_11);
        command('h1b,5,2,'h80_11);
        command('h15,5,2,'h80_11);
        command('h16,5,2,'h80_11);
        command('h13,5,2,'h80_11);
        put(2,1); command('h14,5,2,'h80_11);
        command('h1a,5,2,'h80_11);
        repeat(40000) @(negedge clk);
        if (irq || request) $fatal(1,"Response or read without a disc");
        // One that is removed between the two responses.
        present=1; command('h1a,3,1,'h02);
        present=0; response(5,2,'h80_11);
        $finish;
    end
    initial #90000000 $fatal(1,"Timeout");
endmodule
