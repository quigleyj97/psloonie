// The console, with models of its memory, disc transport and memory card. Only
// for Verilator, as Icarus would take too long.
//   +rom=FILE         512 KiB, at BFC00000h
//   +steps=N          fail after N CPU steps
//   +latency=N        answer the memory after 1 to N clocks, at random. By
//                     default, model the timing of the SDRAM controller.
//   +disc=FILE        raw MODE2/2352 image, from 00:02:00
//   +disc_latency=N   clocks before each sector
//   +card=FILE        raw 128 KiB memory card image, written back at the end
//   +card_latency=N   clocks before each block
//   +buttons=N        the pad, low while pressed
//   +dump=FILE        write the 4 MiB of memory here at the end
//
// The run passes when the CPU gets to the BIOS shell's entry, 30000h, after it
// wrote 07h to POST. That is where the BIOS goes, and the programs of
// test_psx.py. They write EEh to POST for an unexpected exception.
module psx_tb;
    localparam int ROM_BYTES=524288, CARD_BYTES=131072, SECTOR_BYTES=2352, SECTOR_WORDS=585;
    localparam bit [17:0] BIOS_LINE=18'h38000;

    bit clk=0, reset=1;
    longint t=0;

    bit accept=0, early=0, done=0;
    bit [127:0] reply;
    wire req;
    wire [17:0] line;
    wire [15:0] mask;
    wire [127:0] payload;
    wire [1:0] word;
    wire [18:0] display;
    wire [6:0] video_mode;
    wire blank, step, overrun;
    wire signed [15:0] audio_l, audio_r;
    wire [7:0] post;
    wire [31:0] pc;
    bit [15:0] buttons;

    bit disc_present=0, sector_write=0, sector_done=0;
    bit [9:0] sector_index;
    bit [31:0] sector_word;
    wire sector_req;
    wire [23:0] sector_msf;

    bit mc_present=0, mc_we=0, mc_done=0;
    bit [8:0] mc_index;
    bit [7:0] mc_wd;
    wire mc_request, mc_write;
    wire [7:0] mc_block, mc_rd;

    psx dut(.clk(clk),.reset(reset),.buttons(buttons),
        .req(req),.line(line),.mask(mask),.payload(payload),.word(word),
        .accept(accept),.early(early),.done(done),.reply(reply),
        .display(display),.video_mode(video_mode),.blank(blank),.field(),
        .audio_l(audio_l),.audio_r(audio_r),
        .disc_present(disc_present),.filter_xa(),.sector_req(sector_req),.sector_msf(sector_msf),
        .sector_index(sector_index),.sector_word(sector_word),.sector_write(sector_write),
        .sector_done(sector_done),
        .mc_present(mc_present),.mc_request(mc_request),.mc_write(mc_write),.mc_block(mc_block),
        .mc_index(mc_index),.mc_we(mc_we),.mc_wd(mc_wd),.mc_rd(mc_rd),.mc_done(mc_done),
        .mc_failed(1'b0),
        .post(post),.step(step),.pc(pc),.overrun(overrun));

    function automatic int open(input string path, input string mode);
        open=$fopen(path,mode);
        if (open==0) $fatal(1,"Cannot open %s",path);
    endfunction

    // The memory. A read's words arrive two at a time with early, then one per
    // clock until done. Junk stands in for the rest.
    typedef struct {
        longint column;
        bit [1:0] first;
        bit [127:0] data;
    } read_t;
    bit [127:0] memory[0:262143];
    read_t under_way[$];
    int latency=0, reads=0, writes=0;

    // The SDRAM controller's state. subcores/sdram has the real one.
    typedef enum {READ, WRITE, SCAN} kind_t;
    int row[0:3]='{-1,-1,-1,-1};
    longint bank_ready[0:3]='{0,0,0,0};
    longint last_column=0, free=0, refresh=238;
    kind_t last=READ;
    // Scanout fetches each VRAM row for two screen lines of 1120 clocks.
    longint scan=0;
    int y=524, bursts=0, quota=3, missed_lines=0;
    bit [17:0] scan_line;

    function automatic longint later(input longint a, input longint b);
        later=a>b ? a : b;
    endfunction

    // When the read or write command of a request taken now leaves.
    function automatic longint issue(input bit [17:0] at, input kind_t kind);
        bit [1:0] bank={at[17],at[7]};
        int target=32'({at[15:8],at[16],at[6]});
        int gap=last==WRITE ? 3 : kind==WRITE ? 5 : last==READ && kind==READ ? 4 : 3;
        longint column=later(t+2,last_column+gap);
        if (row[bank]!=target) begin
            column=later(later(t+2,bank_ready[bank])+(row[bank]<0 ? 1 : 2),last_column+gap);
            row[bank]=target;
        end
        bank_ready[bank]=column+(kind==WRITE ? 4 : 3);
        last_column=column; last=kind; free=column-1;
        return column;
    endfunction

    task automatic take_scheduled(output bit taken, output longint column);
        taken=0; column=0;
        if (t==scan) begin
            scan+=1120;
            y=y==524 ? 0 : y+1;
            if (bursts!=0) missed_lines++;
            if (y<480 && !y[0] && !blank) begin
                scan_line={2'b10,display[18:3]+16'((video_mode[5] && video_mode[2] ? y : y/2)*128)};
                bursts=81;
            end
        end
        if (t<free) return;
        if (t>=refresh) begin
            free=later(t+1,last_column+4)+5;
            row='{-1,-1,-1,-1};
            refresh=t+241;
        end else if (bursts!=0 && (!req || quota!=0)) begin
            void'(issue(scan_line,SCAN));
            scan_line[6:0]+=1;
            bursts--;
            if (quota!=0) quota--;
        end else if (req) begin
            quota=3;
            column=issue(line,mask!=0 ? WRITE : READ);
            taken=1;
        end
    endtask

    task automatic take_random(output bit taken, output longint column);
        int delay;
        taken=t>=free && req; column=0;
        if (taken) begin
            delay=$urandom_range(latency,1);
            free=t+longint'(delay);
            column=later(t+longint'(delay<2 ? 2 : delay),last_column+4);
            if (mask==0) last_column=column;
        end
    endtask

    task automatic clock_memory;
        longint column;
        int age;
        read_t r;
        if (latency!=0) take_random(accept,column); else take_scheduled(accept,column);
        if (accept && mask==0) begin
            reads++;
            r.column=column; r.first=word; r.data=memory[line];
            under_way.push_back(r);
        end else if (accept) begin
            if (line>=BIOS_LINE) $fatal(1,"Write to the BIOS");
            writes++;
            for (int i=0;i<16;i++) if (mask[i]) memory[line][8*i+:8]=payload[8*i+:8];
        end
        early=0; done=0;
        if (under_way.size()!=0 && t>=under_way[0].column+2) begin
            r=under_way[0];
            age=int'(t-r.column);
            for (int i=0;i<4;i++)
                reply[32*2'(int'(r.first)+i)+:32]=age>=5 || (age>=3 && i<age-1) ?
                    r.data[32*2'(int'(r.first)+i)+:32] : 32'hbad0bad0+i;
            early=age==3; done=age==5;
            if (done) void'(under_way.pop_front());
        end
    endtask

    // The disc.
    int disc=0, disc_latency=0, disc_waited=0, sector_at=0;
    byte unsigned sector[0:4*SECTOR_WORDS-1];

    function automatic int bcd(input bit [7:0] value);
        bcd=int'(value[7:4])*10+int'(value[3:0]);
    endfunction

    task automatic load_sector;
        int number=(bcd(sector_msf[23:16])*60+bcd(sector_msf[15:8]))*75+bcd(sector_msf[7:0])-150;
        // Software reads ahead, so there are sectors past the end.
        foreach (sector[i]) sector[i]=0;
        if (number>=0 && $fseek(disc,number*SECTOR_BYTES+12,0)==0) void'($fread(sector,disc));
    endtask

    task automatic clock_disc;
        sector_write=0; sector_done=0;
        if (!sector_req) disc_waited=0;
        else if (disc_waited<disc_latency) disc_waited++;
        else begin
            if (sector_at==0) load_sector;
            for (int i=0;i<4;i++) sector_word[8*i+:8]=sector[4*sector_at+i];
            sector_index=10'(sector_at);
            sector_write=1;
            sector_done=sector_at==SECTOR_WORDS-1;
            sector_at=sector_done ? 0 : sector_at+1;
        end
    endtask

    // The memory card. It takes 35 clocks for each byte, like a microSD card.
    byte unsigned card[0:CARD_BYTES-1];
    int card_latency=20000, card_waited=0, card_at=0;

    task automatic clock_card;
        mc_we=0; mc_done=0;
        if (!mc_request) begin card_waited=0; card_at=0; return; end
        card_waited++;
        if (card_waited<card_latency) return;
        mc_index=9'(card_at);
        if ((card_waited-card_latency)%35!=34) return;
        if (card_at==512) mc_done=1;
        else begin
            if (mc_write) card[int'(mc_block)*512+card_at]=mc_rd;
            else begin mc_wd=card[int'(mc_block)*512+card_at]; mc_we=1; end
            card_at++;
        end
    endtask

    byte unsigned rom[0:ROM_BYTES-1];
    string rom_path, disc_path, card_path, dump_path;
    task automatic load;
        int file;
        if (!$value$plusargs("rom=%s",rom_path)) $fatal(1,"No ROM");
        file=open(rom_path,"rb");
        if ($fread(rom,file)!=ROM_BYTES) $fatal(1,"The ROM is not 512 KiB");
        $fclose(file);
        foreach (rom[i]) memory[BIOS_LINE+18'(i/16)][8*(i%16)+:8]=rom[i];
        if ($value$plusargs("disc=%s",disc_path)) begin
            disc=open(disc_path,"rb");
            disc_present=1;
        end
        if ($value$plusargs("card=%s",card_path)) begin
            file=open(card_path,"rb");
            if ($fread(card,file)!=CARD_BYTES) $fatal(1,"The memory card is not 128 KiB");
            $fclose(file);
            mc_present=1;
        end
    endtask

    task automatic save;
        int file;
        if (mc_present) begin
            file=open(card_path,"wb");
            foreach (card[i]) $fwrite(file,"%c",card[i]);
            $fclose(file);
        end
        if ($value$plusargs("dump=%s",dump_path)) begin
            file=open(dump_path,"wb");
            foreach (memory[i]) for (int j=0;j<4;j++) $fwrite(file,"%u",memory[i][32*j+:32]);
            $fclose(file);
        end
    endtask

    int limit=3000000, steps=0, loudest_l=0, loudest_r=0;
    bit seen_7=0, passed=0;
    bit [7:0] last_post=0;
    longint drained=0;

    function automatic int louder(input int loudest, input bit signed [15:0] sample);
        int size=sample<0 ? -int'(sample) : int'(sample);
        louder=size>loudest ? size : loudest;
    endfunction

    task automatic watch;
        if (overrun) $fatal(1,"The SPU missed a deadline");
        loudest_l=louder(loudest_l,audio_l);
        loudest_r=louder(loudest_r,audio_r);
        if (post!=last_post) begin
            last_post=post;
            $display("%0d POST %02x",steps,post);
            if (post==8'hee) $fatal(1,"Unexpected exception");
            if (post==7) seen_7=1;
        end
        if (step && !passed) begin
            if (pc==32'h30000 && seen_7) begin
                passed=1;
                // The last stores may still be in the write combiner.
                drained=t+1000;
            end else begin
                steps++;
                if (steps==limit) $fatal(1,"Not done after %0d steps, at %08x",steps,pc);
            end
        end
    endtask

    int number;
    initial begin
        load;
        buttons=$value$plusargs("buttons=%d",number) ? 16'(number) : 16'hffff;
        void'($value$plusargs("steps=%d",limit));
        void'($value$plusargs("latency=%d",latency));
        void'($value$plusargs("disc_latency=%d",disc_latency));
        void'($value$plusargs("card_latency=%d",card_latency));

        while (!passed || t<drained) begin
            clk=0; reset=t<4;
            clock_card; clock_disc;
            // The memory may see a request in the clock it is made, and the
            // CPU may step in the clock it is answered.
            #1 clock_memory;
            #1 if (!reset) watch;
            #1 clk=1;
            #1 t++;
        end
        if (missed_lines!=0) $fatal(1,"Scanout missed %0d lines",missed_lines);
        $display("PASS steps=%0d clocks=%0d reads=%0d writes=%0d",steps,t,reads,writes);
        $display("audio left=%0d right=%0d",loudest_l,loudest_r);
        $display("screen display=%05x mode=%02x blank=%0d",display,video_mode,blank);
        save;
        $finish;
    end
endmodule
