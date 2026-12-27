// Drives the SPU from a stimulus file and logs each sample tick, for test_spu.py
// to compare with spu_model.py.
//
//   ram.hex    Sound RAM: 32768 lines of 128 bits
//   stim.txt   "tick kind address data", in order, with any number for tick 0:
//                W  16-bit register write     D  32-bit register write
//                R  register read             S  32-bit write to sound RAM
//                L  16-bit register write in the clock of the sample tick
//                C  32-bit write to sound RAM while the reverb unit runs
//   cd.txt     "left right" of CD audio for each tick
//   out.txt    "left right envx ended", with the envx of voice tick % 24
module spu_tb;
    integer ticks, period, busy, latency, restart;

    reg clk = 0, reset = 1, sample_tick = 0;
    always #5 clk = !clk;

    reg access_en = 0, store = 0;
    reg [9:0] addr;
    reg [3:0] be, store_be;
    reg [31:0] wd, store_data;
    reg [15:0] store_addr;
    reg [4:0] envx_voice = 0;
    wire [15:0] envx;
    wire [23:0] ended;
    wire mem_req, overrun;
    wire [14:0] mem_line;
    reg mem_done = 0;
    reg [127:0] mem_reply, ram [0:32767];
    reg signed [15:0] cd_l = 0, cd_r = 0;
    wire signed [15:0] audio_l, audio_r;

    spu dut (
        .clk(clk), .reset(reset), .sample_tick(sample_tick),
        .access_en(access_en), .be(be), .addr(addr), .wd(wd),
        .envx_voice(envx_voice), .envx(envx), .ended(ended),
        .store(store), .store_addr(store_addr), .store_be(store_be), .store_data(store_data),
        .mem_req(mem_req), .mem_line(mem_line), .mem_done(mem_done), .mem_reply(mem_reply),
        .cd_l(cd_l), .cd_r(cd_r), .audio_l(audio_l), .audio_r(audio_r), .overrun(overrun)
    );

    // Sound RAM answers one read at a time, 3 to 34 clocks later by default.
    integer seed = 1, delay = -1;
    always @(posedge clk) begin
        mem_done <= 0;
        mem_reply <= 128'hx;
        if (reset) delay <= -1;
        else if (mem_req && !mem_done && delay < 0) delay <= latency + $unsigned($random(seed)) % 32;
        else if (delay > 0) delay <= delay - 1;
        else if (delay == 0) begin
            mem_done <= 1;
            mem_reply <= ram[mem_line];
            delay <= -1;
        end
    end

    task register(input [9:0] a, input [31:0] value, input [3:0] lanes);
        begin
            access_en = 1; addr = a; be = lanes; wd = value;
            @(negedge clk);
            access_en = 0; addr = 'x; be = 'x; wd = 'x;
        end
    endtask

    task put(input [15:0] a, input [31:0] value, input [3:0] lanes);
        begin
            store = 1; store_addr = a; store_data = value; store_be = lanes;
            @(negedge clk);
            store = 0; store_addr = 'x; store_data = 'x; store_be = 'x;
        end
    endtask

    integer stim, cd, out, n, tick, used, i;
    integer next_tick;
    reg [7:0] kind;
    reg [31:0] a, value;
    task next;
        begin
            n = $fscanf(stim, "%d %c %h %h", next_tick, kind, a, value);
            if (n != 4) next_tick = -1;
        end
    endtask

    task start;
        begin
            stim = $fopen("stim.txt", "r");
            cd = $fopen("cd.txt", "r");
            out = $fopen("out.txt", "w");
            reset = 1;
            repeat (4) @(negedge clk);
            reset = 0;
            // The reverb unit's copy, a halfword at a time.
            for (i = 0; i < 32768; i = i + 1)
                put(i * 2, {2{ram[28672 + i / 8][(i % 8) * 16 +: 16]}}, i % 2 ? 4'hc : 4'h3);
            next;
        end
    endtask

    task run(input integer count);
        begin
            for (tick = 0; tick < count; tick = tick + 1) begin
                n = $fscanf(cd, "%d %d", cd_l, cd_r);
                envx_voice = tick % 24;
                used = 0;
                while (next_tick == tick && kind != "L" && kind != "C") begin
                    case (kind)
                        "W": register(a, {2{value[15:0]}}, a[1] ? 4'hc : 4'h3);
                        "D": register(a, value, 4'hf);
                        "R": register(a, value, 4'h0);
                        "S": put(a, value, 4'hf);
                        default: $fatal(1, "bad stimulus %c", kind);
                    endcase
                    used = used + 1;
                    next;
                end
                if (tick > 0 && used > period - busy - 2) $fatal(1, "too many writes for tick %0d", tick);
                repeat (period - busy - 2 - used) @(negedge clk);
                // Registers take writes a clock after the bus.
                if (next_tick == tick && kind == "L") begin
                    register(a, {2{value[15:0]}}, a[1] ? 4'hc : 4'h3);
                    next;
                end else @(negedge clk);
                sample_tick = 1;
                @(negedge clk);
                sample_tick = 0;
                used = 0;
                if (next_tick == tick && kind == "C") begin
                    // The voices take 24 * 15 clocks.
                    repeat (380) @(negedge clk);
                    used = 380;
                    while (next_tick == tick && kind == "C") begin
                        put(a, value, 4'hf);
                        used = used + 1;
                        if ($random(seed) % 4 == 0) begin
                            @(negedge clk);
                            used = used + 1;
                        end
                        next;
                    end
                end
                repeat (busy - used) @(negedge clk);
                $fwrite(out, "%0d %0d %h %h\n", audio_l, audio_r, envx, ended);
            end
        end
    endtask

    initial begin
        if (!$value$plusargs("ticks=%d", ticks)) ticks = 100;
        if (!$value$plusargs("period=%d", period)) period = 768;
        if (!$value$plusargs("busy=%d", busy)) busy = 700;
        if (!$value$plusargs("latency=%d", latency)) latency = 3;
        // Play some ticks, then reset and start over.
        if (!$value$plusargs("restart=%d", restart)) restart = 0;
        $readmemh("ram.hex", ram);
        if (restart > 0) begin
            start;
            run(restart);
        end
        start;
        run(ticks);
        $fwrite(out, "overrun %b\n", overrun);
        $fclose(out);
        $finish;
    end
endmodule
