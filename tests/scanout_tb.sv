// Shows a few lines of VRAM in each display mode, while the SDRAM controller's
// other port is kept busy. Taken from the display half of loader_tb.sv.
module scanout_tb;
    // The latest edge to capture read data on, so the slowest reads.
    localparam TAP=3;
    localparam ROW=4, COLUMN=1021;
    localparam [6:0] I640=7'h27, I512=7'h26, I320_24BIT=7'h35, P320=7'h01;
    reg clk=0,mem_clk=0,pixel_clk=0,reset=1,pixel_reset=1;
    always #15 clk=!clk;
    always #5 mem_clk=!mem_clk;
    always #21 pixel_clk=!pixel_clk;

    reg [6:0] mode=I640;
    reg field=0;
    reg [9:0] h=0,v=524;
    always @(posedge pixel_clk) if(!pixel_reset) begin
        h<=h==799 ? 0 : h+1;
        if(h==799) v<=v==524 ? 0 : v+1;
    end
    wire scan_toggle,scan_bank,scan_ack,scan_we,active,underrun;
    wire [15:0] scan_line,scan_data;
    wire [10:0] scan_addr;
    wire [14:0] rgb;
    wire [23:0] rgb24;
    // Each scanned line crosses the right edge of VRAM, and so two banks of
    // the line buffer.
    scanout dut(.origin({9'(ROW),10'(COLUMN)}),.blank(pixel_reset),.*);

    reg req=0;
    reg [17:0] line;
    reg [15:0] mask;
    reg [127:0] payload;
    wire initialized,accept,done,early,oe;
    wire [127:0] reply;
    wire [15:0] dq_out,dq_in;
    wire [12:0] a;
    wire [1:0] ba,dqm;
    wire [2:0] pins;
    sdram_controller ram(.mem_reset(reset),.word(2'b0),.tap(2'(TAP)),.*);
    sdram_chip #(TAP) chip(.clk(mem_clk),.corrupt(1'b0),.dq_in(dq_out),.dq(dq_in),.*);

    task burst(input [17:0] target,input [15:0] lanes,input [127:0] value);
        begin
            line=target; mask=lanes; payload=value; req=1;
            #1; while(!accept) begin @(negedge clk); #1; end
            @(negedge clk); req=0;
            if(!lanes) begin
                while(!done) @(negedge clk);
                if(reply!==value) $fatal(1,"Read %x at %x expected %x",reply,target,value);
                @(negedge clk);
            end
        end
    endtask

    // Every halfword of VRAM holds its own address.
    function automatic [15:0] half(input integer row,input integer column);
        half=row*1024+column%1024;
    endfunction
    function automatic [7:0] line_byte(input integer row,input integer n);
        reg [15:0] pair;
        begin
            pair=half(row,COLUMN+n/2);
            line_byte=n%2 ? pair[15:8] : pair[7:0];
        end
    endfunction
    task check15(input integer row,input integer x);
        reg [15:0] want;
        begin
            want=half(row,COLUMN+x);
            if(rgb!==want[14:0]) $fatal(1,"RGB %x h %0d v %0d expected %x",rgb,h,v,want[14:0]);
            if(rgb24!=={want[4:0],want[4:2],want[9:5],want[9:7],want[14:10],want[14:12]})
                $fatal(1,"RGB24 %x h %0d v %0d for %x",rgb24,h,v,want[14:0]);
        end
    endtask
    task check24(input integer row,input integer x);
        if(rgb24!=={line_byte(row,3*x),line_byte(row,3*x+1),line_byte(row,3*x+2)})
            $fatal(1,"RGB24 %x h %0d v %0d",rgb24,h,v);
    endtask

    // Change the mode near the end of a line. The next line has already been
    // requested, and a row lasts two, so allow for a few lines of either.
    always @(negedge pixel_clk) if(!pixel_reset && h==700) case(v)
        4: mode=I512;
        14: mode=I320_24BIT;
        24: begin mode=I640; field=1; end
        34: mode=P320;
    endcase
    always @(negedge pixel_clk) if(!pixel_reset) begin
        if(underrun) $fatal(1,"Line underrun");
        if(h<640) begin
            if(active!==(v<480)) $fatal(1,"Active %b on line %0d",active,v);
            // 480i repeats each line of one field. Those of field 0 start on
            // even lines, and those of field 1 on odd ones.
            if(v<6) check15(ROW+v/2*2,h);
            else if(v<16) check15(ROW+v/2*2,h*4/5);
            else if(v>=18 && v<26) check24(ROW+v/2*2,h/2);
            else if(v>=28 && v<34) check15(ROW+(v-1)/2*2+1,h);
            else if(v>=36 && v<480) check15(ROW+v/2,h/2);
        end
    end

    initial begin
        repeat(5) @(negedge clk); reset=0;
        // See sdram_controller.vhdl for how rows of VRAM map to the chip's.
        for(integer row=0;row<48;row=row+1)
            for(integer column=0;column<1024;column=column+1)
                chip.cells[{1'b1,row[0],row[8:1],1'b0,column[9:0]}]=half(row,column);
        wait(initialized);
        // The counters start one line ahead of the first visible one.
        @(negedge pixel_clk); pixel_reset=0;
        @(negedge clk);
        while(v==524 || v<42) begin
            burst('h2f040,'hffff,'1);
            burst('h2f000,'hffff,'0);
            // Reads that each open a row take the longest: a line must
            // still arrive in time between nothing but those.
            repeat(200) begin
                burst('h2f040,0,'1);
                burst('h2f000,0,'0);
            end
        end
        $finish;
    end
    initial #3000000 $fatal(1,"Scanout timeout");
endmodule
