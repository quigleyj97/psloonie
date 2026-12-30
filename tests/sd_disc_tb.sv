`timescale 1ns/1ps
// Disc sectors from a microSD card. +part selects reads and card errors (0),
// resets during start-up or a read (1 and 2) or a card that is slow to
// respond (3), so that they can run at the same time.
module sd_disc_tb;
    reg clk=0, reset=1, rx_valid=0, request=0;
    reg [7:0] rx_byte=0;
    reg [23:0] msf=0;
    always #14.286 clk=!clk;
    wire [9:0] index;
    wire [31:0] word;
    wire write, done, waiting, ready, mismatch, sclk, mosi, miso, cs_n, mc_present;
    // The host says where the images are.
    wire standalone=0, bios_ready=0, bios_start, bios_valid, bios_good, disc_found;
    wire [7:0] bios_byte;
    wire [1:0] problem;
    sd_disc dut(.sector_index(index),.sector_word(word),.sector_write(write),.sector_done(done),
        .mc_request(1'b0),.mc_write(1'b0),.mc_block(8'b0),.mc_index(),.mc_we(),.mc_wd(),.mc_rd(8'b0),
        .mc_done(),.mc_failed(),.*);
    sd_model #(64) card(sclk,cs_n,mosi,miso);

    localparam start=8;
    function [7:0] image(input integer lba, input integer i);
        integer frame;
        begin
            frame=lba+150;
            if (i==0 || i==11) image=8'h00;
            else if (i<11) image=8'hff;
            else if (i==12) image=((frame/4500)/10)<<4 | (frame/4500)%10;
            else if (i==13) image=((frame/75%60)/10)<<4 | (frame/75%60)%10;
            else if (i==14) image=((frame%75)/10)<<4 | (frame%75)%10;
            else if (i==15) image=2;
            // This looks like a response and a data token, over and over.
            else if (lba==1 || lba==2) image=i%2 ? 8'h00 : 8'hfe;
            else image=(i*13+lba*7)&255;
        end
    endfunction
    integer words, i, k, lba, restarts=0;
    reg [31:0] expect_word;
    reg check=1;
    always @(posedge cs_n) restarts=restarts+1;
    // A sector that is retried starts over.
    always @(posedge clk) if (write && check) begin
        if (index==0) words=0;
        expect_word={image(lba,12+index*4+3),image(lba,12+index*4+2),image(lba,12+index*4+1),image(lba,12+index*4)};
        if (word!==expect_word) $fatal(1,"LBA %0d word %0d is %08x, expected %08x",lba,index,word,expect_word);
        if (index!==words) $fatal(1,"Index %0d out of order",index);
        words=words+1;
    end
    task read(input integer n);
        integer t;
        begin
            lba=n; msf=24'h000200+n; words=0; request=1;
            t=0;
            while (!done && t<20000000) begin @(negedge clk); t=t+1; end
            if (!done) $fatal(1,"LBA %0d timed out",n);
            if (check && words!=585) $fatal(1,"LBA %0d delivered %0d words",n,words);
            request=0;
            @(negedge clk);
        end
    endtask
    task byte_in(input [7:0] b);
        begin rx_byte=b; rx_valid=1; @(negedge clk); rx_valid=0; @(negedge clk); end
    endtask
    task restart;
        begin
            request=0; reset=1; repeat(4) @(negedge clk); reset=0;
            if (!waiting || ready) $fatal(1,"Not waiting after a reset");
            byte_in("P"); byte_in("S"); byte_in("S"); byte_in("D");
            byte_in(start); byte_in(0); byte_in(0); byte_in(0);
            if (waiting) $fatal(1,"Still waiting for the start block");
        end
    endtask

    integer part, base;
    initial begin
        if (!$value$plusargs("part=%d",part)) $fatal(1,"No part selected");
        for (lba=0;lba<6;lba=lba+1)
            for (i=0;i<2352;i=i+1) card.mem[start*512+lba*2352+i]=image(lba,i);
        for (i=start;i<start+28;i=i+1) card.written[i]=1;
        repeat(4) @(negedge clk); reset=0;

        if (part==0) begin
            // Noise, some of it like the start of a message, then the start block.
            byte_in("P"); byte_in("X"); byte_in("P"); byte_in("S"); byte_in("S"); byte_in("X");
            byte_in("P"); byte_in("P"); byte_in("S"); byte_in("S"); byte_in("D");
            byte_in(start); byte_in(0); byte_in(0);
            if (!waiting) $fatal(1,"Started without the whole block number");
            byte_in(0);
            read(1); read(4); read(0); read(2);
            if (!ready || mc_present) $fatal(1,"Ready %b, memory card %b",ready,mc_present);

            // A read that starts although its response was an error, and errors
            // in place of the first and a later block.
            card.garble=1; read(2);
            card.spoil=1; read(3);
            lba=4; msf=24'h000204; words=0; request=1;
            while (words<200) @(negedge clk);
            card.spoil=1;
            while (!done) @(negedge clk);
            request=0; @(negedge clk);
            if (words!=585) $fatal(1,"%0d words after an error",words);
            if (card.garble || card.spoil) $fatal(1,"Errors left over");
            if (mismatch) $fatal(1,"Header mismatch flagged");

            // Cards that count bytes.
            card.sdhc=0; restart; read(1); read(5);
            card.version2=0; restart; read(3); read(4);

            // Minutes and seconds of the position. The image ends before it.
            card.sdhc=1; card.version2=1; restart; check=0;
            msf=24'h013456; request=1;
            while (!write) @(negedge clk);
            if (card.first_block!==start+((94*75+56-150)*2352+12)/512) $fatal(1,"Read block %0d",card.first_block);
            while (!done) @(negedge clk);
            restart;

            card.mem[start*512+5*2352+14]=8'h09;
            read(4); if (mismatch) $fatal(1,"Header mismatch flagged after a restart");
            read(5); if (!mismatch) $fatal(1,"Mismatch not flagged");
            check=1; read(3); if (!mismatch) $fatal(1,"Mismatch forgotten");
        end

        // Reloading the FPGA resets it at any time, and the card keeps on
        // streaming. Reset a few bytes after each command of a start-up and
        // read, or during the sector's data. The next start-up must succeed.
        if (part==1 || part==2) for (k=part-1;k<48;k=k+2) begin
            restart;
            check=0; msf=24'h000202; request=1;
            base=card.commands;
            if (k<40) begin
                while (card.commands<base+1+k/4) @(negedge clk);
                repeat(k%4*(k/4<8 ? 1500 : 100)+k) @(negedge clk);
            end else begin
                while (!write) @(negedge clk);
                repeat((k-40)*12000+k) @(negedge clk);
                if (k<46 && !card.reading) $fatal(1,"Card stopped reading before the restart");
            end
            restart;
            check=1; read(3);
        end

        // A card that ignores its first 72 commands (36 rounds of CMD12 and
        // CMD0) must still start, through restarts that deselect it.
        if (part==3) begin
            card.deaf=72; restarts=0;
            restart;
            read(2);
            if (restarts<8 || !ready) $fatal(1,"%0d restarts, ready %b",restarts,ready);
        end
        $display("Part %0d passed, %0d card commands",part,card.commands);
        $finish;
    end
endmodule
