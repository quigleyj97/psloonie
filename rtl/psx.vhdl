library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library mipsy;

-- The console, without its memory, disc transport and screen.
--
-- Memory holds RAM at 0, VRAM at 2 MiB, sound RAM at 3 MiB and the BIOS at
-- 3.5 MiB, in lines of 16 bytes.
entity psx is
    port (
        clk             : in std_logic;
        reset           : in std_logic;

        -- Digital pad in slot 1, low while pressed.
        buttons         : in unsigned(15 downto 0);

        -- The memory. A request holds until accept, which also ends a write. A
        -- read ends with done, in the order of the requests. It sends word
        -- first: see line_cache.vhdl for early.
        req             : out std_logic;
        line            : out unsigned(17 downto 0);
        mask            : out std_logic_vector(15 downto 0);
        payload         : out unsigned(127 downto 0);
        word            : out unsigned(1 downto 0);
        accept          : in std_logic;
        early           : in std_logic;
        done            : in std_logic;
        reply           : in unsigned(127 downto 0);

        -- What scanout needs to show VRAM: see gpu.vhdl and io.vhdl.
        display         : out unsigned(18 downto 0);
        video_mode      : out unsigned(6 downto 0);
        blank           : out std_logic;
        field           : out std_logic;

        audio_l         : out signed(15 downto 0);
        audio_r         : out signed(15 downto 0);

        -- The disc transport: see cdrom.vhdl.
        disc_present    : in std_logic;
        filter_xa       : out std_logic;
        sector_req      : out std_logic;
        sector_msf      : out unsigned(23 downto 0);
        sector_index    : in unsigned(9 downto 0);
        sector_word     : in unsigned(31 downto 0);
        sector_write    : in std_logic;
        sector_done     : in std_logic;

        -- The block store of the memory card in slot 1: see memcard.vhdl.
        mc_present      : in std_logic;
        mc_request      : out std_logic;
        mc_write        : out std_logic;
        mc_block        : out unsigned(7 downto 0);
        mc_index        : in unsigned(8 downto 0);
        mc_we           : in std_logic;
        mc_wd           : in unsigned(7 downto 0);
        mc_rd           : out unsigned(7 downto 0);
        mc_done         : in std_logic;
        mc_failed       : in std_logic;

        -- For a status display. The CPU advances on step, to fetch from pc.
        post            : out unsigned(7 downto 0);
        step            : out std_logic;
        pc              : out unsigned(31 downto 0);
        overrun         : out std_logic
    );
end entity;

