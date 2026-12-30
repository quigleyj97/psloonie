`timescale 1ns/1ps
// Two lines of BIOS from the microSD card or the host's serial port to a model of the SDRAM.
module loader_tb;
    localparam CRC=32'hcecee288; // Of the bytes 0 to 15
    localparam [31:0] PSX_ALONE="!XSP", DISC="DCSP", DISC_FAST="FCSP", DISC_SD="SCSP";
    reg clk=0,mem_clk=0,reset=1,rx=1;
    always #15 clk=!clk;
    always #5 mem_clk=!mem_clk;

    wire initialized,req,accept,done,early,loaded,failed,disc,sd,fast,rx_valid,oe;
    wire [17:0] line;
    wire [15:0] mask,dq_out,dq_in;
    wire [127:0] payload,reply;
    wire [3:0] progress;
    wire [7:0] rx_byte;
    wire [2:0] pins;
    wire [12:0] a;
    wire [1:0] ba,dqm;
    reg corrupt=0;
    reg card_start=0,card_valid=0,card_good=0,card_disc=0;
    reg [7:0] card_byte=0;
    wire card_ready,hosted;
    uart_rx receiver(.clk(clk),.reset(reset),.fast(fast && loaded),.rx(rx),.valid(rx_valid),.octet(rx_byte));
    loader dut(.reset(reset || !initialized),.*);
    sdram_controller ram(.mem_reset(reset),.word(2'b0),.tap(2'b0),
        .scan_toggle(1'b0),.scan_line(16'b0),.scan_bank(1'b0),.scan_ack(),.scan_we(),.scan_addr(),.scan_data(),.*);
    sdram_chip chip(.clk(mem_clk),.dq_in(dq_out),.dq(dq_in),.*);

    task send(input [7:0] b);
        begin
            rx=0; repeat(35) @(negedge clk);
            for(integer i=0;i<8;i=i+1) begin rx=b[i]; repeat(35) @(negedge clk); end
            rx=1; repeat(35) @(negedge clk);
        end
    endtask
    task send4(input [31:0] word);
        for(integer i=0;i<4;i=i+1) send(word[8*i+:8]);
    endtask
    // Bytes from 0 on, then the CRC-32 of the first 32 of them.
    task bios(input [31:0] letters,input [31:0] crc);
        begin
            send4(letters);
            for(integer i=0;i<32;i=i+1) send(i);
            send4(crc);
            repeat(40) @(negedge clk);
        end
    endtask
    task restart;
        begin
            reset=1; repeat(5) @(negedge clk); reset=0;
            wait(initialized); repeat(5) @(negedge clk);
            if(loaded || failed || disc || sd || fast || hosted) $fatal(1,"Reset");
        end
    endtask

    // The first of the same bytes from the card, as fast as the loader takes them.
    task card_bios(input integer count);
        begin
            card_start=1; @(negedge clk); card_start=0;
            for(integer i=0;i<count;i=i+1) begin
                while(!card_ready) @(negedge clk);
                card_byte=i; card_valid=1; @(negedge clk); card_valid=0;
            end
            repeat(100) @(negedge clk);
        end
    endtask
    task check_memory;
        // Line 38001h is in bank {line[17],line[7]}=2, row 202h, from column 8.
        for(integer i=0;i<16;i=i+1)
            if(chip.cells['h140400+i]!=={8'(2*i+1),8'(2*i)}) $fatal(1,"Halfword %0d is %x",i,chip.cells['h140400+i]);
    endtask

    localparam GOOD=32'h91267e8a;
    initial begin
        restart;
        bios(PSX_ALONE,GOOD^1);
        if(loaded || !failed) $fatal(1,"Accepted a bad CRC");
        // A failure is forgotten as the next copy starts.
        corrupt=1; send4(PSX_ALONE); repeat(40) @(negedge clk);
        if(failed) $fatal(1,"Still failed");
        for(integer i=0;i<32;i=i+1) send(i);
        send4(GOOD); repeat(40) @(negedge clk);
        if(loaded || !failed) $fatal(1,"Accepted corrupt memory");
        corrupt=0;
        // Letters may follow anything.
        send("P"); send("S"); send("C");
        bios(PSX_ALONE,GOOD);
        if(!loaded || failed || disc || sd || fast) $fatal(1,"PSX!");
        check_memory;

        // The card, with the host sending in between. It starts over in the
        // middle of a line, and once more after the last byte.
        restart; card_disc=1;
        card_bios(21);
        send4(PSX_ALONE); if(hosted || loaded) $fatal(1,"The host interrupted the card");
        card_bios(32); if(loaded || failed || card_ready) $fatal(1,"Did not wait for the card's check");
        card_bios(32); card_good=1; repeat(2) @(negedge clk);
        if(!loaded || !disc || !sd || !fast || hosted) $fatal(1,"Card");
        check_memory;
        card_good=0; card_disc=0; restart; card_bios(32); card_good=1; repeat(2) @(negedge clk);
        if(!loaded || disc || !sd) $fatal(1,"Card without a disc");
        // Memory that fails is not the card's fault. The host may try.
        card_good=0; restart; corrupt=1; card_bios(32); corrupt=0; card_good=1; repeat(2) @(negedge clk);
        if(loaded || !failed) $fatal(1,"Accepted corrupt memory from the card");
        card_good=0; send4(PSX_ALONE); repeat(2) @(negedge clk);
        if(failed || !hosted) $fatal(1,"The host cannot take over");
        // Once the host was first, the card is ignored.
        card_start=1; @(negedge clk); card_start=0; if(card_ready) $fatal(1,"The card interrupted the host");
        for(integer i=0;i<32;i=i+1) send(i);
        send4(GOOD); repeat(40) @(negedge clk);
        if(!loaded || sd || disc) $fatal(1,"Host after the card");

        restart; bios(DISC,GOOD);
        if(!loaded || !disc || sd || fast) $fatal(1,"PSCD");
        restart; bios(DISC_SD,GOOD);
        if(!loaded || !disc || !sd || !fast) $fatal(1,"PSCS");
        restart; bios(DISC_FAST,GOOD);
        if(!loaded || !disc || sd || !fast) $fatal(1,"PSCF");

        // 3 Mbaud from here on. Vary the fractional phase across bytes.
        for (integer n=0;n<6;n=n+1) begin
            for (integer b=0;b<10;b=b+1) begin
                rx=b==0 ? 0 : b==9 ? 1 : ((8'ha5+n)>>(b-1))&1;
                repeat((b+n)%3==0 ? 11 : 12) @(negedge clk);
            end
            if (rx_byte!==8'(8'ha5+n)) $fatal(1,"Fast receive %x",rx_byte);
        end
        // A glitch is not a start bit.
        rx=0; repeat(2) @(negedge clk); rx=1;
        repeat(200) begin @(negedge clk); if(rx_valid) $fatal(1,"Received a glitch"); end
        $finish;
    end
    initial #10000000 $fatal(1,"Timeout");
endmodule
