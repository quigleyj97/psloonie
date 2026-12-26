// Each channel in turn, with a memory that takes a few clocks per word, then the
// GPU list giving way to the CPU and to other channels.
module dma_tb;
    reg clk=0,reset=1,access=0,wr=0;
    always #5 clk=!clk;
    reg [6:0] addr=0;
    reg [31:0] wd;
    wire [31:0] rd,mw,gp_data;
    wire irq,busy,req,gp_write,gp_read,spu_next;
    wire [3:0] we;
    wire [21:0] ma;
    reg [31:0] mem[0:31];
    reg [2:0] delay_count=0;
    reg gp_room=1;
    reg [6:0] mdec_free=0;
    wire mdec_write;
    wire done=req && delay_count[1:0]==2;
    // Room for a few words is what gp_room promises; without it the queue
    // takes one now and then.
    wire gp_ready=gp_room || delay_count==7;
    integer words=0, released=0;
    // The queue had no room for a word in the last clock.
    reg refused=0;
    // Sound RAM is behind the same port, from 3 MiB up.
    reg [31:0] sound[0:31];
    wire in_sound=ma[21:19]==6;
    wire [31:0] mr=in_sound ? sound[ma[6:2]] : mem[ma[6:2]];
    reg [18:0] spu_addr=0;
    // Whichever device is read supplies the next number.
    wire cd_read,mdec_read;
    integer supplied=0;
    wire [31:0] source='h2000+supplied;
    dma dut(.access_en(access),.gp_valid(1'b1),.gp_result(source),.cd_data(source),
            .mdec_count(7'd4),.mdec_active(1'b1),.mdec_data(source),
            .line_words({mem[{ma[6:4],2'd3}],mem[{ma[6:4],2'd2}],mem[{ma[6:4],2'd1}],mem[{ma[6:4],2'd0}]}),
            .line_valid(4'hf),.line_early(1'b0),.reply(128'b0),.*);
    always @(posedge clk) begin
        if (gp_read || cd_read || mdec_read) supplied<=supplied+1;
        if (spu_next) spu_addr<=spu_addr+4;
    end
    integer decoded=0;
    always @(posedge clk) if (mdec_write) decoded<=decoded+1;
    always @(posedge clk) begin
        delay_count<=delay_count+1'b1;
        if (done && |we) begin
            if (in_sound) sound[ma[6:2]]<=mw; else mem[ma[6:2]]<=mw;
        end
        if (gp_write && gp_ready) begin
            if (gp_data!==32'h1000+words) $fatal(1,"Word %d got %x",words,gp_data);
            words<=words+1;
        end
        // The CPU may write to the queue in any clock the DMA is not busy. So the
        // DMA may only offer a word then if it has been waiting with it.
        refused<=gp_write && !gp_ready;
        if (gp_write && !busy) released<=released+1;
        if (gp_write && !busy && !refused) $fatal(1,"Word pushed after the bus was released");
    end
    task setreg(input [6:0] a,input [31:0] value);
        begin
            addr=a; wd=value; access=1; wr=1;
            @(negedge clk); access=0; wr=0;
        end
    endtask
    // A paused GPU transfer releases busy, so finish is CHCR bit 24. gaps counts
    // the clocks in which the bus was free before that.
    integer gaps;
    task wait_end(input [6:0] chcr);
        begin
            @(negedge clk);
            addr=chcr; #1; gaps=0;
            while(busy || rd[24]) begin if(!busy) gaps=gaps+1; @(negedge clk); addr=chcr; #1; end
        end
    endtask
    // Fill words 24 to 27 of RAM from a device.
    task receive(input [6:0] channel,input [31:0] size,input [31:0] chcr);
        integer first;
        begin
            first=supplied;
            for (integer i=23;i<29;i=i+1) mem[i]='hdead;
            setreg(channel,96); setreg(channel+4,size); setreg(channel+8,chcr);
            wait_end(channel+8);
            for (integer i=0;i<4;i=i+1)
                if(mem[24+i]!=='h2000+first+i) $fatal(1,"Channel %0d word %0d: %x",channel[6:4],i,mem[24+i]);
            if(supplied!=first+4 || mem[23]!=='hdead || mem[28]!=='hdead)
                $fatal(1,"Channel %0d moved too much",channel[6:4]);
        end
    endtask
    initial begin
        #30000 $fatal(1,"DMA timeout");
    end
    initial begin
        repeat(4) @(negedge clk); reset=0;
        setreg('h70,'h08000800);
        setreg('h74,'h00c40000);
        setreg('h60,12); setreg('h64,4); setreg('h68,'h11000002);
        wait_end('h68);
        if(mem[3]!==8 || mem[2]!==4 || mem[1]!==0 || mem[0]!==32'h00ffffff)
            $fatal(1,"OTC chain");
        if(!irq) $fatal(1,"No OTC IRQ");
        setreg('h74,'h40c40000);
        if(irq) $fatal(1,"DICR acknowledge");
        // Empty node followed by a two-word and a one-word node. The queue
        // fills up once the DMA has left the empty one, which it shows by
        // asking for the next. That is in another line, so it has to ask.
        mem[0]=16;
        mem[4]='h0200001c; mem[5]='h1000; mem[6]='h1001;
        mem[7]='h01ffffff; mem[8]='h1002;
        fork begin wait(req && ma==16); gp_room=0; wait(words==2); gp_room=1; end join_none
        setreg('h20,0); setreg('h28,'h01000401);
        wait_end('h28);
        if(words!=3 || !irq) $fatal(1,"GPU list");
        if(released==0) $fatal(1,"List DMA held the bus while the GPU was full");
        setreg('h74,'h04c40000);
        mem[8]='h1003; mem[9]='h1004; mem[10]='h1005; mem[11]='h1006;
        setreg('h20,32); setreg('h24,'h00020002); setreg('h28,'h01000201);
        wait_end('h28);
        addr='h24; #1;
        if(words!=7 || !irq || rd!==2) $fatal(1,"Slices");
        addr='h20; #1;
        if(rd!==48) $fatal(1,"MADR");
        // A list waits for queue room to start, gives way between entries
        // when room runs out, lets another channel through meanwhile, and
        // resumes at the next entry.
        mem[16]='h01000048; mem[17]='h1007; mem[18]='h01ffffff; mem[19]='h1008;
        gp_room=0;
        setreg('h20,64); setreg('h28,'h01000401);
        repeat(40) @(negedge clk);
        addr='h28; #1;
        if(words!=7 || busy || !rd[24]) $fatal(1,"List started without room");
        gp_room=1;
        // Room runs out as soon as the list has started.
        wait(busy); gp_room=0;
        repeat(40) @(negedge clk);
        addr='h28; #1;
        if(words!=8 || busy || !rd[24]) $fatal(1,"List did not yield between entries");
        addr='h20; #1;
        if(rd!==72) $fatal(1,"Yielded MADR %x",rd);
        mem[3]=0;
        setreg('h60,12); setreg('h64,4); setreg('h68,'h11000002);
        wait_end('h68);
        if(mem[3]!==8 || words!=8) $fatal(1,"OTC while the list waited");
        gp_room=1;
        wait_end('h28);
        if(words!=9) $fatal(1,"List resume");
        // The decoder asks for data during a list with plenty of room. The
        // list gives way after an entry and resumes.
        for (integer i=0;i<4;i=i+1) begin
            mem[16+2*i]=(i==3 ? 'h01ffffff : 'h01000048+8*i); mem[17+2*i]='h1009+i;
        end
        setreg('h70,'h08000908);
        setreg('h00,0); setreg('h04,'h00010002); setreg('h08,'h01000201);
        setreg('h20,64); setreg('h28,'h01000401);
        wait(words==10); mdec_free=64;
        wait(decoded==2);
        if(words>12) $fatal(1,"The list did not give way to the decoder");
        wait_end('h28);
        repeat(3) @(negedge clk);
        if(words!=13 || decoded!=2) $fatal(1,"List and decoder: %0d %0d",words,decoded);
        // From the MDEC, GPU and CD drive to RAM, and both ways with sound RAM.
        setreg('h70,'h08088888);
        // The MDEC gives the bus back between its two blocks.
        receive('h10,'h00020002,'h01000200);
        if(gaps!=1) $fatal(1,"MDEC: bus free for %0d clocks",gaps);
        receive('h20,'h00020002,'h01000200);
        if(gaps!=0) $fatal(1,"GPU: bus free for %0d clocks",gaps);
        receive('h30,4,'h11000000);
        spu_addr=64;
        setreg('h40,96); setreg('h44,'h00010004); setreg('h48,'h01000201); wait_end('h48);
        if(spu_addr!=80) $fatal(1,"Sound address %0d",spu_addr);
        for (integer i=0;i<4;i=i+1) begin
            if(sound[16+i]!==mem[24+i]) $fatal(1,"To sound RAM: word %0d is %x",i,sound[16+i]);
            sound[16+i]='h3000+i;
        end
        spu_addr=64;
        setreg('h40,96); setreg('h44,'h00010004); setreg('h48,'h01000200); wait_end('h48);
        for (integer i=0;i<4;i=i+1)
            if(mem[24+i]!=='h3000+i) $fatal(1,"From sound RAM: word %0d is %x",i,mem[24+i]);
        $finish;
    end
endmodule
