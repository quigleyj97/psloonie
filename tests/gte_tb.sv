module gte_tb;
    reg clk=0,reset=1,issue=0;
    always #5 clk=!clk;
    reg [5:0] sel,dst;
    reg [31:0] operand;
    reg [24:0] command;
    reg write_enable=0;
    wire [31:0] result;
    wire busy;
    gte dut(clk,reset,sel,result,write_enable,dst,operand,issue,command,busy);
    task send(input [24:0] value);
        begin
            command=value; issue=1;
            @(negedge clk); issue=0;
            while(busy) @(negedge clk);
        end
    endtask
    task setreg(input [5:0] n,input [31:0] value);
        begin
            dst=n; operand=value; write_enable=1;
            @(negedge clk); write_enable=0;
        end
    endtask
    task checkreg(input [5:0] n,input [31:0] value);
        begin
            sel=n;
            @(negedge clk);
            if(result!==value) $fatal(1,"GTE r%0d %x expected %x",n,result,value);
        end
    endtask
    initial begin
        repeat(4) @(negedge clk); reset=0;
        setreg(30,'hfffffff0); checkreg(31,28);
        setreg(28,'h1234); checkreg(29,'h1234);
        setreg(32,4096); setreg(34,4096); setreg(36,4096);
        setreg(58,128);
        setreg(0,32'hffec0028); setreg(1,256);
        send(25'h180001);
        checkreg(14,32'hfff60014);
        checkreg(19,256);
        setreg(15,0); setreg(15,10); setreg(15,20<<16);
        send(25'h140006);
        checkreg(24,200);
        // NCLIP at the coordinate extremes: the sum wraps to 32 bits.
        setreg(15,32'h7fff8000); setreg(15,32'h80007fff); setreg(15,32'ha4603039);
        send(25'h140006);
        checkreg(24,32'hd49a2b66);
        setreg(61,1024); setreg(17,128); setreg(18,128);
        send(25'h15802d);
        checkreg(7,128); checkreg(24,512*1024);
        // AVSZ4 adds SZ0 and scales by ZSF4.
        setreg(62,512); setreg(16,256);
        send(25'h16802e);
        checkreg(24,768*512); checkreg(7,96);
        // Spyro interpolates animated coordinates using INTPL. Results
        // remain signed in the MACs even when RGB output clamps.
        setreg(8,2048); setreg(9,-200); setreg(10,300); setreg(11,4000);
        setreg(53,100); setreg(54,-100); setreg(55,4200);
        setreg(6,'h34ff8000);
        send(25'h0980011);
        checkreg(25,-50); checkreg(26,100); checkreg(27,4100);
        checkreg(9,-50); checkreg(22,'h34ff0600);
        // DPCS uses RGBC as its source. Check the FIFO and clamped delta.
        setreg(53,2048); setreg(54,0); setreg(55,-60000);
        send(25'h0780010);
        checkreg(25,1024); checkreg(26,1024); checkreg(27,4080-16384);
        checkreg(21,'h34ff0600); checkreg(22,'h34004040);
        // (2,-3,5) cross (7,11,-13) = (-16,61,43).
        setreg(32,2); setreg(34,-3); setreg(36,5);
        setreg(9,7); setreg(10,11); setreg(11,-13);
        send(25'h170000c);
        checkreg(25,-16); checkreg(26,61); checkreg(27,43);
        checkreg(9,-16); checkreg(10,61); checkreg(11,43);
        setreg(32,4096); setreg(34,0); setreg(36,0);
        send(25'h178000c);
        checkreg(9,0); checkreg(10,-43); checkreg(11,61);
        // CC with identity color matrix, background and signed saturation.
        setreg(48,4096); setreg(50,4096); setreg(52,4096);
        setreg(45,1024); setreg(46,0); setreg(47,0);
        setreg(9,1024); setreg(10,4096); setreg(11,-4096);
        setreg(6,'h34ff8040);
        send(25'h138041c);
        checkreg(22,'h34008020);
        $finish;
    end
endmodule
