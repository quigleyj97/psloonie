// A model of the ECP5's DDR output register.
// ODDRX1F captures both inputs on a rising edge, sending D0 then D1.
module ODDRX1F(input SCLK,RST,D0,D1,output reg Q);
    reg next_bit;
    always @(posedge SCLK) begin Q<=D0; next_bit<=D1; end
    always @(negedge SCLK) Q<=next_bit;
endmodule

// Receives what hdmi_controller sends for the first 32 lines of 640x480p, with
// 25 MHz pixels, a 125 MHz shift clock and 48 kHz PCM.
module video_tb;
    reg clk=0,fast=0,audio_clk=0;
    always #20 clk=!clk;
    always #4 fast=!fast;
    always #14 audio_clk=!audio_clk;
    wire [3:0] pins;
    wire [9:0] h,v;
    localparam [15:0] LEFT=16'h8123, RIGHT=16'h4567;
    reg audio_reset=1;
    reg [15:0] left,right;
    initial begin
        wait(v==1);
        @(negedge audio_clk);
        audio_reset=0; left=LEFT; right=RIGHT;
    end
    // Swap channels in the 25th sample window on the audio clock.
    always @(posedge audio_clk) if(v==16) begin left<=RIGHT; right<=LEFT; end
    // The first line is black, and there is no sound until audio_reset ends.
    wire [7:0] pairs;
    hdmi_controller dut(
        .pixel_clock(clk),.shift_clock(fast),
        .video_data(v!=0 ? 24'hff0000 : 24'b0),.x(h),.y(v),
        .audio_clock(audio_clk),.audio_left(audio_reset ? 16'b0 : left),
        .audio_right(audio_reset ? 16'b0 : right),
        .lane_bits(pairs)
    );
    for (genvar i=0;i<4;i=i+1) begin : lanes
        ODDRX1F ser(.SCLK(fast),.RST(1'b0),.D0(pairs[2*i]),.D1(pairs[2*i+1]),.Q(pins[i]));
    end
    reg [9:0] symbol[0:3];
    function automatic [7:0] decode(input [9:0] s);
        reg [7:0] q;
        begin
            q=s[9] ? ~s[7:0] : s[7:0];
            decode[0]=q[0];
            for(integer i=1;i<8;i=i+1) decode[i]=q[i]^q[i-1]^!s[8];
        end
    endfunction
    task receive;
        begin
            for(integer i=0;i<10;i=i+1) begin
                #1;
                for(integer j=0;j<4;j=j+1) symbol[j][i]=pins[j];
                @(fast);
            end
            if(symbol[3]!==10'b0000011111) $fatal(1,"TMDS clock lane");
        end
    endtask

    function automatic [3:0] terc4(input [9:0] s);
        case(s)
            10'h29c: terc4=0;  10'h263: terc4=1;  10'h2e4: terc4=2;  10'h2e2: terc4=3;
            10'h171: terc4=4;  10'h11e: terc4=5;  10'h18e: terc4=6;  10'h13c: terc4=7;
            10'h2cc: terc4=8;  10'h139: terc4=9;  10'h19c: terc4=10; 10'h2c6: terc4=11;
            10'h28e: terc4=12; 10'h271: terc4=13; 10'h163: terc4=14; 10'h2c3: terc4=15;
            default: $fatal(1,"Invalid TERC4 %x",s);
        endcase
    endfunction

    // Including the transmitted BCH byte must leave zero remainder.
    function automatic [7:0] bch(input [63:0] data);
        bch=0;
        for(integer i=0;i<64;i=i+1)
            bch=(bch>>1) ^ ((bch[0]^data[i]) ? 8'h83 : 8'h00);
    endfunction

    integer samples=0,acr=0;
    task packet;
        reg [31:0] header;
        reg [63:0] subpacket[0:3];
        reg [3:0] blue,green,red;
        begin
            for(integer i=0;i<32;i=i+1) begin
                receive();
                blue=terc4(symbol[0]);
                green=terc4(symbol[1]);
                red=terc4(symbol[2]);
                header[i]=blue[2];
                for(integer k=0;k<4;k=k+1)
                    subpacket[k][2*i+:2]={red[k],green[k]};
            end
            if(bch(header)!==0) $fatal(1,"Header BCH");
            for(integer k=0;k<4;k=k+1) begin
                if(bch(subpacket[k])!==0) $fatal(1,"Subpacket BCH");
                case(header[7:0])
                    0: ; // Null packet
                    1: begin
                        // CTS=25000, N=6144 for 48 kHz at 25 MHz.
                        if(subpacket[k][55:0]!==56'h001800_a86100_00) $fatal(1,"ACR");
                        if(k==0) acr=acr+1;
                    end
                    2: if(header[8+k]) begin
                        if(samples==0 && subpacket[k][47:0]!==0) $fatal(1,"Reset silence");
                        // Windows 1 and 24 straddle reset release and the swap.
                        if(samples>1 && samples!=24 && subpacket[k][47:0] !==
                           (samples<24 ? {RIGHT,8'b0,LEFT,8'b0} : {LEFT,8'b0,RIGHT,8'b0}))
                            $fatal(1,"Stereo PCM sample %d: %x",samples,subpacket[k]);
                        if((^{subpacket[k][51:48],subpacket[k][23:0]})!==0 ||
                           (^{subpacket[k][55:52],subpacket[k][47:24]})!==0)
                            $fatal(1,"IEC 60958 parity");
                        samples=samples+1;
                    end
                    default: $fatal(1,"Unexpected packet %x",header);
                endcase
            end
        end
    endtask

    initial begin
        @(posedge pins[3]);
        for(integer line=0;line<32;line=line+1) begin
            repeat(640) begin
                receive();
                if({decode(symbol[2]),decode(symbol[1]),decode(symbol[0])} !==
                   (line==0 ? 24'h000000 : 24'hff0000)) $fatal(1,"Video pixel on line %d",line);
            end
            receive();
            if(symbol[0]!==10'b1010101011 || symbol[2]!==10'b1101010100)
                $fatal(1,"Blanking symbols");
            repeat(13) receive();
            packet();
            packet();
            repeat(82) receive();
        end
        if(samples!=48 || acr!=1) $fatal(1,"Got %d samples and %d ACR packets",samples,acr);
        $finish;
    end
    initial #1100000 $fatal(1,"Video timeout");
endmodule
