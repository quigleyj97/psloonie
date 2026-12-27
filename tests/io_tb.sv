// Test bench for the IO controller
module io_tb;
    reg clk=0,reset=1,tick=1,access=0,gpu_irq=0,spu_irq=0;
    always #5 clk=!clk;
    reg [11:0] addr=0;
    reg [3:0] be=0;
    reg [31:0] wd=0;
    wire [31:0] rd;
    wire vblank,odd,irq;
    wire card_select,card_send;
    wire [7:0] card_tx;
    reg card_speaks=0,card_answer=0,card_hold=0;
    reg [7:0] card_reply=0;
    io dut(.access_en(access),.buttons(16'hbfbf),.video_mode(7'h27),
           .cd_irq(1'b0),.dma_irq(1'b0),.shown(),.*);
    // A card that answers 5Ah to everything after its address.
    reg card_present=0;
    always @(posedge clk)
        if(!card_select) begin card_speaks<=0; card_answer<=0; end
        else if(card_send) begin
            card_speaks<=card_answer;
            card_reply<='h5a;
            if(card_present && card_tx=='h81) card_answer<=1;
        end
    task store(input [11:0] a,input [15:0] d);
        begin
            addr=a; wd={d,d}; be=a[1] ? 12 : 3;
            access=1; @(negedge clk); access=0; be=0;
        end
    endtask
    task pad(input [7:0] cmd,reply,input expect_irq);
        begin
            store('h040,cmd);
            repeat(100) @(negedge clk);
            if(irq) $fatal(1,"Early IRQ7");
            repeat(1000) @(negedge clk);
            addr='h044; #1;
            if(!rd[1] || irq) $fatal(1,"RX must precede /ACK");
            repeat(100) @(negedge clk);
            addr='h044; #1;
            if(!rd[1] || irq!==expect_irq) $fatal(1,"RX status/IRQ7 %x",rd);
            addr='h040; access=1; #1;
            if(rd[7:0]!==reply) $fatal(1,"Controller reply %x",rd);
            @(negedge clk); access=0;
            store('h04a,'h1013);
            store('h070,'hff7f);
        end
    endtask
    // Clocks from one VBlank interrupt to the next.
    task frame(output integer clocks);
        begin
            clocks=0;
            while(irq) begin store('h070,'hfffe); clocks=clocks+1; end
            while(!irq) begin @(negedge clk); clocks=clocks+1; end
        end
    endtask
    integer clocks;
    initial begin
        repeat(3) @(negedge clk); reset=0;
        store('h074,2); gpu_irq=1; @(negedge clk);
        if(!irq) $fatal(1,"IRQ1");
        store('h070,0); repeat(2) @(negedge clk);
        if(irq) $fatal(1,"Relatched level");
        gpu_irq=0;
        store('h074,'h200); store('h070,0); spu_irq=1; @(negedge clk);
        addr='h070; #1;
        if(!irq || rd[10:0]!=='h200) $fatal(1,"IRQ9: %x",rd);
        store('h070,'hfdff); repeat(2) @(negedge clk);
        if(irq) $fatal(1,"IRQ9 again without a new request");
        spu_irq=0;
        store('h074,'h80);
        store('h04e,'h88);
        store('h04a,'h1003);
        pad('h01,'hff,1); pad('h42,'h41,1); pad(0,'h5a,1);
        pad(0,'hbf,1); pad(0,'hbf,0);
        // A digital pad ignores the DualShock commands: the game's driver
        // probes with 43h and 45h and gives up only if /ACK stays high.
        store('h04a,0); store('h04a,'h1003);
        pad('h01,'hff,1); pad('h43,'h41,0); pad(0,'hff,0);
        store('h04a,0); store('h04a,'h1003);
        pad('h01,'hff,1); pad('h45,'h41,0); pad(0,'hff,0);
        // Nothing answers the memory card address.
        store('h04a,0); store('h04a,'h1003);
        pad('h81,'hff,0); pad('h52,'hff,0); pad(0,'hff,0);
        // The pad still answers once it is selected again.
        store('h04a,0); store('h04a,'h1003);
        pad('h01,'hff,1); pad('h42,'h41,1); pad(0,'h5a,1);
        // A card's /ACK waits until the card is ready.
        card_present=1;
        store('h04a,0); store('h04a,'h1003);
        pad('h81,'hff,1); pad(0,'h5a,1);
        card_hold=1; pad(0,'h5a,0);
        store('h040,0); repeat(5000) @(negedge clk);
        if(irq) $fatal(1,"IRQ7 while the card is busy");
        card_hold=0; repeat(2) @(negedge clk);
        if(!irq) $fatal(1,"No IRQ7 once the card is ready");
        // The card is only on slot 1.
        store('h04a,0); store('h04a,'h3003);
        if(card_select) $fatal(1,"Card selected through slot 2");
        store('h04a,0); store('h070,0);
        store('h074,'h10);
        store('h108,2); store('h104,'h18);
        repeat(6) @(negedge clk);
        if(!irq) $fatal(1,"Timer 0");
        addr='h104; access=1; #1;
        if(!rd[11]) $fatal(1,"Missing target flag");
        @(negedge clk); access=0;
        if(rd[11]) $fatal(1,"Flag persisted after read");
        // One NTSC frame is 263 lines of 2150 ticks. Counter 1 counts lines,
        // starting over at each VBlank, and counter 2 every eighth tick.
        store('h074,1); frame(clocks);
        store('h114,'h103); store('h124,'h200);
        frame(clocks);
        // The counters started a clock or two after the interrupt.
        if(clocks<263*2150-4 || clocks>263*2150) $fatal(1,"Frame of %0d ticks",clocks);
        addr='h120; #1;
        if(rd<clocks/8%65536-2 || rd>clocks/8%65536) $fatal(1,"Counter 2: %0d",rd);
        addr='h110; #1;
        if(rd!==0) $fatal(1,"Counter 1 after VBlank: %0d",rd);
        repeat(10*2150) @(negedge clk);
        if(rd!==10) $fatal(1,"Counter 1 after ten lines: %0d",rd);
        $finish;
    end
endmodule
