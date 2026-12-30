`timescale 1ps/1ps
// The whole board: the host's serial port, SDRAM, microSD card and buttons
// around the FPGA. Only for Verilator.
//   +letters=XXXX  what to send before the BIOS: see loader.vhdl. Without them
//                  the host stays quiet, and the board boots from +image
//   +image=FILE    the whole microSD card, and +saves=N the memory card's block
//   +rom=FILE      its first 8 KiB, which must match the last_line generic
//   +crc=N         their CRC-32
//   +disc=FILE     raw MODE2/2352 image, from 00:02:00
//   +card=FILE     raw 128 KiB memory card image, written back at the end
//   +keys=N        the board's buttons from FIRE1 on, high while pressed
//   +picture=FILE  the packets from the board after the program ends
//   +screen=FILE   one frame of the screen, as R, G and B of every eighth pixel
//
// The program ends at 30000h, like those of test_psx.py. RESULTS and the
// packets then tell what it saw.
module ulx3s_tb;
    localparam int ROM_BYTES=8192, SECTOR=2352, CARD_BYTES=131072;
    localparam int DISC_BLOCK=8, SD_BLOCKS=1024;
    localparam int RESULTS='h10000, RESULT_WORDS=64;

    bit clk_25mhz=0;
    always #20000 clk_25mhz=!clk_25mhz;

    bit [6:0] btn=7'h01;
    bit ftdi_txd=1;
    wire [7:0] led;
    wire ftdi_rxd,wifi_en,wifi_gpio0,sd_clk,sd_cmd,sd_d0,sd_d3;
    wire [3:0] gpdi_dp,audio_l,audio_r;
    wire usb_fpga_bd_dp,usb_fpga_bd_dn,usb_fpga_pu_dp,usb_fpga_pu_dn;
    wire sdram_clk,sdram_cke,sdram_csn,sdram_rasn,sdram_casn,sdram_wen;
    wire [12:0] sdram_a;
    wire [1:0] sdram_ba,sdram_dqm;
    wire [15:0] sdram_d;
    ulx3s_top dut(.*);
    pulldown(usb_fpga_bd_dp);
    pulldown(usb_fpga_bd_dn);

    // The pins of the FPGA take about this long, and the chip 5.4 ns to answer.
    // Its last halfword stays for 2.7 ns.
    localparam PIN_DELAY=3000, DATA_DELAY=4000, ACCESS=5400, HOLD=2700;
    wire chip_clk,oe;
    wire [2:0] pins;
    wire [12:0] a;
    wire [1:0] ba,dqm;
    wire [15:0] written,chip_dq;
    bit [15:0] from_chip;
    assign #PIN_DELAY chip_clk=sdram_clk;
    assign #DATA_DELAY pins={sdram_rasn,sdram_casn,sdram_wen};
    assign #DATA_DELAY a=sdram_a;
    assign #DATA_DELAY ba=sdram_ba;
    assign #DATA_DELAY dqm=sdram_dqm;
    assign #DATA_DELAY oe=dut.ram_oe;
    assign #DATA_DELAY written=sdram_d;
    always @(posedge chip_clk) begin
        #HOLD from_chip=16'hdead;
        #(ACCESS-HOLD) from_chip=chip_dq;
    end
    assign sdram_d=dut.ram_oe ? 'z : from_chip;
    sdram_chip chip(.clk(chip_clk),.reset(dut.mem_reset),.initialized(dut.initialized),.corrupt(1'b0),
        .pins(pins),.a(a),.ba(ba),.dqm(dqm),.oe(oe),.dq_in(written),.dq(chip_dq));

    function automatic bit [15:0] half(input int address);
        bit [17:0] line=address[21:4];
        half=chip.cells[{line[17],line[7],line[15:8],line[16],line[6],line[5:0],address[3:1]}];
    endfunction

    sd_model #(SD_BLOCKS) card(sd_clk,sd_d3,sd_cmd,sd_d0);

    function automatic int open(input string path, input string mode);
        open=$fopen(path,mode);
        if (open==0) $fatal(1,"Cannot open %s",path);
    endfunction

    // The host
    realtime bit_time=1000000;
    task automatic send(input byte unsigned value);
        ftdi_txd=0; #(bit_time);
        for (int i=0;i<8;i++) begin ftdi_txd=value[i]; #(bit_time); end
        ftdi_txd=1; #(bit_time);
    endtask
    task automatic send4(input bit [31:0] word);
        for (int i=0;i<4;i++) send(word[8*i+:8]);
    endtask

    byte unsigned packet[0:79];
    int packets=0;
    event received;
    bit listen=0;
    initial begin
        wait(listen);
        forever begin
            // Every packet begins with "PCD".
            for (int i=0;i<80;i++) begin
                byte unsigned value;
                @(negedge ftdi_rxd); #(bit_time*1.5);
                for (int b=0;b<8;b++) begin value[b]=ftdi_rxd; if (b<7) #(bit_time); end
                #(bit_time);
                if (!ftdi_rxd) $fatal(1,"No stop bit from the board");
                packet[i]=value;
                if (i<3 && value!=(i==0 ? "P" : i==1 ? "C" : "D")) $fatal(1,"Byte %0d of a packet is %02x",i,value);
            end
            packets++;
            ->received;
        end
    end

    function automatic bit [31:0] crc_byte(input bit [31:0] crc, input byte unsigned value);
        crc_byte=crc^32'(value);
        for (int i=0;i<8;i++) crc_byte=(crc_byte>>1)^(crc_byte[0] ? 32'hedb88320 : 0);
    endfunction
    function automatic int bcd(input byte unsigned value);
        bcd=int'(value[7:4])*10+int'(value[3:0]);
    endfunction
    int disc=0,served=0;
    byte unsigned sector[0:SECTOR-1];
    task automatic serve;
        bit [31:0] crc='1;
        int number=(bcd(packet[6])*60+bcd(packet[5]))*75+bcd(packet[4])-150;
        foreach (sector[i]) sector[i]=0;
        if (number>=0 && $fseek(disc,number*SECTOR,0)==0) void'($fread(sector,disc));
        for (int i=12;i<SECTOR;i++) begin crc=crc_byte(crc,sector[i]); send(sector[i]); end
        send4(~crc);
        served++;
    endtask

    // chip_clk must lead mem_clk by two periods of the VCO.
    realtime chip_edge=0,lead;
    always @(posedge dut.chip_clk) chip_edge=$realtime;
    always @(posedge dut.mem_clk) begin
        lead=$realtime-chip_edge;
        if (dut.locked && (lead<3100 || lead>3250)) $fatal(1,"chip_clk leads by %0t",lead);
    end

    always @(dut.post) if (!dut.console_reset) begin
        $display("POST %02x",dut.post);
        if (dut.post==8'hee) $fatal(1,"Unexpected exception");
    end
    always @(posedge dut.late) $fatal(1,"Missed a deadline");

    byte unsigned screen[0:480*80*3-1];
    always @(negedge dut.pixel_clk) if (dut.v<480 && dut.h<640 && dut.h[2:0]==4)
        for (int i=0;i<3;i++)
            screen[(int'(dut.v)*80+int'(dut.h[9:3]))*3+i]=dut.active ? dut.rgb24[8*(2-i)+:8] : 8'h00;

    string screen_path,letters,rom_path,disc_path,card_path,picture_path,image_path;
    int card_block=100;
    bit hosted;
    byte unsigned rom[0:ROM_BYTES-1];
    byte unsigned image[0:200*512-1];
    byte unsigned saves[0:CARD_BYTES-1];
    bit [31:0] crc;
    int file,number,size;
    longint sum_l=0,sum_r=0;
    initial begin
        hosted=$value$plusargs("letters=%s",letters)!=0;
        if (hosted) begin
            if (!$value$plusargs("rom=%s",rom_path) || !$value$plusargs("crc=%d",crc)) $fatal(1,"Nothing to send");
            file=open(rom_path,"rb");
            if ($fread(rom,file)!=ROM_BYTES) $fatal(1,"The ROM is not 8 KiB");
        end else begin
            if (!$value$plusargs("image=%s",image_path) || !$value$plusargs("saves=%d",card_block))
                $fatal(1,"Nothing to boot from");
            file=open(image_path,"rb");
            size=$fread(card.mem,file);
            for (int i=0;i<size/512;i++) card.written[i]=1;
        end
        if ($value$plusargs("keys=%d",number)) btn[6:1]=6'(number);
        if ($value$plusargs("disc=%s",disc_path)) begin
            disc=open(disc_path,"rb");
            size=$fread(image,disc);
            if (DISC_BLOCK*512+size>card_block*512) $fatal(1,"The disc is too large");
            for (int i=0;i<size;i++) begin
                card.mem[DISC_BLOCK*512+i]=image[i]; card.written[DISC_BLOCK+i/512]=1;
            end
        end
        if ($value$plusargs("card=%s",card_path)) begin
            file=open(card_path,"rb");
            if ($fread(saves,file)!=CARD_BYTES) $fatal(1,"The memory card is not 128 KiB");
            $fclose(file);
            foreach (saves[i]) begin card.mem[card_block*512+i]=saves[i]; card.written[card_block+i/512]=1; end
        end

        wait(led[5]);
        if (led!=8'h20) $fatal(1,"LEDs %02x when the SDRAM is ready",led);
        if (wifi_en || !wifi_gpio0) $fatal(1,"The ESP32 is not held in reset");
        #1000000;
        if (hosted) begin
            for (int i=0;i<4;i++) send(letters[i]);
            foreach (rom[i]) send(rom[i]);
            send4(crc);
            #1000000 if (!led[7]) $fatal(1,"LEDs %02x after the BIOS",led);
        end else begin
            wait(led[7] || led[6]) if (led[6]) $fatal(1,"LEDs %02x after the card",led);
        end
        if (!hosted || letters=="PSCF" || letters=="PSCS") bit_time=1000000.0/3;
        // Join in between two packets.
        if (letters!="PSX!") begin
            @(dut.link.packet_index); wait(dut.link.packet_index==0); wait(dut.link.tx_bits==0);
            listen=1;
        end

        fork
            if (letters=="PSCS") begin
                do @received; while (!packet[3][2]);
                send4("MSSP"); send4(DISC_BLOCK); send4(card_block);
            end else if (hosted && letters!="PSX!") begin
                number=0;
                forever begin
                    @received;
                    if (packet[7][0] && packet[3]!=8'(number)) begin number=int'(packet[3]); serve; end
                end
            end
        join_none

        wait(led[6]);
        // The DACs, for a while.
        repeat(20000) begin @(negedge dut.clk); sum_l+=longint'(audio_l); sum_r+=longint'(audio_r); end
        $display("audio left=%0d right=%0d",sum_l/200,sum_r/200);
        // A frame to show all of the picture, and one to sample it.
        repeat(2) begin wait(dut.v==0); wait(dut.v==499); end
        $display("leds %02x",led);
        void'($value$plusargs("screen=%s",screen_path));
        file=open(screen_path,"wb");
        foreach (screen[i]) $fwrite(file,"%c",screen[i]);
        $fclose(file);
        if (letters!="PSX!") begin
            void'($value$plusargs("picture=%s",picture_path));
            file=open(picture_path,"wb");
            @received;
            repeat(40) begin @received; foreach (packet[i]) $fwrite(file,"%c",packet[i]); end
            $fclose(file);
        end else if (!ftdi_rxd) $fatal(1,"Packets without a disc");
        $display("served %0d",served);
        for (int i=0;i<RESULT_WORDS;i++) $display("result %0d %04x%04x",i,half(RESULTS+4*i+2),half(RESULTS+4*i));
        if (card_path!="") begin
            foreach (saves[i]) saves[i]=card.mem[card_block*512+i];
            file=open(card_path,"wb");
            foreach (saves[i]) $fwrite(file,"%c",saves[i]);
            $fclose(file);
        end

        // PWR starts over, and asks for the BIOS again or finds it on the card.
        btn[0]=0; #1000000 if (led[7]) $fatal(1,"PWR does nothing");
        btn[0]=1;
        wait(led[5]) if (led!=8'h20) $fatal(1,"LEDs %02x after PWR",led);
        if (!hosted) begin wait(led[7] || led[6]) if (led[6]) $fatal(1,"LEDs %02x after PWR and the card",led); end
        $display("PASS");
        $finish;
    end
    initial #800000000000 $fatal(1,"Timeout, POST %02x, LEDs %02x, PC %08x",dut.post,led,dut.pc);
endmodule
