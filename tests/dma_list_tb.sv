module dma_list_tb;
    reg clk=0,reset=1;
    always #5 clk=!clk;
    integer t=0,left=-1;
    reg chaos=1,hurry=0;
    reg [127:0] reply;
    wire early;
    always @(posedge clk) t<=t+1;

    // DMA
    reg access=0; reg [6:0] addr='h28; reg [31:0] wd=0;
    wire [31:0] rd,dma_mw,gp_data,mr;
    wire irq,busy,dma_req,dma_ack,gp_write,gp_ready,gp_room;
    wire [21:0] dma_ma; wire [3:0] dma_we;
    wire [127:0] whole; wire [3:0] current;
    dma dut(.clk(clk),.reset(reset),.access_en(access),.wr(access),.addr(addr),.wd(wd),.rd(rd),.irq(irq),.busy(busy),
        .req(dma_req),.ma(dma_ma),.we(dma_we),.mw(dma_mw),.done(dma_ack),.mr(mr),
        .gp_write(gp_write),.gp_data(gp_data),.gp_ready(gp_ready),.gp_valid(1'b0),.gp_result(32'b0),
        .spu_addr(19'b0),.cd_data(32'b0),.mdec_free(7'd0),.mdec_count(7'd0),.mdec_active(1'b0),.mdec_data(32'b0),
        .gp_room(gp_room),.line_words(whole),.line_valid(current),.line_early(early),.reply(reply));

    // Command queue
    integer level=0,drain=1,sent=0;
    assign gp_ready=level<16;
    assign gp_room=level<12;

    // The CPU's stores on their way
    reg [20:0] qa[0:3]; reg [31:0] qw[0:3]; integer waiting=0;
    wire queue_ack,req,ack; wire [21:0] ma; wire [3:0] we; wire [31:0] mw;
    cpu_bus port(clk,reset,busy,dma_req,dma_ma,dma_we,dma_mw,dma_ack,
        waiting!=0,qa[0],qw[0],4'hf,queue_ack,1'b0,22'b0,,1'b0,1'b0,22'b0,4'b0,32'b0,,req,ma,we,mw,ack);

    // Cache and memory, answering as the SDRAM controller does
    wire valid; wire [17:0] line; wire [15:0] mask; wire [127:0] payload; wire [1:0] first;
    reg [127:0] ram[0:8191];
    integer latency=5;
    assign early=hurry && left==2;
    wire done=left==0;
    wire taken=valid && mask!=0 && left<0;
    line_cache memory(clk,reset,1'b0,req,ma,{12'b0,we}<<{ma[3:2],2'b0},{4{mw}},ack,mr,
        valid,line,mask,payload,taken,done,reply,,whole,current,first,early);
    wire [127:0] stored=ram[line[12:0]];
    always @* begin
        reply=stored;
        if (left!=0) reply[32*2'(first+3)+:32]=32'hbad3bad3;
        if (left>1 || left<0) reply[32*2'(first+2)+:32]=32'hbad2bad2;
        if (left>2 || left<0) reply={4{32'hbad0bad0}};
    end
    always @(posedge clk) begin
        if (taken) for (integer i=0;i<16;i=i+1) if (mask[i]) ram[line[12:0]][8*i+:8]<=payload[8*i+:8];
        if (left>=0) left<=left-1;
        else if (valid && mask==0) begin left<=latency+(chaos ? $urandom%6 : 0); hurry<=!chaos || $urandom%4!=0; end
        if (reset) left<=-1;
    end

    // The transfer: where its words are, in order, and what they hold.
    integer place[0:4095]; reg [31:0] value[0:32767];
    integer total=0,edits=0,late_edits=0,paused_edits=0,k;
    // Look at the edge, change things just after it.
    reg s_word,s_ack,s_busy,s_paused; reg [31:0] s_data;
    always @(posedge clk) begin
        s_word=gp_write && gp_ready; s_data=gp_data; s_ack=queue_ack; s_busy=busy; s_paused=gp_write && !busy;
        #1;
        if (s_word) begin
            if (sent>=total) $fatal(1,"Word %0d of %0d",sent,total);
            if (s_data!==value[place[sent]]) $fatal(1,"Word %0d at %x is %x, expected %x",sent,4*place[sent],s_data,value[place[sent]]);
            sent=sent+1; level=level+1;
        end
        if (level>0 && $urandom%drain==0) level=level-1;
        if (s_ack) begin
            for (integer i=0;i<3;i=i+1) begin qa[i]=qa[i+1]; qw[i]=qw[i+1]; end
            waiting=waiting-1;
        end
        // The CPU steps in clocks where the DMA leaves the bus alone. One word
        // may be in the DMA's hands already.
        if (chaos && !s_busy && !reset && waiting<4 && sent+1<total && $urandom%2) begin
            k=sent+1+$urandom%(total-sent-1 > 12 ? 12 : total-sent-1);
            value[place[k]]=$urandom;
            qa[waiting]=4*place[k]; qw[waiting]=value[place[k]]; waiting=waiting+1;
            edits=edits+1; if (sent>0) late_edits=late_edits+1;
            if (s_paused) paused_edits=paused_edits+1;
        end
    end

    task setreg(input [6:0] a,input [31:0] v);
        begin
            // A device access waits for the DMA and for earlier stores.
            while (busy || waiting!=0) @(negedge clk);
            addr=a; wd=v; access=1; @(negedge clk); access=0; addr='h28;
        end
    endtask
    task put(input integer w,input [31:0] v); // set up memory directly
        begin value[w]=v; ram[w/4][32*(w%4)+:32]=v; end
    endtask
    // Lists of random entries at random places, or blocks in a row.
    integer at,next,words,entries;
    task build_list(input integer n,input integer most);
        begin
            total=0; at=1024+$urandom%64;
            put(1023,0);
            for (integer e=0;e<n;e=e+1) begin
                words=e%5==4 ? 0 : 1+$urandom%most;
                next=at+words+1+($urandom%3==0 ? $urandom%9 : 0);
                put(at,{8'(words),e==n-1 ? 24'hffffff : 24'(4*next)});
                for (integer i=1;i<=words;i=i+1) begin put(at+i,$urandom); place[total]=at+i; total=total+1; end
                if (e==0) entries=at;
                at=next;
            end
        end
    endtask
    task finish;
        begin
            @(negedge clk); addr='h28; #1;
            while (rd[24] || busy) begin @(negedge clk); addr='h28; #1; end
            repeat(20) @(negedge clk);
            if (sent!=total) $fatal(1,"%0d of %0d words",sent,total);
            total=0; sent=0; // The CPU has nothing left to edit.
        end
    endtask
    integer began,chains=0;
    initial begin
        for (integer i=0;i<8192;i=i+1) ram[i]=0;
        repeat(4) @(negedge clk); reset=0;
        repeat(2100) @(negedge clk); // The cache clears its tags.
        setreg('h70,'h08000800); 
        for (integer run=0;run<300;run=run+1) begin
            // Nothing cached from the last run's direct writes to memory.
            reset=1; repeat(2) @(negedge clk); reset=0; repeat(2100) @(negedge clk);
            sent=0; level=0; drain=1+$urandom%6; latency=4+$urandom%4;
            setreg('h70,'h08000800);
            if (run%3!=2) begin
                build_list(4+$urandom%20,run%2 ? 4 : 14);
                setreg('h20,4*entries); setreg('h28,'h01000401);
                // Another channel wants the bus in the middle, a few times.
                addr='h28; #1;
                while (rd[24]) begin
                    repeat($urandom%40) @(negedge clk);
                    for (integer i=0;i<16;i=i+1) ram[60+i/4][32*(i%4)+:32]=32'hdeadbeef;
                    setreg('h60,'h3fc); setreg('h64,16); setreg('h68,'h11000002);
                    addr='h68; #1; while (rd[24] || busy) begin @(negedge clk); addr='h68; #1; end
                    repeat(400) if (ram[60][31:0]==32'hdeadbeef) @(negedge clk); // The last line leaves the cache.
                    for (integer i=0;i<16;i=i+1)
                        if (ram[60+i/4][32*(i%4)+:32]!==(i==0 ? 32'h00ffffff : 32'h3c0+4*(i-1)))
                            $fatal(1,"Cleared table word %0d is %x",i,ram[60+i/4][32*(i%4)+:32]);
                    chains=chains+1; addr='h28; #1;
                end
            end else begin
                total=0; at=1024+$urandom%8;
                for (integer i=0;i<60;i=i+1) begin put(at+i,$urandom); place[i]=at+i; end
                total=60;
                setreg('h20,4*at); setreg('h24,'h0004000f); setreg('h28,'h01000201);
            end
            finish();
        end
        if (edits<1200 || late_edits<600 || paused_edits<400 || chains<200)
            $fatal(1,"Too little traffic: %0d %0d %0d %0d",edits,late_edits,paused_edits,chains);
        // A long transfer with nothing in its way.
        chaos=0; drain=1; latency=5; sent=0; level=0;
        reset=1; repeat(2) @(negedge clk); reset=0; repeat(2100) @(negedge clk); setreg('h70,'h08000800);
        for (integer i=0;i<240;i=i+1) begin put(1024+i,$urandom); place[i]=1024+i; end
        total=240;
        setreg('h20,4096); setreg('h24,'h000100f0); setreg('h28,'h01000201);
        began=t; finish();
        if (t-began>240*5/2) $fatal(1,"%0d clocks for 240 words",t-began);
        $display("PASS list: %0d edits, %0d during a transfer, %0d while it was paused; 240 words in %0d clocks",
                 edits,late_edits,paused_edits,t-began-20);
        $finish;
    end
    initial #60000000 $fatal(1,"Timeout: busy %b sent %0d of %0d",busy,sent,total);
endmodule
