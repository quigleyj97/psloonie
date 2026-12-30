`timescale 1ns/1ps
// The memory card's blocks on the microSD card: when they mount, reads and
// writes beside disc sectors, and errors. Nothing else on the card may change.
module sd_blocks_tb;
    reg clk=0, reset=1, rx_valid=0, request=0;
    reg [7:0] rx_byte=0;
    reg [23:0] msf=0;
    always #14.286 clk=!clk;
    wire [9:0] sector_index;
    wire [31:0] sector_word;
    wire sector_write, sector_done, waiting, ready, mismatch, sclk, mosi, miso, cs_n;
    wire mc_present, mc_we, mc_done, mc_failed;
    wire [7:0] mc_wd;
    wire [8:0] mc_index;
    reg mc_request=0, mc_write=0;
    reg [7:0] mc_block=0, mc_rd=0;
    // The host says where the images are.
    wire standalone=0, bios_ready=0, bios_start, bios_valid, bios_good, disc_found;
    wire [7:0] bios_byte;
    wire [1:0] problem;
    sd_disc dut(.*);
    sd_model #(512) card(sclk,cs_n,mosi,miso);

    // The memory card's image is at block 100 and the disc's at block 400,
    // where the model's pattern stands in for data.
    localparam start=100, disc=400;
    reg [7:0] want[0:131071];
    reg [7:0] buffer[0:511];
    integer i, k, n, written, reads;
    always @(posedge clk) begin
        mc_rd<=buffer[mc_index];
        if (mc_we) begin
            if (!mc_request || mc_write) $fatal(1,"Data outside a read");
            buffer[mc_index]<=mc_wd; written=written+1;
        end
    end

    integer words=0, sectors=0;
    always @(posedge clk) begin
        if (sector_write) begin
            for (integer j=0;j<4;j=j+1)
                if (sector_word[8*j+:8]!==card.peek(disc*512+12+msf[3:0]*2352+sector_index*4+j)) $fatal(1,"Sector data");
            words=words+1;
        end
        if (sector_done) begin
            if (words!=585) $fatal(1,"%0d sector words",words);
            words=0; sectors=sectors+1; request<=0;
        end
    end

    task byte_in(input [7:0] b);
        begin rx_byte=b; rx_valid=1; @(negedge clk); rx_valid=0; @(negedge clk); end
    endtask
    task mount(input [31:0] block, input expected);
        begin
            reset=1; repeat(4) @(negedge clk); reset=0;
            byte_in("P"); byte_in("S"); byte_in("S"); byte_in("M");
            for (k=0;k<4;k=k+1) byte_in(disc>>(8*k));
            for (k=0;k<4;k=k+1) byte_in(block>>(8*k));
            reads=card.reads;
            while (!ready || card.reads==reads) @(negedge clk);
            repeat(40000) @(negedge clk);
            if (mc_present!==expected) $fatal(1,"Block %0d: present %b",block,mc_present);
        end
    endtask
    task transfer(input [7:0] block, input write, input fails);
        integer t;
        begin
            mc_block=block; mc_write=write; mc_request=1; written=0;
            t=0;
            while (!mc_done && t<3000000) begin @(negedge clk); t=t+1; end
            if (!mc_done) $fatal(1,"Block %0d timed out",block);
            if (mc_failed!==fails) $fatal(1,"Block %0d: failed %b",block,mc_failed);
            mc_request=0; @(negedge clk);
        end
    endtask
    task read(input [7:0] block);
        begin
            for (i=0;i<512;i=i+1) buffer[i]=8'hxx;
            transfer(block,0,0);
            if (written!=512) $fatal(1,"Block %0d has %0d bytes",block,written);
            for (i=0;i<512;i=i+1) if (buffer[i]!==want[block*512+i]) $fatal(1,"Block %0d byte %0d",block,i);
        end
    endtask
    task write(input [7:0] block, input fails);
        begin
            for (i=0;i<512;i=i+1) begin
                buffer[i]=$urandom;
                if (!fails) want[block*512+i]=buffer[i];
            end
            transfer(block,1,fails);
        end
    endtask
    task compare;
        for (k=0;k<512*512;k=k+1)
            if (card.peek(k)!==(k>=start*512 && k<(start+256)*512 ? want[k-start*512] : card.pattern(k)))
                $fatal(1,"Card byte %0d (block %0d) is wrong",k,k/512);
    endtask

    initial begin
        for (k=0;k<131072;k=k+1) want[k]=k<128 ? 0 : $urandom;
        want[0]="M"; want[1]="C"; want[127]=8'h0e;
        for (k=0;k<131072;k=k+1) card.mem[start*512+k]=want[k];
        for (k=start;k<start+256;k=k+1) card.written[k]=1;
        repeat(4) @(negedge clk);

        // Only the first block of a formatted card mounts.
        mount(start+1,0);
        mc_request=1; repeat(100000) @(negedge clk); mc_request=0;
        if (card.commands>12 || mc_done) $fatal(1,"Request served without a memory card");
        card.mem[start*512+127]=8'h0f; mount(start,0); card.mem[start*512+127]=8'h0e;
        card.mem[start*512+64]=8'h01; mount(start,0); card.mem[start*512+64]=8'h00;
        mount(start,1);

        read(0); read(255);
        write(255,0); write(3,0); read(255);
        compare;

        // A slow card, with a sector asked for before, during and with a block.
        card.busy=6000; card.seek=300; msf=24'h000203;
        request=1; repeat(20000) @(negedge clk);
        write(17,0); if (sectors!=1) $fatal(1,"Sector did not go first");
        request=1; read(17); if (sectors!=2) $fatal(1,"Sector did not go first");
        mc_block=18; mc_write=1; mc_request=1;
        repeat(20000) @(negedge clk); msf=24'h000201; request=1;
        for (i=0;i<512;i=i+1) want[18*512+i]=buffer[i];
        transfer(18,1,0);
        while (request) @(negedge clk);
        read(18);
        card.busy=3; card.seek=1;

        // One refusal is retried. Eight are an error, and leave the card alone.
        card.refuse=1; write(200,0);
        card.refuse=8; write(201,1);
        if (card.refuse) $fatal(1,"Gave up early");
        read(201);
        // Nothing answers for a while, as if the card were pulled out.
        card.deaf=8; transfer(5,0,1);
        read(5);
        compare;

        // A card that counts bytes.
        card.sdhc=0; mount(start,1);
        write(130,0); read(130); read(129);
        compare;
        if (mismatch!==0) $fatal(1,"Mismatch without a sector");
        $display("Passed: %0d sectors, %0d blocks stored",sectors,card.stored);
        $finish;
    end
    initial #400000000 $fatal(1,"Timeout");
endmodule
