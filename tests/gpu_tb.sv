module gpu_tb;
    reg clk=0, reset=1, gp1=0, put=0, get=0;
    always #5 clk=!clk;
    reg [31:0] data;
    wire ready,valid,irq,blank,req,write;
    wire [31:0] result,status;
    wire [18:0] display,addr;
    wire [6:0] mode;
    wire [127:0] pixel;
    wire [7:0] lanes;
    reg [15:0] vram[0:524287];
    reg [1:0] wait_count=0;
    wire done=req && &wait_count;
    gpu dut(clk,reset,1'b0,gp1,put,get,data,ready,valid,result,status,irq,
            display,mode,blank,req,addr,write,lanes,pixel,done,
            {vram[{addr[18:3],3'd7}],vram[{addr[18:3],3'd6}],vram[{addr[18:3],3'd5}],
             vram[{addr[18:3],3'd4}],vram[{addr[18:3],3'd3}],vram[{addr[18:3],3'd2}],
             vram[{addr[18:3],3'd1}],vram[{addr[18:3],3'd0}]},1'b0);
    always @(posedge clk) begin
        wait_count<=req ? wait_count+1'b1 : 0;
        if (write && done)
            for (integer i=0;i<8;i=i+1) if (lanes[i]) vram[{addr[18:3],i[2:0]}]<=pixel[i*16+:16];
    end
    task gp0(input [31:0] value);
        begin
            while (!ready) @(negedge clk);
            data=value; put=1;
            @(negedge clk); put=0;
        end
    endtask
    task response(input [15:0] lo,hi);
        begin
            while (!valid) @(negedge clk);
            if(result[15:0]!==lo || result[31:16]!==hi) $fatal(1,"Readback %x",result);
            get=1; @(negedge clk); get=0;
        end
    endtask
    initial begin
        #200000 $fatal(1,"GPU timeout");
    end
    initial begin
        repeat(4) @(negedge clk); reset=0;
        if(status!==32'h14802000) $fatal(1,"GPUSTAT");
        // An odd x, 3x2 upload wraps at both edges. Readback crosses rows.
        gp0('ha0000000); gp0('h01ff03ff); gp0('h00020003);
        gp0('h22221111); gp0('h44443333); gp0('h66665555);
        gp0('hc0000000); gp0('h01ff03ff); gp0('h00020003);
        response('h1111,'h2222); response('h3333,'h4444); response('h5555,'h6666);
        // Drawing area, flat quad and mask preservation.
        gp0('he407ffff); gp0('he6000001);
        gp0('h280000ff); gp0('h00020002); gp0('h00020006); gp0('h00060002); gp0('h00060006);
        gp0('he6000002); gp0('h6800ff00); gp0('h00030003);
        gp0('ha0000000); gp0('h00030003); gp0('h00010002); gp0('h12345678);
        gp0('he6000000);
        if(vram[3*1024+3]!==16'h801f) $fatal(1,"Mask bit");
        // Identity textured sprite reads two palette entries from row zero.
        gp0('ha0000000); gp0(16); gp0('h00010002); gp0('h03e0001f);
        gp0('ha0000000); gp0(64); gp0('h00010001); gp0('h00000010);
        gp0('he1000001); gp0('h65808080); gp0('h00080008); gp0('h00010000); gp0('h00010002);
        gp0('hc0000000); gp0('h00080008); gp0('h00010002); response('h001f,'h03e0);
        // Gouraud triangle, barycentric interpolation at (2,2).
        gp0('h300000ff); gp0(0); gp0('h0000ff00); gp0(8); gp0('h00ff0000); gp0('h00080000);
        gp0(0);
        if(vram[2050]!=={1'b0,5'd8,5'd8,5'd16}) $fatal(1,"Gouraud %x",vram[2050]);
        $finish;
    end
endmodule
