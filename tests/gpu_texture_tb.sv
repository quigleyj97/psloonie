// Textured, blended and masked sprites against a reference model, with
// random memory waits. Then a folded quad that blends over itself, and the textured pixel rate with memory that always hits.
module gpu_texture_tb;
    reg clk=0, reset=1, put=0;
    always #5 clk=!clk;
    reg [31:0] data;
    wire ready,req,write;
    wire [18:0] addr;
    wire [127:0] pixel;
    wire [7:0] lanes;
    reg [15:0] vram[0:524287], want[0:524287];
    reg fast=0, slow=0, done=0;
    integer wait_left=0;
    wire [18:0] base={addr[18:3],3'b0};
    wire ack=req && (write && fast || done);
    wire [127:0] line;
    // Garbage until the read is acknowledged.
    for (genvar i=0;i<8;i=i+1) assign line[i*16+:16]=ack ? vram[base+i] : 16'hdead;
    gpu dut(.clk(clk),.reset(reset),.odd(1'b0),.gp1(1'b0),.put(put),.get(1'b0),.data(data),
            .ready(ready),.req(req),.pixel_addr(addr),.write(write),.pixel_lanes(lanes),
            .pixel_data(pixel),.done(ack),.line_in(line),.field(1'b0));
    // A read must hold its address until it is acknowledged.
    reg waiting=0;
    reg [18:0] held;
    always @(posedge clk) begin
        if (waiting && (!req || write || addr!==held)) $fatal(1,"Read moved from %x to %x",held,addr);
        waiting<=req && !write && !ack; held<=addr;
        if (ack && write) for (integer i=0;i<8;i=i+1) if (lanes[i]) vram[base+i]<=pixel[i*16+:16];
        done<=0;
        if (req && !ack) begin
            if (wait_left==0) begin done<=1; wait_left<=fast ? 0 : slow ? 60 : $urandom%6; end
            else wait_left<=wait_left-1;
        end
    end
    task gp0(input [31:0] value);
        begin
            while (!ready) @(negedge clk);
            data=value; put=1;
            @(negedge clk); put=0;
        end
    endtask
    task settle;
        begin
            @(negedge clk);
            while (!ready) @(negedge clk);
            @(negedge clk);
        end
    endtask
    function [4:0] mix(input [4:0] b,f,input [1:0] method);
        integer sum;
        begin
            case (method)
                0: sum=(b+f)>>1;
                1: sum=b+f;
                2: sum=b>f ? b-f : 0;
                default: sum=b+(f>>2);
            endcase
            mix=sum>31 ? 31 : sum;
        end
    endfunction
    reg [13:0] mode;
    reg [19:0] window;
    reg [1:0] mask;
    reg [7:0] op, u0, v0, u, v;
    reg [23:0] tint;
    reg [14:0] clut;
    reg [15:0] texel, back, out;
    reg [9:0] page;
    integer x0,y0,w,h,x,y,k,channel,n,start,drawn;
    task draw;
        begin
            gp0({8'he1,10'b0,mode}); gp0({8'he2,4'b0,window}); gp0({30'h39800000,mask});
            gp0({op,tint}); gp0(y0<<16|x0); gp0({1'b0,clut,v0,u0}); gp0(h<<16|w);
        end
    endtask
    task model;
        for (y=0;y<h;y=y+1) for (x=0;x<w;x=x+1) begin
            u=mode[12] ? u0-x : u0+x; v=mode[13] ? v0-y : v0+y;
            u=(u & ~{window[4:0],3'b0}) | ({window[14:10],3'b0} & {window[4:0],3'b0});
            v=(v & ~{window[9:5],3'b0}) | ({window[19:15],3'b0} & {window[9:5],3'b0});
            page={mode[3:0],6'b0};
            case (mode[8:7])
                0: begin
                    texel=vram[{mode[4],v,page+10'(u>>2)}];
                    texel=vram[{clut[14:6],{clut[5:0],4'b0}+10'(texel[u[1:0]*4+:4])}];
                end
                1: begin
                    texel=vram[{mode[4],v,page+10'(u>>1)}];
                    texel=vram[{clut[14:6],{clut[5:0],4'b0}+10'(texel[u[0]*8+:8])}];
                end
                default: texel=vram[{mode[4],v,page+10'(u)}];
            endcase
            back=want[(y0+y)*1024+x0+x];
            out=texel;
            for (k=0;k<3;k=k+1) begin
                channel=texel[k*5+:5];
                if (!op[0]) channel=(channel*tint[k*8+:8])>>7;
                if (channel>31) channel=31;
                out[k*5+:5]=op[1] && texel[15] ? mix(back[k*5+:5],channel,mode[6:5]) : channel;
            end
            out[15]=texel[15] | mask[0];
            if (texel!=0 && !(mask[1] && back[15])) want[(y0+y)*1024+x0+x]=out;
        end
    endtask
    initial begin
        #60000000 $fatal(1,"Texture timeout");
    end
    initial begin
        for (n=0;n<524288;n=n+1) vram[n]=$urandom%5==0 ? 0 : $urandom;
        for (n=0;n<524288;n=n+1) want[n]=vram[n];
        repeat(4) @(negedge clk); reset=0;
        gp0('he3000000); gp0('he407ffff); gp0('he5000000);
        // Draw left of x=512 and sample right of it, so no sprite reads its
        // own output. 15-bit pages stop short of wrapping around.
        for (n=0;n<400;n=n+1) begin
            op=8'h64 | ($urandom & 3);
            mode=0; mode[8:7]=$urandom%3; mode[6:5]=$urandom; mode[4]=$urandom; mode[13:12]=$urandom;
            mode[3:0]=8+$urandom%(mode[8:7]==2 ? 5 : mode[8:7]==1 ? 7 : 8);
            window=$urandom%3 ? 0 : $urandom; mask=$urandom%3 ? 0 : $urandom;
            clut={9'($urandom),6'(32+$urandom%16)};
            tint=$urandom; u0=$urandom; v0=$urandom;
            x0=$urandom%440; y0=$urandom%480; w=1+$urandom%48; h=1+$urandom%16;
            draw; model;
        end
        settle;
        for (n=0;n<524288;n=n+1)
            if (vram[n]!==want[n]) $fatal(1,"Pixel %0d,%0d is %x, not %x",n%1024,n/1024,vram[n],want[n]);
        // Both triangles of this quad cover the same row of 8 pixels, 50%
        // blended twice. Slow memory keeps the first in flight while the
        // second is set up.
        gp0('he6000000); gp0('he1000000); slow=1;
        for (x=0;x<8;x=x+1) vram[x]=0;
        gp0('h2a0000f8); gp0(0); gp0(8); gp0('h00010000); gp0(0);
        settle; slow=0;
        for (x=0;x<8;x=x+1)
            if (vram[x][4:0]!==23) $fatal(1,"Folded quad %0d is %x",x,vram[x]);
        // New texels, then a new CLUT, must show in the next draw. The one in
        // between is off screen (x is -1024): it ends while its CLUT is being read.
        slow=1; window=0; mask=0; tint='h808080; op='h64; mode='h8; clut=15'h20;
        x0=0; y0=0; w=8; h=1; u0=0; v0=8;
        for (n=0;n<16;n=n+1) vram[512+n]=n+1;
        for (n=0;n<4;n=n+1) begin
            gp0('ha0000000); gp0('h00080200); gp0('h00010002); gp0(n[0] ? 'h22222222 : 'h11111111);
            if (n[1]) begin gp0('ha0000000); gp0('h00000200); gp0('h00010004); gp0('h01010101); gp0('h00070007); end
            x0=1024; draw; x0=0; draw; settle;
            for (x=0;x<8;x=x+1)
                if (vram[x]!==(n[1] ? (n[0] ? 7 : 257) : n[0]+2)) $fatal(1,"Stale texture %0d: %x",n,vram[x]);
        end
        slow=0;
        // A 4-bit sprite of opaque texels: fills cost a little, the rest
        // must run at one pixel per clock.
        for (n=0;n<16;n=n+1) vram[512+n]=n+1;
        fast=1; mode='h9; window=0; mask=0; clut=32; op='h64; tint='h808080;
        x0=0; y0=0; w=256; h=16; u0=0; v0=0;
        draw; start=$time; settle; drawn=($time-start)/10;
        if (drawn>4096*5/4) $fatal(1,"4096 textured pixels took %0d clocks",drawn);
        $finish;
    end
endmodule
