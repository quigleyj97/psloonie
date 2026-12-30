`timescale 1ns/1ps
// The console's serial port, the memory card and the microSD controller
// together, against a card model that also serves disc sectors all along.
// +part selects the protocol (0), random traffic on a quick (1) or slow (2 and
// 3) card, or failures and a console that does not wait (4), so that they can
// run at the same time.
module memcard_tb;
    integer part;
    reg clk=0, reset=1;
    always #14.286 clk=!clk;
    wire paused;
    reg stopped=0;
    always @(posedge clk) stopped<=paused;

    reg access=0;
    reg [11:0] addr=0;
    reg [3:0] be=0;
    reg [31:0] wd=0;
    wire [31:0] rd;
    wire irq;
    wire present, mc_request, mc_write, mc_we, mc_done, mc_failed;
    wire [7:0] mc_block, mc_wd, mc_rd;
    wire [8:0] mc_index;
    wire card_select, card_send, card_speaks, card_answer, card_hold;
    wire [7:0] card_tx, card_reply;
    io devices(.tick(!stopped),.access_en(access),.buttons(16'hbfbf),.gpu_irq(1'b0),.cd_irq(1'b0),
        .dma_irq(1'b0),.spu_irq(1'b0),.video_mode(7'h27),.vblank(),.odd(),.shown(),.*);
    memcard dut(.tick(!stopped),.host_wait(paused),.mc_present(present),.*);

    reg rx_valid=0, request=0;
    reg [7:0] rx_byte;
    reg [23:0] msf;
    wire [9:0] index;
    wire [31:0] word;
    wire write, done, sclk, mosi, miso, cs_n;
    wire waiting, ready, mismatch;
    // The host says where the images are.
    wire standalone=0, bios_ready=0, bios_start, bios_valid, bios_good, disc_found;
    wire [7:0] bios_byte;
    wire [1:0] problem;
    sd_disc drive(.sector_index(index),.sector_word(word),.sector_write(write),.sector_done(done),
        .mc_present(present),.*);
    sd_model #(512) card(sclk,cs_n,mosi,miso);

    // Card image from block 100, disc image from block 400.
    localparam start=100;
    reg [7:0] image[0:131071];
    integer i, k, n, seed=7;

    // Disc sectors keep streaming. The model's pattern stands in for data.
    integer sectors=0, words=0;
    reg stream=0;
    always @(posedge clk) begin
        if (write) begin
            for (integer j=0;j<4;j=j+1)
                if (word[8*j+:8]!==card.peek(400*512+12+(msf[3:0])*2352+index*4+j)) $fatal(1,"Sector data");
            words=words+1;
        end
        if (done) begin
            if (words!=585) $fatal(1,"%0d sector words",words);
            words=0; sectors=sectors+1; request<=0; msf<=24'h000200 | (sectors%8);
        end else if (stream && !request) request<=1;
    end

    task store(input [11:0] a, input [15:0] d);
        begin addr=a; wd={d,d}; be=a[1] ? 12 : 3; access=1; @(negedge clk); access=0; be=0; end
    endtask
    // Send a byte and take the reply and whether /ACK followed, like software
    // that waits at most 32000 cycles of its own time.
    reg [7:0] reply;
    reg acked;
    integer waited, longest=0, stops=0;
    always @(posedge clk) if (paused && !stopped) stops=stops+1;
    task exchange(input [7:0] b);
        begin
            store('h040,b);
            waited=0; addr='h044; #1;
            while (!irq && waited<32000) begin @(negedge clk); if (!stopped) waited=waited+1; end
            acked=irq;
            if (acked && waited>longest) longest=waited;
            if (!rd[1]) $fatal(1,"No reply byte");
            addr='h040; access=1; #1; reply=rd[7:0]; @(negedge clk); access=0;
            store('h04a,'h1013); store('h070,'hff7f);
        end
    endtask
    task expect_byte(input [7:0] b, input [7:0] r, input a);
        begin
            exchange(b);
            if (reply!==r || acked!==a) $fatal(1,"Sent %02x: reply %02x ack %0d, expected %02x %0d",b,reply,acked,r,a);
        end
    endtask
    // The same without waiting, up to the byte that a read is held after.
    task send(input [7:0] b); store('h040,b); endtask
    task begin_read(input [9:0] f);
        begin
            select; expect_byte('h81,'hff,1); expect_byte("R",0,1); expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
            expect_byte(f[9:8],0,1); expect_byte(f[7:0],f[9:8],1);
        end
    endtask
    task select; begin store('h04a,0); store('h04a,'h1003); end endtask

    reg [7:0] check, sent_last;
    task read_frame(input [9:0] f, input [7:0] flag);
        begin
            select; expect_byte('h81,'hff,1); expect_byte("R",flag,1);
            expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
            expect_byte(f[9:8],0,1); expect_byte(f[7:0],f[9:8],1);
            expect_byte(0,'h5c,1); expect_byte(0,'h5d,1);
            expect_byte(0,f[9:8],1); expect_byte(0,f[7:0],1);
            check=f[9:8]^f[7:0];
            for (i=0;i<128;i=i+1) begin
                expect_byte(0,image[f*128+i],1); check=check^image[f*128+i];
            end
            expect_byte(0,check,1); expect_byte(0,"G",0);
            expect_byte(0,'hff,0);
        end
    endtask
    // damage corrupts the checksum. The card must then keep the old frame.
    task write_frame(input [15:0] f, input [7:0] flag, input damage);
        reg [7:0] b;
        begin
            select; expect_byte('h81,'hff,1); expect_byte("W",flag,1);
            expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
            expect_byte(f[15:8],0,1); expect_byte(f[7:0],f[15:8],1);
            check=f[15:8]^f[7:0]; sent_last=f[7:0];
            for (i=0;i<128;i=i+1) begin
                // Frame 0 keeps its signature.
                b=f==0 ? image[i] : $urandom(seed); seed=seed+1;
                expect_byte(b,sent_last,1);
                sent_last=b; check=check^b;
                if (!damage && f<1024) image[f*128+i]=b;
            end
            expect_byte(check^damage,sent_last,1);
            expect_byte(0,'h5c,1); expect_byte(0,'h5d,1);
            expect_byte(0,f>1023 ? 8'hff : damage ? "N" : "G",0);
        end
    endtask
    integer quiet, reads;
    task settle;
        // Nothing to transfer for longer than merging a frame takes.
        begin quiet=0; while (quiet<300) begin @(negedge clk); quiet=mc_request ? 0 : quiet+1; end end
    endtask
    // The card holds the image, and nothing else has changed.
    task compare;
        begin
            settle;
            for (k=0;k<512*512;k=k+1)
                if (card.peek(k)!==(k>=start*512 && k<(start+256)*512 ? image[k-start*512] : card.pattern(k)))
                    $fatal(1,"Card byte %0d (block %0d) is wrong",k,k/512);
        end
    endtask
    task byte_in(input [7:0] b);
        begin rx_byte=b; rx_valid=1; @(negedge clk); rx_valid=0; @(negedge clk); end
    endtask
    task begin_card(input [31:0] disc, input [31:0] saves);
        begin
            reset=1; repeat(4) @(negedge clk); reset=0; reads=card.reads;
            byte_in("P"); byte_in("S"); byte_in("S"); byte_in("M");
            for (k=0;k<4;k=k+1) byte_in(disc>>(8*k));
            for (k=0;k<4;k=k+1) byte_in(saves>>(8*k));
            // The first block decides whether the card appears.
            while (!ready || card.reads==reads) @(negedge clk);
            repeat(40000) @(negedge clk);
            store('h074,'h80); store('h04e,16);
        end
    endtask

    integer t;
    reg [9:0] f=0;
    initial begin
        if (!$value$plusargs("part=%d",part)) $fatal(1,"No part selected");
        seed=seed+100*part;
        msf=24'h000200;
        for (k=0;k<131072;k=k+1) image[k]=k<128 ? 0 : $urandom;
        image[0]="M"; image[1]="C"; image[127]=8'h0e;
        for (k=0;k<131072;k=k+1) card.mem[start*512+k]=image[k];
        for (k=start;k<start+256;k=k+1) card.written[k]=1;
        repeat(4) @(negedge clk);

        // A block that is not a card's first does not mount.
        if (part==0) begin
        begin_card(400,start+1);
        if (present) $fatal(1,"Mounted an unformatted block");
        select; expect_byte('h81,'hff,0); expect_byte("R",'hff,0);
        select; expect_byte('h01,'hff,1); expect_byte('h42,'h41,1); expect_byte(0,'h5a,1);
        end

        begin_card(400,start);
        if (!present) $fatal(1,"Did not mount");
        if (part==0) begin
        read_frame(0,8'h08); read_frame(1023,8'h08);
        // A refused command, port 2, and frames that do not exist.
        select; expect_byte('h81,'hff,1); expect_byte("X",'h08,0); expect_byte(0,'hff,0);
        store('h04a,0); store('h04a,'h3003); expect_byte('h81,'hff,0);
        select; expect_byte('h81,'hff,1); expect_byte("R",'h08,1); expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
        expect_byte(4,0,1); expect_byte(0,4,1); expect_byte(0,'h5c,1); expect_byte(0,'h5d,1);
        expect_byte(0,'hff,1); expect_byte(0,'hff,0);
        write_frame(16'h0400,8'h08,0);
        write_frame(5,8'h08,1);
        read_frame(5,8'h08);
        // The first good write clears the new-card flag.
        write_frame(63,8'h08,0);
        read_frame(63,8'h00);
        compare;
        end else write_frame(63,8'h08,0);

        // Random traffic beside the disc, with a pad poll now and then. The
        // pad must not mistake card data for its address.
        stream=part!=0;
        if (part==2 || part==3) begin card.busy=6000; card.seek=300; end
        if (part>=1 && part<=3) begin
        for (n=0;n<(part==1 ? 20 : 10);n=n+1) begin
            // Mostly in the same block as before.
            if (n%3) f[1:0]=n; else begin f=$urandom(seed); seed=seed+1; end
            if (n%4==3) read_frame(f,0); else write_frame(f,0,0);
            if (n%5==0) begin
                select; expect_byte('h01,'hff,1); expect_byte('h42,'h41,1);
                expect_byte(0,'h5a,1); expect_byte(0,'hbf,1); expect_byte(0,'hbf,0);
            end
        end
        compare;
        if (sectors<10) $fatal(1,"Only %0d sectors",sectors);
        if (part!=1 && stops==0) $fatal(1,"A slow card never stopped the console's time");
        end

        // One refusal is retried. Eight are a write error, reported once, and
        // the console then reads what the card really holds.
        if (part==4) begin
        card.refuse=1; write_frame(200,0,0); compare;
        for (k=0;k<128;k=k+1) card.mem[511*512+k]=image[201*128+k];
        card.refuse=8; write_frame(201,0,0); settle;
        for (k=0;k<128;k=k+1) image[201*128+k]=card.mem[511*512+k];
        for (k=0;k<128;k=k+1) card.mem[511*512+k]=0;
        read_frame(201,8'h04); read_frame(201,8'h00);
        compare;

        // Pull the card out: the console gets no answer, and does not hang.
        stream=0; while (request) @(negedge clk);
        card.deaf=1000;
        select; expect_byte('h81,'hff,1); expect_byte("R",0,1); expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
        expect_byte(0,0,1); expect_byte(0,0,1); expect_byte(0,'h5c,0);
        card.deaf=0;
        read_frame(0,0);

        // A read abandoned while its block loads must not take the port from
        // the write that follows.
        card.seek=3000;
        begin_read(200); send(0); repeat(3000) @(negedge clk);
        if (!mc_request || card_answer!==1) $fatal(1,"Block already loaded");
        write_frame(300,0,0); compare;

        // Bytes sent without waiting for /ACK get no answer, and do not reach
        // the frame that is still being stored.
        begin_read(600); send(0); repeat(3000) @(negedge clk);
        if (!card_hold) $fatal(1,"Read not held");
        expect_byte(0,'hff,0); expect_byte(0,'hff,0);
        card.busy=6000;
        write_frame(700,0,0);
        select; expect_byte('h81,'hff,1); expect_byte("W",0,1); expect_byte(0,'h5a,1); expect_byte(0,'h5d,1);
        expect_byte(2,0,1); send(8'd188); repeat(3000) @(negedge clk);
        if (!card_hold) $fatal(1,"Write not held");
        for (i=0;i<4;i=i+1) expect_byte('hee,'hff,0);
        compare; read_frame(700,0);
        end
        $display("memcard_tb part %0d passed: %0d sectors, %0d blocks stored, longest /ACK %0d, %0d stops",
                 part,sectors,card.stored,longest,stops);
        $finish;
    end
endmodule
