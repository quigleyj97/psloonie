// Behavioural SD card in SPI mode (mode 0) for testbenches. It samples MOSI on
// rising SCLK and shifts MISO after falling SCLK. Each response waits one byte
// (NCR), writes report a few busy bytes and the first ACMD41 is busy. During a
// multi-block read it obeys only CMD12.
// Storage covers `blocks` 512-byte blocks. Unwritten bytes follow pattern().
module sd_model #(parameter blocks=4096) (input sclk, cs_n, mosi, output miso);
    reg [7:0] mem[0:blocks*512-1];
    reg [blocks-1:0] written=0;
    function [7:0] pattern(input [31:0] i);
        pattern=i[7:0] ^ i[15:8] ^ i[23:16] ^ 8'h5a;
    endfunction
    function [7:0] peek(input [31:0] i);
        peek=i/512<blocks && written[i/512] ? mem[i] : pattern(i);
    endfunction

    reg [7:0] out[0:8191];
    integer rd=0, wr=0;
    task put(input [7:0] b); begin out[wr%8192]=b; wr=wr+1; end endtask
    reg [7:0] in_shift, out_shift=8'hff;
    integer in_bits=0, out_bits=0;
    assign miso=cs_n ? 1'b1 : out_shift[7];

    reg [7:0] cmd[0:5];
    integer cmd_len=0, acmd=0, ready_after=2, write_mode=0, write_len=0;
    integer reading=0;
    // Where the last multi-block read started.
    reg [31:0] first_block;
    reg [31:0] read_block, write_block;
    reg app=0;
    integer reads=0, commands=0;
    // A test sets deaf to make the card ignore that many commands.
    integer deaf=0;
    // Or refuse that many written blocks, stay busy for longer after each
    // write, or take longer to find a block (in bytes).
    integer refuse=0, busy=3, seek=1, stored=0;
    // Or answer CMD18 with an error although the read starts, or replace a data
    // token with an error, that many times.
    integer garble=0, spoil=0;
    // Or send a wrong CRC after that many more blocks.
    integer damage=0;
    function [15:0] crc16(input [15:0] crc, input [7:0] b);
        begin
            crc16={crc[7:0],crc[15:8]}^b;
            crc16=crc16^crc16[7:4];
            crc16=crc16^(crc16<<12);
            crc16=crc16^(crc16[7:0]<<5);
        end
    endfunction
    // SDHC cards count blocks. Older ones count bytes, and the oldest do not
    // know CMD8.
    reg sdhc=1, version2=1;
    task queue_block(input [31:0] b);
        integer i;
        reg [15:0] crc;
        begin
            crc=0;
            for (i=0;i<seek;i=i+1) put(8'hff);
            if (spoil) begin spoil=spoil-1; put(8'h08); end else put(8'hfe);
            for (i=0;i<512;i=i+1) begin
                put(peek(b*512+i)); crc=crc16(crc,peek(b*512+i));
            end
            if (damage) begin damage=damage-1; if (damage==0) crc=crc^16'h0100; end
            put(crc[15:8]); put(crc[7:0]);
            reads=reads+1;
        end
    endtask
    task command;
        reg [31:0] arg;
        integer i;
        begin
            arg={cmd[1],cmd[2],cmd[3],cmd[4]};
            if (!sdhc && (cmd[0][5:0]==17 || cmd[0][5:0]==18 || cmd[0][5:0]==24)) begin
                if (arg%512) $fatal(1,"Unaligned address %x",arg);
                arg=arg/512;
            end
            commands=commands+1;
            if (deaf) deaf=deaf-1;
            else if (!reading || cmd[0][5:0]==12) begin put(8'hff); case (cmd[0][5:0])
                0: begin put(8'h01); ready_after=2; end
                8: if (!version2) put(8'h05);
                   else begin put(8'h01); put(0); put(0); put(8'h01); put(cmd[4]); end
                55: begin put(ready_after ? 8'h01 : 8'h00); app=1; end
                41: if (app) begin
                        if (ready_after) ready_after=ready_after-1;
                        put(ready_after ? 8'h01 : 8'h00);
                    end else put(8'h04);
                58: begin put(0); put(sdhc ? 8'hc0 : 8'h80); put(8'hff); put(8'h80); put(0); end
                16: put(0);
                9: begin
                    // CSD 2.0, C_SIZE 7 gives 4 MiB.
                    put(0); put(8'hff); put(8'hfe);
                    put(8'h40); for (i=0;i<6;i=i+1) put(0);
                    put(0); put(0); put(8'h07);
                    for (i=0;i<6;i=i+1) put(0);
                    put(0); put(0);
                end
                17: begin put(0); queue_block(arg); end
                18: begin
                    if (garble) begin garble=garble-1; put(8'h08); end else put(0);
                    reading=1; first_block=arg; read_block=arg; queue_block(arg); end
                12: begin
                    reading=0; rd=wr;
                    put(8'hff); put(8'hff); put(0); put(0); put(0);
                end
                24: begin put(0); write_mode=1; write_block=arg; end
                25: begin put(0); write_mode=2; write_block=arg; end
                13: begin put(0); put(0); end
                default: put(8'h04);
            endcase end
            if (cmd[0][5:0]!=55) app=0;
        end
    endtask
    task receive(input [7:0] b);
        integer k;
        begin
            if (write_len) begin
                if (write_len>2 && !refuse) begin
                    mem[write_block*512+512-(write_len-2)]=b;
                end
                write_len=write_len-1;
                if (write_len==0) begin
                    if (refuse) begin refuse=refuse-1; put(8'heb); end
                    else begin
                        written[write_block]=1; stored=stored+1;
                        write_block=write_block+1;
                        put(8'he5);
                    end
                    for (k=0;k<busy;k=k+1) put(0);
                    if (write_mode==1) write_mode=0;
                end
            end else if (write_mode && b==8'hfe && write_mode==1) write_len=514;
            else if (write_mode==2 && b==8'hfc) write_len=514;
            else if (write_mode==2 && b==8'hfd) begin
                write_mode=0; put(8'hff); put(0); put(0); put(0);
            end else if (cmd_len || b[7:6]==2'b01) begin
                cmd[cmd_len]=b; cmd_len=cmd_len+1;
                if (cmd_len==6) begin cmd_len=0; command(); end
            end
        end
    endtask
    always @(posedge sclk) if (!cs_n) begin
        in_shift={in_shift[6:0],mosi};
        in_bits=in_bits+1;
        if (in_bits==8) begin in_bits=0; receive(in_shift); end
    end
    always @(negedge sclk) if (!cs_n) begin
        out_bits=out_bits+1;
        if (out_bits==8) begin
            out_bits=0;
            if (reading && wr-rd<600) begin
                read_block=read_block+1;
                queue_block(read_block);
            end
            if (rd<wr) begin out_shift=out[rd%8192]; rd=rd+1; end
            else out_shift=8'hff;
        end else out_shift={out_shift[6:0],1'b1};
    end
    always @(posedge cs_n) begin in_bits=0; out_bits=0; out_shift=8'hff; cmd_len=0; end
endmodule
