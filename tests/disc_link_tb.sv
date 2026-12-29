`timescale 1ns/1ps
// Sectors from the host, and the packets that go to it.
module disc_link_tb;
    localparam SECTOR_CRC=32'hb690245d, SHORT_CRC=32'h380a8311;
    reg clk=0,pixel_clk=0,reset=1,rx_valid=0,request=1,filter_xa=0,fast=0,sd=0,active=1;
    always #5 clk=!clk;
    always #7 pixel_clk=!pixel_clk;
    reg [7:0] rx_byte=0,sd_status=8'h14,post=8'h07;
    reg [23:0] msf=24'h123456;
    reg [6:0] video_mode=7'h27;
    reg blank=0,shell=1,overrun=0;
    reg [31:0] pc=32'h00012340;
    reg [9:0] h=0,v=495;
    reg [14:0] rgb;
    wire tx,sector_write,sector_done;
    wire [9:0] sector_index;
    wire [31:0] sector_word;
    disc_link dut(.*);

    // Each pixel of the picture is its own number, from the second frame on.
    always @(posedge pixel_clk) begin
        h<=h==799 ? 0 : h+1;
        if (h==799) v<=v==524 ? 0 : v+1;
    end
    wire [14:0] number=15'(v[9:2]*160+h[9:2]);
    always @* rgb=h[1:0]==2 && v[1:0]==2 ?
        {number[1:0],3'b111,number[4:2],2'b11,number[7:5],2'b00} : 15'h7fff;

    task send(input [31:0] word);
        begin
            for (integer i=0;i<4;i=i+1) begin
                rx_byte=word>>(i*8); rx_valid=1; @(negedge clk);
            end
            rx_valid=0;
        end
    endtask
    function [31:0] content(input integer i);
        content=i==0 ? 32'h02000200 : i*32'h01020305;
    endfunction
    task sector(input [31:0] crc);
        begin
            for (integer i=0;i<585;i=i+1) send(content(i));
            send(crc);
        end
    endtask
    integer words=0,next_index=0;
    always @(posedge clk) if (sector_write) begin
        if (sector_index==0) next_index=0;
        next_index=next_index+1;
        if (sector_index!==next_index-1) $fatal(1,"Index %0d of word %0d",sector_index,words);
        if (sector_index>1 && sector_word!==content(sector_index)) $fatal(1,"Word %0d is %x",sector_index,sector_word);
        if (sector_index==0 && sector_word!==content(0)) $fatal(1,"The mark of a short sector leaked");
        words<=words+1;
    end

    // One packet from the serial port.
    reg [7:0] packet[0:79];
    real bit_time;
    task receive;
        begin
            bit_time=fast ? 350.0/3 : 350;
            // The packets have no gaps, so this must start at packet_index 0.
            for (integer i=0;i<80;i=i+1) begin
                @(negedge tx); #(bit_time/2);
                if (tx) $fatal(1,"Start bit of byte %0d",i);
                for (integer b=0;b<8;b=b+1) begin #(bit_time); packet[i][b]=tx; end
                #(bit_time); if (!tx) $fatal(1,"Stop bit of byte %0d",i);
            end
        end
    endtask
    task header(input [103:0] want);
        for (integer i=0;i<13;i=i+1)
            if (packet[i]!==want[8*i+:8]) $fatal(1,"Byte %0d of the packet is %x, not %x",i,packet[i],want[8*i+:8]);
    endtask
    task restart;
        begin reset=1; repeat(4) @(negedge clk); reset=0; end
    endtask

    initial begin
        restart; repeat(3) @(negedge clk);
        sector(SECTOR_CRC^32'h100); if (sector_done) $fatal(1,"Accepted a bad CRC");
        repeat(3) @(negedge clk);
        sector(SECTOR_CRC); if (!sector_done || words!=1170) $fatal(1,"Good sector lost");
        // A short sector counts only while filtering.
        repeat(3) @(negedge clk);
        send(32'h82000200); send(32'h00640000); send(SHORT_CRC);
        if (sector_done) $fatal(1,"Short sector without a filter");
        filter_xa=1; repeat(3) @(negedge clk);
        send(32'h82000200); send(32'h00640000); send(SHORT_CRC);
        if (!sector_done) $fatal(1,"Short sector lost");

        // A sector that stops halfway is requested again, as number 6.
        words=0; repeat(3) @(negedge clk);
        send(content(0));
        repeat(50) @(negedge clk);
        if (!dut.pending) $fatal(1,"Gave up early");
        repeat(100000) @(negedge clk);
        words=0; repeat(3) @(negedge clk);
        // The next number is sent with the packet after this one.
        wait(dut.packet_index==79); wait(dut.packet_index==0); wait(dut.tx_bits==0); receive;
        header(104'h012340_07_27_25_123456_06_444350);
        filter_xa=0; @(negedge clk);
        sector(SECTOR_CRC); if (!sector_done || words!=585) $fatal(1,"Sector after a timeout");
        request=0;

        // Status with the disc on microSD, at 3 Mbaud. The picture is there now.
        sd=1; fast=1; overrun=1; shell=0; blank=1; request=1;
        wait(v==499); wait(v==0); wait(v==499);
        restart;
        for (integer n=0;n<6;n=n+1) begin
            receive;
            header(104'h012340_07_a7_89_123456_14_444350);
            if ({packet[15],packet[14]}!==16'(64*n)) $fatal(1,"Pixels at %0d",{packet[15],packet[14]});
            for (integer i=0;i<64;i=i+1)
                if (packet[16+i]!==8'(number_at(64*n+i))) $fatal(1,"Pixel %0d is %x",64*n+i,packet[16+i]);
        end
        if (sector_done || words!=585) $fatal(1,"Asked the host for a sector on microSD");
        $finish;
    end
    // RGB332 of the color above.
    function [7:0] number_at(input integer n);
        number_at={n[7:5],n[4:2],n[1:0]};
    endfunction
endmodule