architecture rtl of psx is
    -- Bits of GPUSTAT
    constant stat_dma_request   : natural := 25;
    constant stat_command_ready : natural := 26;
    constant stat_block_ready   : natural := 28;

    signal tick             : std_logic;
    signal sample_tick      : std_logic;
    signal host_wait        : std_logic;
    signal cd_wait          : std_logic;
    signal card_wait        : std_logic;

    -- CPU
    signal cpu_reset        : std_logic;
    signal cpu_hold         : std_logic;
    signal stop_cpu         : std_logic;
    signal init             : std_logic;
    signal insn             : unsigned(31 downto 0);
    signal da               : unsigned(31 downto 0);
    signal dw               : unsigned(31 downto 0);
    signal lanes            : std_logic_vector(3 downto 0);
    signal rd               : std_logic;
    signal cached           : std_logic;
    signal isolated         : std_logic;
    signal load_data        : unsigned(31 downto 0);
    signal irq              : std_logic;

    -- GTE
    signal gte_src          : unsigned(5 downto 0);
    signal gte_result       : unsigned(31 downto 0);
    signal gte_write        : std_logic;
    signal gte_dst          : unsigned(5 downto 0);
    signal gte_operand      : unsigned(31 downto 0);
    signal gte_issue        : std_logic;
    signal gte_command      : unsigned(24 downto 0);
    signal gte_busy         : std_logic;
    signal deferred         : std_logic;
    signal deferred_dst     : unsigned(5 downto 0);
    signal deferred_operand : unsigned(31 downto 0);
    signal gte_land         : std_logic;
    signal gte_overlap      : std_logic;
    signal gte_hold         : std_logic;

    -- The CPU's data access. It ends with complete.
    signal pending          : std_logic;
    signal a                : unsigned(31 downto 0);
    signal w                : unsigned(31 downto 0);
    signal be               : std_logic_vector(3 downto 0);
    signal wr               : std_logic;
    signal complete         : std_logic;
    signal response         : unsigned(31 downto 0);
    signal device_ready     : std_logic;
    signal device_access    : std_logic;
    signal device_write     : std_logic;
    signal port_addr        : unsigned(11 downto 0);

    signal is_ram           : std_logic;
    signal is_rom           : std_logic;
    signal is_io            : std_logic;
    signal is_dma           : std_logic;
    signal is_cd            : std_logic;
    signal is_gp0           : std_logic;
    signal is_gp1           : std_logic;
    signal is_mdec_data     : std_logic;
    signal is_mdec_control  : std_logic;
    signal is_spu           : std_logic;
    signal is_spu_fifo      : std_logic;
    signal is_bcc           : std_logic;
    signal is_memory        : std_logic;

    signal io_access        : std_logic;
    signal dma_access       : std_logic;
    signal cd_access        : std_logic;
    signal spu_access       : std_logic;

    -- Stores and instruction fetches
    signal posted           : std_logic;
    signal queued           : std_logic;
    signal queue_addr       : unsigned(20 downto 0);
    signal queue_data       : unsigned(31 downto 0);
    signal queue_lanes      : std_logic_vector(3 downto 0);
    signal queue_ack        : std_logic;
    signal fetch            : std_logic;
    signal fetch_addr       : unsigned(21 downto 0);
    signal fetch_ack        : std_logic;
    signal ram_written      : std_logic;

    -- The memory port of the CPU and DMA
    signal data_req         : std_logic;
    signal data_addr        : unsigned(21 downto 0);
    signal data_we          : std_logic_vector(3 downto 0);
    signal data_mw          : unsigned(31 downto 0);
    signal data_ack         : std_logic;
    signal bus_req          : std_logic;
    signal bus_ack          : std_logic;
    signal ma               : unsigned(21 downto 0);
    signal we               : std_logic_vector(3 downto 0);
    signal mw               : unsigned(31 downto 0);
    signal mr               : unsigned(31 downto 0);
    signal mr_line          : unsigned(127 downto 0);
    signal mr_valid         : std_logic_vector(3 downto 0);
    signal line_we          : std_logic_vector(15 downto 0);

    signal cpu_req          : std_logic;
    signal cpu_line         : unsigned(17 downto 0);
    signal cpu_mask         : std_logic_vector(15 downto 0);
    signal cpu_payload      : unsigned(127 downto 0);
    signal cpu_taken        : std_logic;
    signal cpu_done         : std_logic;
    signal cpu_word         : unsigned(1 downto 0);
    signal cpu_early        : std_logic;

    -- DMA
    signal dma_busy         : std_logic;
    signal dma_req          : std_logic;
    signal dma_ma           : unsigned(21 downto 0);
    signal dma_we           : std_logic_vector(3 downto 0);
    signal dma_mw           : unsigned(31 downto 0);
    signal dma_ack          : std_logic;
    signal dma_rd           : unsigned(31 downto 0);
    signal dma_irq          : std_logic;
    signal dma_gp_write     : std_logic;
    signal dma_gp_read      : std_logic;
    -- Also goes to the MDEC.
    signal dma_gp_data      : unsigned(31 downto 0);

    -- GPU
    signal gp0_push         : std_logic;
    signal gp0_value        : unsigned(31 downto 0);
    signal gp0_free         : std_logic;
    signal gp0_room         : std_logic;
    signal gp0_valid        : std_logic;
    signal gp0_head         : unsigned(31 downto 0);
    signal gp0_pop          : std_logic;
    signal gp1_write        : std_logic;
    signal gpu_get          : std_logic;
    signal gpu_data         : unsigned(31 downto 0);
    signal gpu_ready        : std_logic;
    signal gpu_valid        : std_logic;
    signal gpu_result       : unsigned(31 downto 0);
    signal gpu_status       : unsigned(31 downto 0);
    signal gpu_stat         : unsigned(31 downto 0);
    signal gpu_irq          : std_logic;
    signal gpu_idle         : std_logic;
    signal odd              : std_logic;

    signal pixel_req        : std_logic;
    signal pixel_ack        : std_logic;
    signal pixel_addr       : unsigned(18 downto 0);
    signal pixel_write      : std_logic;
    signal pixel_lanes      : std_logic_vector(7 downto 0);
    signal pixel_data       : unsigned(127 downto 0);
    signal pixel_line       : unsigned(127 downto 0);
    signal pixel_we         : std_logic_vector(15 downto 0);

    signal vram_req         : std_logic;
    signal vram_line        : unsigned(17 downto 0);
    signal vram_mask        : std_logic_vector(15 downto 0);
    signal vram_payload     : unsigned(127 downto 0);
    signal vram_taken       : std_logic;
    signal vram_done        : std_logic;

    -- CD-ROM
    signal cd_deliver       : std_logic;
    signal cd_irq           : std_logic;
    signal cd_rd            : unsigned(7 downto 0);
    signal cd_data          : unsigned(31 downto 0);
    signal cd_read          : std_logic;
    signal cd_l             : signed(15 downto 0);
    signal cd_r             : signed(15 downto 0);

    -- MDEC
    signal mdec_data_wr     : std_logic;
    signal mdec_data_rd     : std_logic;
    signal mdec_control_wr  : std_logic;
    signal mdec_wd          : unsigned(31 downto 0);
    signal mdec_data        : unsigned(31 downto 0);
    signal mdec_status      : unsigned(31 downto 0);
    signal mdec_free        : unsigned(6 downto 0);
    signal mdec_count       : unsigned(6 downto 0);
    signal mdec_active      : std_logic;
    signal dma_mdec_write   : std_logic;
    signal dma_mdec_read    : std_logic;

    -- SPU
    signal spu_regs_rd      : unsigned(31 downto 0);
    signal spu_rd           : unsigned(31 downto 0);
    signal spu_control      : unsigned(5 downto 0);
    signal spu_stat         : unsigned(15 downto 0);
    signal spu_irq          : std_logic;
    signal envx             : unsigned(15 downto 0);
    signal ended            : std_logic_vector(23 downto 0);
    -- Where the FIFO port and DMA read or write next.
    signal spu_addr         : unsigned(18 downto 0);
    signal spu_next         : std_logic;
    signal spu_ram_access   : std_logic;
    signal voice_req        : std_logic;
    signal voice_line       : unsigned(14 downto 0);
    signal voice_done       : std_logic;

    -- Low speed devices
    signal io_rd            : unsigned(31 downto 0);
    signal card_select      : std_logic;
    signal card_send        : std_logic;
    signal card_tx          : unsigned(7 downto 0);
    signal card_speaks      : std_logic;
    signal card_reply       : unsigned(7 downto 0);
    signal card_answer      : std_logic;
    signal card_hold        : std_logic;
    signal bcc              : unsigned(31 downto 0);
