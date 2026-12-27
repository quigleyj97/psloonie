// Exercise a GP0 rectangle while the producer runs ahead of execution.
// Ready memory must see an opaque pixel pair per clock after pipeline fill:
// a whole 8-pixel line every fourth clock.
module gpu_throughput_tb;
    reg clk=0, reset=1, push=0;
    always #5 clk=!clk;
    reg [31:0] value;
    wire [31:0] head;
    wire ready,valid,consume;
    wire take=consume && valid;
    queues fifo(clk,reset,push,value,ready,valid,head,take);
    wire req,wr;
    wire [7:0] lanes;
    wire [18:0] addr;
    wire [127:0] color;
    gpu dut(.clk(clk),.reset(reset),.odd(1'b0),.gp1(1'b0),.put(take),.get(1'b0),
            .data(head),.ready(consume),.req(req),.pixel_addr(addr),.write(wr),
            .pixel_lanes(lanes),.pixel_data(color),.done(req),.line_in(128'b0),.field(1'b0));
    integer count=0,clock=0,prev=0;
    always @(posedge clk) begin
        clock=clock+1;
        if(req) begin
            if(!wr || color!=={8{count<256 ? 16'h001f : 16'h03e0}}) $fatal(1,"Color %x",color);
            if(addr!==((count/32)*1024+(count%32))) $fatal(1,"Address %x at %d",addr,count);
            if(lanes!==8'hff) $fatal(1,"Partial line %b at %d",lanes,count);
            if(count%256!=0 && prev+4!=clock) $fatal(1,"Pipeline bubble");
            count=count+8; prev=clock;
        end
    end
    task put(input [31:0] data);
        begin
            if(!ready) $fatal(1,"Unexpected FIFO backpressure");
            push=1; value=data; @(negedge clk); push=0;
        end
    endtask
    initial begin
        repeat(4) @(negedge clk); reset=0;
        put('he407ffff);
        put('h600000ff); put(0); put('h00080020);
        put('h6000ff00); put('h00080000); put('h00080020);
        if(count!=0) $fatal(1,"Producer did not overlap execution");
        repeat(600) @(negedge clk);
        if(count!=512 || valid) $fatal(1,"Pixels %d",count);
        $finish;
    end
endmodule
