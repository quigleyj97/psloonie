`timescale 1ns/1ps
// The BIOS, a disc sector and the memory card from a FAT32 card, without a
// host. +cases names a file with a line for each card:
//   image faults problem bios disc saves
// The image is a file. The last three are the first blocks of the files, or -1.
// Faults is a sum of
//   1 a wrong CRC in the partition table, 2 one in the middle of the BIOS,
//   4 an error instead of a block, 8 a card that counts bytes, 16 a card that
//   ignores its first commands, 32 a reset in the middle of the BIOS
module sd_boot_tb;
    localparam BLOCKS=2048, BIOS_BYTES=1024;
    reg clk=0, reset=1, rx_valid=0, request=0;
    reg [7:0] rx_byte=0;
    reg [23:0] msf=0;
    always #14.286 clk=!clk;
    wire [9:0] sector_index;
    wire [31:0] sector_word;
    wire sector_write, sector_done, waiting, ready, mismatch, sclk, mosi, miso, cs_n;
    wire mc_present, mc_we, mc_done, mc_failed;
    wire [7:0] mc_wd;
    wire [8:0] mc_index;
    reg mc_request=0;
    wire standalone=1, bios_start, bios_valid, bios_good, disc_found;
    wire [7:0] bios_byte;
    wire [1:0] problem;
    reg bios_ready=0;
    // The last block of the saves is far from their start.
    sd_disc dut(.mc_write(1'b0),.mc_block(8'd255),.mc_rd(8'b0),.*);
    sd_model #(BLOCKS) card(sclk,cs_n,mosi,miso);

    // Like the loader, take a line and then none for a while.
    integer count=0, pause=0, starts=0, bios, disc, saves;
    always @(posedge clk) begin
        if (bios_valid) begin
            if (!bios_ready || !starts) $fatal(1,"Unexpected byte %0d",count);
            if (bios_byte!==card.peek(bios*512+count)) $fatal(1,"Byte %0d is %x",count,bios_byte);
            count=count+1;
            if (count%16==0) begin bios_ready<=0; pause=$urandom_range(1,300); end
        end else if (pause) pause=pause-1;
        else if (starts && count<BIOS_BYTES) bios_ready<=1;
        if (bios_start) begin count=0; pause=0; starts=starts+1; bios_ready<=1; end
        if (bios_good && count!=BIOS_BYTES) $fatal(1,"Good after %0d bytes",count);
        if (waiting && !reset) $fatal(1,"Waiting for a host");
    end

    integer words=0;
    always @(posedge clk) if (sector_write) begin
        if (sector_word[7:0]!==card.peek(disc*512+12+4*sector_index)) $fatal(1,"Sector word %0d",sector_index);
        words=words+1;
    end

    integer saved=0;
    always @(posedge clk) if (mc_we) begin
        if (mc_wd!==card.peek((saves+255)*512+mc_index)) $fatal(1,"Save byte %0d is %x",mc_index,mc_wd);
        saved=saved+1;
    end

    task start;
        begin
            reset=1; starts=0; count=0; bios_ready=0; words=0;
            repeat(4) @(negedge clk);
            if (bios_good || ready || problem || disc_found) $fatal(1,"Reset");
            reset=0;
        end
    endtask

    integer file, list, i, size, faults, want;
    reg [8*200:1] path, image;
    initial begin
        if (!$value$plusargs("cases=%s",path)) $fatal(1,"No cases");
        list=$fopen(path,"r");
        while ($fscanf(list,"%s %d %d %d %d %d\n",image,faults,want,bios,disc,saves)==6) begin
            reset=1; repeat(4) @(negedge clk);
            card.written=0;
            file=$fopen(image,"rb"); size=$fread(card.mem,file); $fclose(file);
            if (size<=0 || size>BLOCKS*512) $fatal(1,"%0s has %0d bytes",image,size);
            for (i=0;i<size/512;i=i+1) card.written[i]=1;
            card.damage=faults[0] ? 1 : 0; card.spoil=faults[2] ? 1 : 0;
            card.sdhc=!faults[3]; card.deaf=faults[4] ? 9 : 0;
            start;
            if (faults[1]) begin
                while (count<16) @(negedge clk);
                card.damage=1;
                while (starts<2) begin @(negedge clk); if (bios_good) $fatal(1,"Accepted a wrong CRC"); end
            end
            if (faults[5]) begin while (count<700) @(negedge clk); start; end
            while (!ready && !problem) @(negedge clk);
            if (problem!==want) $fatal(1,"%0s: problem %0d",image,problem);
            if (card.damage || card.spoil || card.deaf) $fatal(1,"%0s: errors left over",image);
            if (want) begin
                // It gives up, and leaves the card alone.
                i=card.commands; repeat(100000) @(negedge clk);
                if (starts || bios_good || ready || card.commands!=i) $fatal(1,"%0s: went on",image);
            end else begin
                if (!bios_good) $fatal(1,"%0s: no BIOS",image);
                if (disc_found!==(disc>=0)) $fatal(1,"%0s: disc %b",image,disc_found);
                if (disc>=0) begin
                    msf=24'h000200; request=1;
                    while (!sector_done) @(negedge clk);
                    request=0;
                    if (words!=585 || mismatch) $fatal(1,"%0s: %0d words, mismatch %b",image,words,mismatch);
                end
                repeat(40000) @(negedge clk);
                if (mc_present!==(saves>=0)) $fatal(1,"%0s: memory card %b",image,mc_present);
                if (saves>=0) begin
                    saved=0; mc_request=1;
                    while (!mc_done) @(negedge clk);
                    mc_request=0;
                    if (saved!=512 || mc_failed) $fatal(1,"%0s: %0d bytes of the saves",image,saved);
                end
            end
            if (card.stored) $fatal(1,"%0s: wrote to the card",image);
            $display("%0s passed",image);
        end
        $display("PASS");
        $finish;
    end
    initial #3000000000 $fatal(1,"Timeout");
endmodule