begin
    -- The console's time stops while a disc sector or memory card block is late.
    process(clk)
    begin
        if rising_edge(clk) then
            host_wait <= not reset and (cd_wait or card_wait);
        end if;
    end process;

    clocks : entity work.timebase
        port map (
            clk         => clk,
            reset       => reset,
            host_wait   => host_wait,
            tick        => tick,
            sample_tick => sample_tick
        );

    ---------------------------------------------------------------------------
    -- CPU
    ---------------------------------------------------------------------------

    cpu_reset <= reset or init;
    cpu_hold <= not step and not init;
    stop_cpu <= dma_busy or gte_hold;

    cpu : entity mipsy.mips_core
        generic map (
            BIG_ENDIAN  => false,
            PROFILE     => mipsy.mipsy_pkg.PROFILE_PLAYSTATION
        )
        port map (
            clk                             => clk,
            reset                           => cpu_reset,
            unsigned(instruction_address)   => pc,
            instruction_read_enable         => open,
            instruction_cacheable           => open,
            instruction_data                => std_ulogic_vector(insn),
            instruction_bus_error           => '0',
            instruction_wait                => cpu_hold,
            unsigned(data_address)          => da,
            data_cacheable                  => cached,
            data_isolated                   => isolated,
            data_read_enable                => rd,
            data_byte_enable                => lanes,
            unsigned(data_write_data)       => dw,
            data_read_data                  => std_ulogic_vector(load_data),
            data_bus_error                  => '0',
            data_wait                       => cpu_hold,
            hardware_interrupts             => "00000" & irq,
            unsigned(cop2_read_address)     => gte_src,
            cop2_read_data                  => std_ulogic_vector(gte_result),
            cop2_write_enable               => gte_write,
            unsigned(cop2_write_address)    => gte_dst,
            unsigned(cop2_write_data)       => gte_operand,
            cop2_command_enable             => gte_issue,
            unsigned(cop2_command)          => gte_command,
            cop2_busy                       => gte_busy
        );

    pipeline : entity work.frontend
        port map (
            clk         => clk,
            reset       => reset,
            tick        => tick,
            stop_cpu    => stop_cpu,
            pc          => pc,
            da          => da,
            dw          => dw,
            lanes       => lanes,
            rd          => rd,
            cached      => cached,
            isolated    => isolated,
            init        => init,
            step        => step,
            insn        => insn,
            load_data   => load_data,
            pending     => pending,
            a           => a,
            w           => w,
            be          => be,
            complete    => complete,
            response    => response,
            fetch       => fetch,
            fetch_addr  => fetch_addr,
            fetch_done  => fetch_ack,
            fetch_data  => mr,
            fetch_line  => mr_line,
            fetch_valid => mr_valid,
            fetch_early => cpu_early,
            reply       => reply,
            reply_done  => cpu_done,
            invalidate  => ram_written,
            write_addr  => ma(20 downto 0),
            posted      => posted,
            queue_done  => queue_ack,
            queued      => queued,
            queue_addr  => queue_addr,
            queue_data  => queue_data,
            queue_lanes => queue_lanes
        );

    -- Writes to the GTE are registered, which cuts a long path from the CPU.
    -- They land a clock later, once the GTE is idle. The CPU only has to wait
    -- if the GTE is busy, or if the next instruction may read the register.
    -- A command may start in the clock the write lands.
    process(clk)
    begin
        if rising_edge(clk) then
            if deferred = '0' or gte_busy = '0' then
                deferred_dst <= gte_dst;
                deferred_operand <= gte_operand;
            end if;
            deferred <= not reset and (gte_write or (deferred and gte_busy));
        end if;
    end process;

    gte_land <= deferred and not gte_busy;
    -- 8 to 15 and 24 to 31 hold every register that shows up under another
    -- number (SXYP, IRGB, ORGB and LZCR), so they count as one. gte_src is also
    -- set when nothing is read, which only costs a clock.
    gte_overlap <= '1' when deferred_dst = gte_src
                         or (deferred_dst(5) = '0' and deferred_dst(3) = '1'
                             and gte_src(5) = '0' and gte_src(3) = '1')
                       else '0';
    gte_hold <= deferred and (gte_busy or gte_overlap);

    geometry : entity work.gte
        port map (
            clk             => clk,
            reset           => reset,
            sel             => gte_src,
            result          => gte_result,
            write_enable    => gte_land,
            dst             => deferred_dst,
            wd              => deferred_operand,
            issue           => gte_issue,
            command         => gte_command,
            busy            => gte_busy
        );

    ---------------------------------------------------------------------------
    -- Memory map
    ---------------------------------------------------------------------------

    wr <= or be;
    port_addr <= a(11 downto 2) & "00";

    is_ram <= '1' when a(31 downto 23) = 0 else '0';
    is_rom <= '1' when a(31 downto 19) = 16#3f8# else '0';
    is_io <= '1' when a(31 downto 12) = x"1f801" else '0';
    is_bcc <= '1' when a = x"fffe0130" else '0';
    is_dma <= '1' when is_io = '1' and a(11 downto 7) = 1 else '0';
    is_cd <= '1' when is_io = '1' and port_addr = x"800" else '0';
    is_gp0 <= '1' when is_io = '1' and port_addr = x"810" else '0';
    is_gp1 <= '1' when is_io = '1' and port_addr = x"814" else '0';
    is_mdec_data <= '1' when is_io = '1' and port_addr = x"820" else '0';
    is_mdec_control <= '1' when is_io = '1' and port_addr = x"824" else '0';
    is_spu <= '1' when is_io = '1' and a(11 downto 10) = 3 else '0';
    is_spu_fifo <= '1' when is_io = '1' and port_addr = x"da8" and a(1) = '0' else '0';
    is_memory <= is_ram or (is_rom and not wr) or is_spu_fifo;

    -- A device access takes one clock, once the device is ready for it and
    -- earlier stores have reached memory, as it may start a DMA. It never waits
    -- for the cache, so that the cache's late acknowledge stays off this path.
    process(all)
    begin
        device_ready <= '1';
        if is_cd = '1' then
            device_ready <= not cd_deliver;
        elsif is_mdec_data = '1' and wr = '1' then
            device_ready <= '1' when mdec_free /= 0 else '0';
        elsif is_gp0 = '1' and wr = '1' then
            -- A paused DMA takes the first free place in the queue.
            device_ready <= gp0_free and not dma_gp_write;
        elsif is_gp0 = '1' then
            device_ready <= gpu_valid or gpu_idle;
        elsif is_gp1 = '1' and wr = '1' then
            device_ready <= gpu_idle;
        end if;
    end process;

    device_access <= pending and device_ready and not (dma_busy or queued or is_memory);
    device_write <= device_access and wr;
    complete <= device_access or data_ack;

    io_access <= device_access and is_io;
    dma_access <= device_access and is_dma;
    cd_access <= device_access and is_cd;
    spu_access <= device_access and is_spu;

    process(all)
    begin
        response <= (others => '1');
        if is_spu_fifo = '1' and spu_addr(1) = '1' then
            response <= x"0000" & mr(31 downto 16);
        elsif is_memory = '1' then
            response <= mr;
        elsif is_gp0 = '1' then
            response <= gpu_result;
        elsif is_gp1 = '1' then
            response <= gpu_stat;
        elsif is_cd = '1' then
            response <= cd_rd & cd_rd & cd_rd & cd_rd;
        elsif is_dma = '1' then
            response <= dma_rd;
        elsif is_mdec_data = '1' then
            response <= mdec_data;
        elsif is_mdec_control = '1' then
            response <= mdec_status;
        elsif is_spu = '1' then
            response <= spu_rd;
        elsif is_io = '1' then
            response <= io_rd;
        elsif is_bcc = '1' then
            response <= bcc;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if device_write = '1' and is_bcc = '1' then
                bcc <= w;
            end if;
            if device_write = '1' and a = x"1f802041" then
                post <= w(7 downto 0);
            end if;
            if reset = '1' then
                bcc <= (others => '0');
                post <= (others => '0');
            end if;
        end if;
    end process;

    ---------------------------------------------------------------------------
    -- Memory
    ---------------------------------------------------------------------------

    data_req <= pending and is_memory;
    data_addr <= "110" & spu_addr when is_spu_fifo = '1' else
                 "111" & a(18 downto 0) when is_rom = '1' else
                 '0' & a(20 downto 0);
    data_we <= be when is_spu_fifo = '0' or wr = '0' else
               "1100" when spu_addr(1) = '1' else
               "0011";
    data_mw <= w(15 downto 0) & w(15 downto 0) when is_spu_fifo = '1' else w;

    owner : entity work.cpu_bus
        port map (
            clk         => clk,
            reset       => reset,
            dma_busy    => dma_busy,
            dma_req     => dma_req,
            dma_ma      => dma_ma,
            dma_we      => dma_we,
            dma_mw      => dma_mw,
            dma_ack     => dma_ack,
            queued      => queued,
            queue_addr  => queue_addr,
            queue_data  => queue_data,
            queue_lanes => queue_lanes,
            queue_ack   => queue_ack,
            fetch       => fetch,
            fetch_addr  => fetch_addr,
            fetch_ack   => fetch_ack,
            data_req    => data_req,
            posted      => posted,
            data_addr   => data_addr,
            data_we     => data_we,
            data_mw     => data_mw,
            data_ack    => data_ack,
            req         => bus_req,
            ma          => ma,
            we          => we,
            mw          => mw,
            ack         => bus_ack
        );

    ram_written <= bus_ack and (or we) and not ma(21);

    word_lanes : for i in 0 to 3 generate
        line_we(4*i+3 downto 4*i) <= we when ma(3 downto 2) = i else "0000";
    end generate;

    memory : entity work.line_cache
        port map (
            clk         => clk,
            reset       => reset,
            video       => '0',
            req         => bus_req,
            addr        => ma,
            we          => line_we,
            wd          => mw & mw & mw & mw,
            ack         => bus_ack,
            rd          => mr,
            valid       => cpu_req,
            line        => cpu_line,
            mask        => cpu_mask,
            payload     => cpu_payload,
            taken       => cpu_taken,
            done        => cpu_done,
            reply       => reply,
            idle        => open,
            line_words  => mr_line,
            line_valid  => mr_valid,
            first_word  => cpu_word,
            early       => cpu_early
        );

    pixel_bytes : for i in 0 to 7 generate
        pixel_we(2*i) <= pixel_write and pixel_lanes(i);
        pixel_we(2*i+1) <= pixel_write and pixel_lanes(i);
    end generate;

    vram : entity work.line_cache
        port map (
            clk         => clk,
            reset       => reset,
            video       => '1',
            req         => pixel_req,
            addr        => "10" & pixel_addr & '0',
            we          => pixel_we,
            wd          => pixel_data,
            ack         => pixel_ack,
            rd          => open,
            valid       => vram_req,
            line        => vram_line,
            mask        => vram_mask,
            payload     => vram_payload,
            taken       => vram_taken,
            done        => vram_done,
            reply       => reply,
            idle        => open,
            line_words  => pixel_line,
            line_valid  => open,
            first_word  => open,
            early       => '0'
        );

    arbiter : entity work.fabric
        port map (
            clk         => clk,
            reset       => reset,
            cpu_req     => cpu_req,
            cpu_line    => cpu_line,
            cpu_mask    => cpu_mask,
            cpu_payload => cpu_payload,
            cpu_taken   => cpu_taken,
            cpu_done    => cpu_done,
            gpu_req     => vram_req,
            gpu_line    => vram_line,
            gpu_mask    => vram_mask,
            gpu_payload => vram_payload,
            gpu_taken   => vram_taken,
            gpu_done    => vram_done,
            spu_req     => voice_req,
            spu_line    => "110" & voice_line,
            spu_done    => voice_done,
            req         => req,
            line        => line,
            mask        => mask,
            payload     => payload,
            accept      => accept,
            done        => done,
            cpu_word    => cpu_word,
            cpu_early   => cpu_early,
            word        => word,
            early       => early
        );

    ---------------------------------------------------------------------------
    -- Devices
    ---------------------------------------------------------------------------

    transfer : entity work.dma
        port map (
            clk         => clk,
            reset       => reset,
            access_en   => dma_access,
            wr          => wr,
            addr        => a(6 downto 0),
            wd          => w,
            rd          => dma_rd,
            irq         => dma_irq,
            busy        => dma_busy,
            req         => dma_req,
            ma          => dma_ma,
            we          => dma_we,
            mw          => dma_mw,
            done        => dma_ack,
            mr          => mr,
            line_words  => mr_line,
            line_valid  => mr_valid,
            line_early  => cpu_early,
            reply       => reply,
            gp_write    => dma_gp_write,
            gp_data     => dma_gp_data,
            gp_ready    => gp0_free,
            gp_room     => gp0_room,
            gp_read     => dma_gp_read,
            gp_valid    => gpu_valid,
            gp_result   => gpu_result,
            spu_addr    => spu_addr,
            spu_next    => spu_next,
            cd_read     => cd_read,
            cd_data     => cd_data,
            mdec_free   => mdec_free,
            mdec_count  => mdec_count,
            mdec_active => mdec_active,
            mdec_write  => dma_mdec_write,
            mdec_read   => dma_mdec_read,
            mdec_data   => mdec_data
        );

    gp0_push <= dma_gp_write or (device_write and is_gp0);
    gp0_value <= dma_gp_data when dma_gp_write = '1' else w;
    gp0_pop <= gpu_ready and gp0_valid and not gp1_write;

    commands : entity work.queues
        port map (
            clk         => clk,
            reset       => reset,
            push        => gp0_push,
            value       => gp0_value,
            ready       => gp0_free,
            valid       => gp0_valid,
            head        => gp0_head,
            pop         => gp0_pop,
            room        => gp0_room
        );

    -- The GPU has nothing to do but wait for commands or an answer to be read.
    gpu_idle <= not gp0_valid and (gpu_ready or gpu_valid);
    gp1_write <= device_write and is_gp1;
    gpu_get <= dma_gp_read or (device_access and is_gp0 and not wr);
    gpu_data <= w when gp1_write = '1' else gp0_head;

    -- Words in the queue have yet to reach the GPU, so it is not ready.
    process(all)
    begin
        gpu_stat <= gpu_status;
        if gp0_valid = '1' then
            gpu_stat(stat_command_ready) <= '0';
            gpu_stat(stat_block_ready) <= '0';
            if gpu_status(30 downto 29) = 2 then
                gpu_stat(stat_dma_request) <= '0';
            end if;
        end if;
    end process;

    graphics : entity work.gpu
        port map (
            clk         => clk,
            reset       => reset,
            odd         => odd,
            gp1         => gp1_write,
            put         => gp0_pop,
            get         => gpu_get,
            data        => gpu_data,
            ready       => gpu_ready,
            valid       => gpu_valid,
            result      => gpu_result,
            status      => gpu_status,
            irq         => gpu_irq,
            display     => display,
            video_mode  => video_mode,
            blank       => blank,
            req         => pixel_req,
            pixel_addr  => pixel_addr,
            write       => pixel_write,
            pixel_lanes => pixel_lanes,
            pixel_data  => pixel_data,
            done        => pixel_ack,
            line_in     => pixel_line,
            field       => field
        );

    -- The CPU and DMA never use the MDEC in the same clock, as device accesses
    -- wait for DMA.
    mdec_data_wr <= dma_mdec_write or (device_write and is_mdec_data);
    mdec_data_rd <= dma_mdec_read or (device_access and is_mdec_data and not wr);
    mdec_control_wr <= device_write and is_mdec_control;
    mdec_wd <= dma_gp_data when dma_mdec_write = '1' else w;

    movie : entity work.mdec
        port map (
            clk         => clk,
            reset       => reset,
            data_wr     => mdec_data_wr,
            data_rd     => mdec_data_rd,
            control_wr  => mdec_control_wr,
            wd          => mdec_wd,
            data        => mdec_data,
            status      => mdec_status,
            in_free     => mdec_free,
            out_count   => mdec_count,
            active      => mdec_active
        );

    drive : entity work.cdrom
        port map (
            clk             => clk,
            reset           => reset,
            tick            => tick,
            sample_tick     => sample_tick,
            present         => disc_present,
            access_en       => cd_access,
            wr              => wr,
            addr            => a(1 downto 0),
            wd              => w(7 downto 0),
            rd              => cd_rd,
            irq             => cd_irq,
            deliver         => cd_deliver,
            request         => sector_req,
            msf             => sector_msf,
            sector_index    => sector_index,
            sector_word     => sector_word,
            sector_write    => sector_write,
            sector_done     => sector_done,
            filter_xa       => filter_xa,
            host_wait       => cd_wait,
            dma_data        => cd_data,
            dma_read        => cd_read,
            cd_l            => cd_l,
            cd_r            => cd_r
        );

    -- The SPU does not read back its registers, so the bus keeps a copy.
    register_copy : for i in 0 to 3 generate
        type byte_ram is array(0 to 255) of unsigned(7 downto 0);
        signal copy : byte_ram;
    begin
        process(clk)
        begin
            if rising_edge(clk) then
                if spu_access = '1' and be(i) = '1' then
                    copy(to_integer(a(9 downto 2))) <= w(8*i+7 downto 8*i);
                end if;
            end if;
        end process;
        spu_regs_rd(8*i+7 downto 8*i) <= copy(to_integer(a(9 downto 2)));
    end generate;

    -- STATX repeats the low bits of ATTR. Bits 9 to 7 are the DMA requests.
    spu_stat(15 downto 10) <= "000000";
    spu_stat(9) <= spu_control(5) and spu_control(4);
    spu_stat(8) <= spu_control(5) and not spu_control(4);
    spu_stat(7) <= spu_control(5);
    spu_stat(6) <= spu_irq;
    spu_stat(5 downto 0) <= spu_control;

    process(all)
    begin
        spu_rd <= spu_regs_rd;
        if port_addr < x"d80" and a(3 downto 2) = 3 then
            spu_rd(15 downto 0) <= envx;
        elsif port_addr = x"d9c" then
            spu_rd <= x"00" & unsigned(ended);
        elsif port_addr = x"dac" then
            spu_rd(31 downto 16) <= spu_stat;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if spu_access = '1' and be(2) = '1' and port_addr = x"da4" then
                spu_addr <= w(31 downto 16) & "000";
            end if;
            if spu_access = '1' and be(2) = '1' and port_addr = x"da8" then
                spu_control <= w(21 downto 16);
            end if;
            if spu_next = '1' then
                spu_addr <= spu_addr+4;
            end if;
            if data_ack = '1' and is_spu_fifo = '1' then
                spu_addr <= spu_addr+2;
            end if;
            if reset = '1' then
                spu_addr <= (others => '0');
                spu_control <= (others => '0');
            end if;
        end if;
    end process;

    spu_ram_access <= '1' when bus_ack = '1' and ma(21 downto 19) = "110" else '0';

    sound : entity work.spu
        port map (
            clk         => clk,
            reset       => reset,
            sample_tick => sample_tick,
            access_en   => spu_access,
            be          => be,
            addr        => a(9 downto 0),
            wd          => w,
            envx_voice  => a(8 downto 4),
            envx        => envx,
            ended       => ended,
            ram_access  => spu_ram_access,
            ram_be      => we,
            ram_addr    => ma(18 downto 2),
            ram_wd      => mw,
            irq         => spu_irq,
            mem_req     => voice_req,
            mem_line    => voice_line,
            mem_done    => voice_done,
            mem_reply   => reply,
            cd_l        => cd_l,
            cd_r        => cd_r,
            audio_l     => audio_l,
            audio_r     => audio_r,
            overrun     => overrun
        );

    devices : entity work.io
        port map (
            clk         => clk,
            reset       => reset,
            tick        => tick,
            access_en   => io_access,
            addr        => a(11 downto 0),
            be          => be,
            wd          => w,
            rd          => io_rd,
            gpu_irq     => gpu_irq,
            cd_irq      => cd_irq,
            dma_irq     => dma_irq,
            spu_irq     => spu_irq,
            irq         => irq,
            video_mode  => video_mode,
            vblank      => open,
            odd         => odd,
            shown       => field,
            buttons     => buttons,
            card_select => card_select,
            card_send   => card_send,
            card_tx     => card_tx,
            card_speaks => card_speaks,
            card_reply  => card_reply,
            card_answer => card_answer,
            card_hold   => card_hold
        );

    card : entity work.memcard
        port map (
            clk         => clk,
            reset       => reset,
            tick        => tick,
            host_wait   => card_wait,
            card_select => card_select,
            card_send   => card_send,
            card_tx     => card_tx,
            card_speaks => card_speaks,
            card_reply  => card_reply,
            card_answer => card_answer,
            card_hold   => card_hold,
            mc_present  => mc_present,
            mc_request  => mc_request,
            mc_write    => mc_write,
            mc_block    => mc_block,
            mc_index    => mc_index,
            mc_we       => mc_we,
            mc_wd       => mc_wd,
            mc_rd       => mc_rd,
            mc_done     => mc_done,
            mc_failed   => mc_failed
        );
end architecture;
