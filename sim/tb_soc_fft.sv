`timescale 1ns / 1ps

// directed 使用内建 RV32I 程序连续执行 FFT16 和 FFT32，无需外部文件。
// sw / hw 使用 build/fft<FFT_POINTS> 下的固件和 MAP，检查应用功能与调用周期。
// Vivado 行为仿真顶层为 tb_soc_fft，本文件类型为 SystemVerilog。
// 设计源包括 soc_top、picorv32_new、pcpi_dispatch、soc_sram_dp、fft_top、
// fft4_dit4、8 至 1024 点的全部 fftN_dit2 合并级及 butterfly_radix2_dit。
// 将 ip/fft 加入 include 路径。选择 Run All 后查看最终的 [SOC FFT PASS] 或失败信息。
module tb_soc_fft #(
    parameter FIRMWARE_IMPL = "directed",
    parameter PROJECT_ROOT = "D:/taosh/Documents/vivado/riscv-hetero-soc",
    parameter integer FFT_POINTS = 32,
    parameter bit PRINT_BINS = (FFT_POINTS == 32),
    parameter integer MAX_CYCLES = (FIRMWARE_IMPL == "directed") ? 2048 :
                                   ((FFT_POINTS == 1024) ? 10000000 : 1000000),
    parameter integer BANKS = 4
) ();

    localparam integer RAM_WORDS = 16384;
    localparam integer FFT_BUFFER_BYTES = 4 * FFT_POINTS;
    localparam integer POST_DONE_CYCLES = 128;
    // 指令使用字节地址，SRAM B 端口使用字地址。
    // FFT16 特意只按字对齐，读写跨越 bank 行边界。FFT32 保留整组对齐用例。
    localparam [11:0] SRC16 = 12'h104, DST16 = 12'h20c;
    localparam [11:0] SRC32 = 12'h300, DST32 = 12'h400, DONE_ADDR = 12'h500;
    localparam [31:0] SENTINEL = 32'hdeadbeef;
    localparam real PI = 3.14159265358979323846;

    reg clk = 1'b0;
    reg resetn = 1'b0;
    wire trap;
    wire mem_fault;
    wire fft_done;

    string mode = FIRMWARE_IMPL;
    string hex_file;
    string map_file;
    integer cycles = 0;
    integer done_cycle = 0;
    integer fft_done_count = 0;
    integer done_word_index = 0;
    integer samples_word_index = 0;
    integer fft_cycles_word_index = 0;
    integer fft_points_word_index = 0;
    reg [31:0] measured_fft_cycles = 0;
    integer word_index;
    integer guard_cycle;
    bit saw_done = 1'b0;
    bit fft_active = 1'b0;
    bit wait_seen = 1'b0;
    integer read_groups = 0;
    integer write_groups = 0;
    integer pending_read = -1;

    // 先在 TB 内加载并检查镜像，再逐字写入 DUT，分开定位文件读取与 RAM 赋值问题。
    reg [31:0] firmware_image [0:RAM_WORDS-1];

    // 每个上升沿 NBA 更新后显式采样，避免依赖跨层次函数的隐式敏感列表。
    reg [31:0] completion_value;
    reg [31:0] sample0_value;
    reg [31:0] fft_cycles_value;
    reg [31:0] fft_points_value;

    // 本测试台是唯一镜像加载入口。保持 DUT 参数为空，避免重复 $readmemh。
    soc_top #(
        .MEM_INIT_FILE(""),
        .BANKS(BANKS)
    ) dut (
        .clk(clk),
        .resetn(resetn),
        .trap(trap),
        .mem_fault(mem_fault),
        .fft_done(fft_done)
    );

    // 100 MHz 功能仿真时钟；这不代表布局布线后的频率已经验证。
    always #5 clk = ~clk;

    task automatic fail(input string message);
        begin
            $display("[SOC FFT FAIL] mode=%s cycles=%0d %s", mode, cycles, message);
            $fatal(1, "%s", message);
        end
    endtask

    function automatic [31:0] addi_from_zero(input [4:0] rd, input [11:0] imm);
        addi_from_zero = {imm, 5'd0, 3'b000, rd, 7'h13};
    endfunction

    function automatic [31:0] fft_instruction(input [3:0] exponent,
                                               input [4:0] rs1, input [4:0] rs2);
        fft_instruction = {3'b010, exponent, rs2, rs1, 3'b000, 5'd0, 7'h2b};
    endfunction

    function automatic [31:0] store_to_address(input [4:0] rs2, input [11:0] addr);
        store_to_address = {addr[11:5], rs2, 5'd0, 3'b010, addr[4:0], 7'h23};
    endfunction

    task automatic build_directed_image;
        integer i;
        begin
            for (i = 0; i < RAM_WORDS; i = i + 1)
                firmware_image[i] = 0;
            firmware_image[0] = addi_from_zero(5, SRC16);
            firmware_image[1] = addi_from_zero(6, DST16);
            firmware_image[2] = addi_from_zero(7, SRC32);
            firmware_image[3] = addi_from_zero(8, DST32);
            firmware_image[4] = fft_instruction(4, 5, 6);
            firmware_image[5] = fft_instruction(5, 7, 8);
            firmware_image[6] = addi_from_zero(9, 1);
            firmware_image[7] = store_to_address(9, DONE_ADDR);
            firmware_image[8] = 32'h0000006f;  // jal x0, 0

            firmware_image[SRC16/4 + 4] = 32'h00004000;  // x[4] = 16384
            firmware_image[SRC32/4 + 1] = 32'h20000000;  // x[1] = j8192
            for (i = -1; i <= 16; i = i + 1)
                firmware_image[DST16/4 + i] = SENTINEL;
            for (i = -1; i <= 32; i = i + 1)
                firmware_image[DST32/4 + i] = SENTINEL;
            done_word_index = DONE_ADDR / 4;
            samples_word_index = DST16 / 4;
        end
    endtask

    // 用理想 DFT/N 独立计算期望，与 RTL 的旋转因子表无关。
    task automatic check_directed_bin(input integer n, input integer k, input [31:0] word);
        reg [31:0] exact;
        real angle, re_error, im_error;
        begin
            if (^word === 1'bx)
                fail($sformatf("X/Z in result N=%0d k=%0d word=%h", n, k, word));
            if (n == 16) begin
                case (k % 4)  // 1024 * exp(-j*pi*k/2)
                    0: exact = 32'h00000400;
                    1: exact = 32'hfc000000;
                    2: exact = 32'h0000fc00;
                    3: exact = 32'h04000000;
                endcase
                if (word !== exact)
                    fail($sformatf("FFT16 k=%0d expected=%h actual=%h", k, exact, word));
            end else if (k % 8 == 0) begin
                case (k / 8)  // 象限边界只有 +/-256 或 0，必须完全匹配。
                    0: exact = 32'h01000000;
                    1: exact = 32'h00000100;
                    2: exact = 32'hff000000;
                    3: exact = 32'h0000ff00;
                endcase
                if (word !== exact)
                    fail($sformatf("FFT32 k=%0d expected=%h actual=%h", k, exact, word));
            end else begin
                // 只有顶层奇支对该冲激作非平凡旋转。1.1 LSB 覆盖 Q15 系数及一次截断。
                angle = 2.0 * PI * k / 32.0;
                re_error = $itor($signed(word[15:0])) - 256.0 * $sin(angle);
                im_error = $itor($signed(word[31:16])) - 256.0 * $cos(angle);
                if (re_error < -1.1 || re_error > 1.1 || im_error < -1.1 || im_error > 1.1)
                    fail($sformatf("FFT32 k=%0d actual=%h error=(%f,%f) LSB", k, word, re_error, im_error));
            end
        end
    endtask

    function automatic [31:0] firmware_bin(input integer k);
        firmware_bin = (k == 0) ? 32'h00004000 : 32'h00000000;
    endfunction

    // 在有效上升沿的 NBA 更新前观察本拍请求及上一拍的同步读返回。
    task automatic monitor_fft_edge;
        integer n, src, dst, groups, lanes, lane, k;
        reg [31:0] insn, expected, word;
        reg [BANKS-1:0] expected_en;
        begin
            if (mode == "directed") begin
                n = (fft_done_count == 0) ? 16 : 32;
                src = (n == 16) ? SRC16 : SRC32;
                dst = (n == 16) ? DST16 : DST32;
                insn = (n == 16) ? fft_instruction(4, 5, 6) : fft_instruction(5, 7, 8);
            end else begin
                n = FFT_POINTS;
                src = 4 * samples_word_index;
                dst = src;
                // 硬件固件原地计算，两操作数使用编译器分配的同一个寄存器。
                insn = fft_instruction($clog2(FFT_POINTS), dut.pcpi_insn[19:15], dut.pcpi_insn[19:15]);
            end
            // 点数和 bank 数均为 2 的幂；仅 N < BANKS 时存在不足一组的传输。
            groups = (n + BANKS - 1) / BANKS;
            lanes = (n < BANKS) ? n : BANKS;
            expected_en = {BANKS{1'b1}} >> (BANKS - lanes);
            if ((^{dut.pcpi_valid, dut.pcpi_ready, dut.pcpi_wait, dut.sram.b_en}) === 1'bx)
                fail("X/Z on PCPI or SRAM enable");
            if (dut.pcpi_valid) begin
                if (fft_done_count >= ((mode == "directed") ? 2 : 1) ||
                    (^dut.pcpi_insn === 1'bx) || dut.pcpi_insn !== insn ||
                    dut.pcpi_rs1 !== src || dut.pcpi_rs2 !== dst)
                    fail($sformatf("Unexpected PCPI request insn=%h src=%h dst=%h",
                                   dut.pcpi_insn, dut.pcpi_rs1, dut.pcpi_rs2));
                fft_active = 1;
                if (wait_seen && !dut.pcpi_wait && !dut.pcpi_ready)
                    fail("PCPI wait dropped before ready");
                if (dut.pcpi_wait) wait_seen = 1;
            end else if (fft_active || dut.pcpi_ready)
                fail("PCPI valid dropped before ready, or ready asserted without valid");

            if (pending_read >= 0) begin
                for (lane = 0; lane < lanes; lane = lane + 1) begin
                    k = pending_read + lane;
                    expected = (mode == "directed") ? firmware_image[src/4 + k] : 32'h00004000;
                    word = dut.sram.b_rdata[32*lane +: 32];
                    if (word !== expected)
                        fail($sformatf("Bad read N=%0d k=%0d expected=%h actual=%h", n, k, expected, word));
                end
                pending_read = -1;
            end

            if (|dut.sram.b_en) begin
                if (!fft_active || dut.pcpi_ready) fail("SRAM B access outside the FFT transfer window");
                if (dut.sram.b_en !== expected_en)
                    fail($sformatf("Bad SRAM lane mask N=%0d expected=%h actual=%h", n, expected_en, dut.sram.b_en));
                case (dut.sram.b_we)
                    4'h0: begin
                        if (write_groups != 0 || read_groups >= groups || dut.sram.b_addr !== src/4 + BANKS*read_groups)
                            fail($sformatf("Unexpected read N=%0d group=%0d word_addr=%h", n, read_groups, dut.sram.b_addr));
                        pending_read = BANKS * read_groups;
                        read_groups = read_groups + 1;
                    end
                    4'hf: begin
                        if (read_groups != groups || write_groups >= groups || dut.sram.b_addr !== dst/4 + BANKS*write_groups)
                            fail($sformatf("Unexpected write N=%0d group=%0d word_addr=%h", n, write_groups, dut.sram.b_addr));
                        for (lane = 0; lane < lanes; lane = lane + 1) begin
                            k = BANKS * write_groups + lane;
                            word = dut.sram.b_wdata[32*lane +: 32];
                            if (mode == "directed") check_directed_bin(n, k, word);
                            else if (word !== firmware_bin(k))
                                fail($sformatf("Bad write N=%0d k=%0d expected=%h actual=%h", n, k, firmware_bin(k), word));
                        end
                        write_groups = write_groups + 1;
                    end
                    default: fail($sformatf("Partial or unknown SRAM B write mask %h", dut.sram.b_we));
                endcase
            end
            if (dut.pcpi_valid && dut.pcpi_ready) begin
                if (!wait_seen || dut.pcpi_wr !== 1'b0 || read_groups != groups || write_groups != groups)
                    fail($sformatf("Bad FFT%0d handshake read_groups=%0d write_groups=%0d wait_seen=%b wr=%b",
                                   n, read_groups, write_groups, wait_seen, dut.pcpi_wr));
                $display("[SOC FFT] N=%0d BANKS=%0d read_groups=%0d write_groups=%0d", n, BANKS, read_groups, write_groups);
                fft_active = 0;
                wait_seen = 0;
                read_groups = 0;
                write_groups = 0;
            end
        end
    endtask

    // 只接受 makehex.py 的逐行十六进制字格式：每个非空行1..8位，允许首尾空白。
    // 显式处理 LF/CRLF，绕开当前环境中 $readmemh 未完整加载镜像的路径。
    task automatic read_hex;
        integer fd;
        integer chars_read;
        integer line_number;
        integer words_read;
        integer char_index;
        integer char_code;
        integer digit_count;
        integer digit_value;
        string line;
        reg [31:0] parsed_word;
        bit trailing_space;
        begin
            fd = $fopen(hex_file, "r");
            if (fd == 0)
                fail($sformatf("Cannot open HEX: %s", hex_file));
            line_number = 0;
            words_read = 0;
            $display("[SOC FFT] HEX loader=line-by-line (LF/CRLF accepted)");

            while (!$feof(fd)) begin
                line = "";
                chars_read = $fgets(line, fd);
                if (chars_read == 0) begin
                    if (!$feof(fd))
                        fail($sformatf("HEX read failed after line %0d", line_number));
                end else begin
                    line_number = line_number + 1;
                    parsed_word = 32'd0;
                    digit_count = 0;
                    trailing_space = 0;
                    for (char_index = 0; char_index < line.len(); char_index = char_index + 1) begin
                        char_code = line[char_index];
                        // 空格、TAB、CR、LF；不把换行符交给十六进制转换。
                        if (char_code == 32 || char_code == 9 || char_code == 13 || char_code == 10) begin
                            if (digit_count != 0)
                                trailing_space = 1;
                        end else begin
                            if (trailing_space)
                                fail($sformatf("HEX line %0d contains more than one token", line_number));
                            digit_value = 0;
                            if (char_code >= 48 && char_code <= 57)
                                digit_value = char_code - 48;
                            else if (char_code >= 65 && char_code <= 70)
                                digit_value = char_code - 65 + 10;
                            else if (char_code >= 97 && char_code <= 102)
                                digit_value = char_code - 97 + 10;
                            else
                                fail($sformatf("HEX invalid character 0x%02h at line %0d column %0d",
                                               char_code, line_number, char_index + 1));
                            if (digit_count >= 8)
                                fail($sformatf("HEX word exceeds 32 bits at line %0d", line_number));
                            parsed_word = {parsed_word[27:0], digit_value[3:0]};
                            digit_count = digit_count + 1;
                        end
                    end
                    if (digit_count != 0) begin
                        if (words_read >= RAM_WORDS)
                            fail($sformatf("HEX contains more than %0d words; extra data at line %0d",
                                           RAM_WORDS, line_number));
                        firmware_image[words_read] = parsed_word;
                        words_read = words_read + 1;
                    end
                end
            end
            $fclose(fd);
            if (words_read != RAM_WORDS)
                fail($sformatf("HEX word count mismatch: expected=%0d actual=%0d",
                               RAM_WORDS, words_read));
            $display("[SOC FFT] HEX parsed: words=%0d word[0]=%08h word[1]=%08h word[16383]=%08h",
                     words_read, firmware_image[0], firmware_image[1], firmware_image[RAM_WORDS-1]);
        end
    endtask

    task automatic read_map;
        integer fd;
        integer chars_read;
        integer fields_read;
        string line;
        string symbol;
        reg [63:0] address;
        reg [63:0] start_address;
        reg [63:0] stack_address;
        reg [63:0] stack_bottom_address;
        reg [63:0] done_address;
        reg [63:0] samples_address;
        reg [63:0] fft_cycles_address;
        reg [63:0] fft_points_address;
        bit found_start;
        bit found_stack;
        bit found_stack_bottom;
        bit found_done;
        bit found_samples;
        bit found_fft_cycles;
        bit found_fft_points;
        begin
            found_start = 0;
            found_stack = 0;
            found_stack_bottom = 0;
            found_done = 0;
            found_samples = 0;
            found_fft_cycles = 0;
            found_fft_points = 0;
            start_address = 0;
            stack_address = 0;
            stack_bottom_address = 0;
            done_address = 0;
            samples_address = 0;
            fft_cycles_address = 0;
            fft_points_address = 0;

            fd = $fopen(map_file, "r");
            if (fd == 0)
                fail($sformatf("Cannot open MAP: %s", map_file));

            while (!$feof(fd)) begin
                line = "";
                chars_read = $fgets(line, fd);
                if (chars_read > 0) begin
                    address = 0;
                    symbol = "";
                    // GNU ld MAP 使用 0x 前缀和可能长达 16 位的地址。
                    fields_read = $sscanf(line, " 0x%h %s", address, symbol);
                    if (fields_read == 2) begin
                        case (symbol)
                            "_start": begin
                                start_address = address;
                                found_start = 1;
                            end
                            "__stack_top": begin
                                stack_address = address;
                                found_stack = 1;
                            end
                            "__stack_bottom": begin
                                stack_bottom_address = address;
                                found_stack_bottom = 1;
                            end
                            "fft_example_done": begin
                                done_address = address;
                                found_done = 1;
                            end
                            "fft_samples": begin
                                samples_address = address;
                                found_samples = 1;
                            end
                            "fft_cycles": begin
                                fft_cycles_address = address;
                                found_fft_cycles = 1;
                            end
                            "fft_points": begin
                                fft_points_address = address;
                                found_fft_points = 1;
                            end
                        endcase
                    end
                end
            end
            $fclose(fd);

            if (!(found_start && found_stack && found_stack_bottom && found_done && found_samples))
                fail("MAP lacks _start, __stack_top, __stack_bottom, fft_example_done or fft_samples");
            if (!found_fft_cycles)
                fail("MAP lacks fft_cycles; rebuild the selected firmware and update its HEX/MAP together");
            if (!found_fft_points)
                fail("MAP lacks fft_points; rebuild the selected firmware and update its HEX/MAP together");
            if (start_address !== 64'h0 || stack_address !== 64'h10000)
                fail("MAP reset/stack addresses do not match current soc_top defaults");
            if ((^stack_bottom_address === 1'bx) || stack_bottom_address[3:0] != 0 ||
                stack_bottom_address < 4 || stack_bottom_address >= stack_address)
                fail("MAP __stack_bottom is invalid or outside RAM");
            if ((^done_address === 1'bx) || (^samples_address === 1'bx) ||
                (^fft_cycles_address === 1'bx) || (^fft_points_address === 1'bx))
                fail("MAP contains an unknown variable address");
            // 当前链接脚本在 0xf000..0xffff 保留 4 KiB 栈；以 MAP 中的栈底为界。
            if (done_address[1:0] != 0 || done_address > stack_bottom_address - 4)
                fail("Completion flag is unaligned or outside RAM below the stack");
            if (samples_address[1:0] != 0 || samples_address > stack_bottom_address ||
                FFT_BUFFER_BYTES > stack_bottom_address - samples_address)
                fail("FFT buffer is unaligned or crosses into the stack/outside RAM");
            if (fft_cycles_address[1:0] != 0 || fft_cycles_address > stack_bottom_address - 4)
                fail("fft_cycles is unaligned or outside RAM below the stack");
            if (fft_points_address[1:0] != 0 || fft_points_address > stack_bottom_address - 4)
                fail("fft_points is unaligned or outside RAM below the stack");
            if (done_address >= samples_address && done_address < samples_address + FFT_BUFFER_BYTES)
                fail("Completion flag overlaps the FFT buffer");
            if (fft_cycles_address == done_address ||
                (fft_cycles_address >= samples_address && fft_cycles_address < samples_address + FFT_BUFFER_BYTES))
                fail("fft_cycles overlaps the completion flag or FFT buffer");
            if (fft_points_address == done_address || fft_points_address == fft_cycles_address ||
                (fft_points_address >= samples_address && fft_points_address < samples_address + FFT_BUFFER_BYTES))
                fail("fft_points overlaps another status word or FFT buffer");

            done_word_index = done_address[15:2];
            samples_word_index = samples_address[15:2];
            fft_cycles_word_index = fft_cycles_address[15:2];
            fft_points_word_index = fft_points_address[15:2];
            $display("[SOC FFT] mode=%s N=%0d done_addr=0x%08h samples_addr=0x%08h fft_cycles_addr=0x%08h fft_points_addr=0x%08h stack_bottom=0x%08h",
                     mode, FFT_POINTS, done_address[31:0], samples_address[31:0],
                     fft_cycles_address[31:0], fft_points_address[31:0], stack_bottom_address[31:0]);
        end
    endtask

    task automatic sample_ram;
        begin
            completion_value = dut.sram.sim_read_word(done_word_index);
            sample0_value = dut.sram.sim_read_word(samples_word_index);
            fft_cycles_value = dut.sram.sim_read_word(fft_cycles_word_index);
            fft_points_value = dut.sram.sim_read_word(fft_points_word_index);
        end
    endtask

    task automatic check_firmware_points;
        begin
            if (fft_points_value !== FFT_POINTS)
                fail($sformatf("Firmware FFT length mismatch: expected=%0d fft_points=0x%08h; rebuild and pair HEX/MAP for the selected length",
                               FFT_POINTS, fft_points_value));
        end
    endtask

    task automatic sample_cycle;
        reg accepted_fft;
        begin
            if (cycles >= MAX_CYCLES)
                fail($sformatf("Timeout: pc=0x%08h done=0x%08h fft_done_count=%0d",
                               dut.cpu.reg_pc, completion_value, fft_done_count));
            @(posedge clk);
            cycles = cycles + 1;
            if (dut.system_resetn !== 1'b0 && dut.system_resetn !== 1'b1)
                fail("Internal reset is unknown");
            accepted_fft = 0;
            if (dut.system_resetn === 1'b1) begin
                accepted_fft = dut.pcpi_valid && dut.pcpi_ready;
                if ((^accepted_fft === 1'bx) || fft_done !== accepted_fft)
                    fail("FFT completion does not match PCPI valid/ready at the sampling edge");
                if (mode == "sw") begin
                    if (dut.sram.b_en !== {BANKS{1'b0}})
                        fail("Unexpected SRAM B access during software FFT");
                end else begin
                    monitor_fft_edge();
                end
                if (accepted_fft) begin
                    fft_done_count = fft_done_count + 1;
                    $display("[SOC FFT] FFT completion at cycle %0d", cycles);
                    if (mode == "sw" || (mode == "hw" && fft_done_count > 1))
                        fail("Unexpected hardware FFT completion for the selected firmware");
                    // 上一拍或更早的写回必须已进入 RAM，不能依赖当前拍的 NBA 更新。
                    if (mode == "hw") begin
                        check_firmware_points();
                        check_firmware_bins(0);
                    end
                    if (mode == "directed")
                        check_directed_ram((fft_done_count == 1) ? 16 : 32);
                end
            end

            // CPU 写入的应用完成标志和计数器在 NBA 之后读取。
            #1;
            sample_ram();
            if (dut.system_resetn === 1'b1) begin
                if (mem_fault !== 1'b0)
                    fail($sformatf("Memory fault/X: pc=0x%08h mem_addr=0x%08h",
                                   dut.cpu.reg_pc, dut.mem_addr));
                if (trap !== 1'b0)
                    fail($sformatf("CPU trap/X: pc=0x%08h insn=0x%08h",
                                   dut.cpu.reg_pc, dut.pcpi_insn));
                if (completion_value !== 32'd0 && completion_value !== 32'd1)
                    fail($sformatf("Invalid completion flag: 0x%08h", completion_value));
                if (saw_done && completion_value !== 32'd1)
                    fail("Completion flag changed after the program finished");
                if (mode != "directed" && saw_done && fft_cycles_value !== measured_fft_cycles)
                    fail("fft_cycles changed after the program finished");
                if (mode != "directed" && saw_done)
                    check_firmware_points();
            end
        end
    endtask

    task automatic check_directed_ram(input integer n);
        integer k, base;
        begin
            base = (n == 16) ? DST16/4 : DST32/4;
            for (k = 0; k < n; k = k + 1)
                check_directed_bin(n, k, dut.sram.sim_read_word(base + k));
            if (dut.sram.sim_read_word(base - 1) !== SENTINEL || dut.sram.sim_read_word(base + n) !== SENTINEL)
                fail($sformatf("FFT%0d changed a guard word", n));
        end
    endtask

    task automatic check_firmware_bins(input bit print_bins);
        integer k;
        integer errors;
        integer real_component;
        integer imag_component;
        reg [31:0] actual;
        reg [31:0] expected;
        begin
            errors = 0;
            for (k = 0; k < FFT_POINTS; k = k + 1) begin
                actual = dut.sram.sim_read_word(samples_word_index + k);
                expected = firmware_bin(k);
                real_component = $signed(actual[15:0]);
                imag_component = $signed(actual[31:16]);
                if (print_bins && PRINT_BINS)
                    $display("[SOC FFT] k=%0d real=%0d imag=%0d word=%08h",
                             k, real_component, imag_component, actual);
                if (actual !== expected) begin
                    errors = errors + 1;
                    $display("[SOC FFT] MISMATCH k=%0d expected=%08h actual=%08h",
                             k, expected, actual);
                end
            end
            if (errors != 0)
                fail($sformatf("FFT result mismatch in %0d of %0d bins", errors, FFT_POINTS));
            if (print_bins)
                $display("[SOC FFT] N=%0d checked all %0d bins: DC=16384+j0, remaining bins=0",
                         FFT_POINTS, FFT_POINTS);
        end
    endtask

    initial begin
        if (BANKS != 1 && BANKS != 2 && BANKS != 4 && BANKS != 8 && BANKS != 16)
            fail("BANKS must be 1, 2, 4, 8 or 16");
        if (mode != "directed" && mode != "sw" && mode != "hw")
            fail("FIRMWARE_IMPL must be directed, sw or hw");
        if (mode != "directed" && FFT_POINTS != 32 && FFT_POINTS != 1024)
            fail("Firmware modes support FFT_POINTS=32 or 1024");
        if (MAX_CYCLES <= POST_DONE_CYCLES)
            fail("MAX_CYCLES must exceed the post-completion observation window");

        if (mode == "directed") begin
            build_directed_image();
        end else begin
            hex_file = $sformatf("%s/build/fft%0d/%s/firmware.hex", PROJECT_ROOT, FFT_POINTS, mode);
            map_file = $sformatf("%s/build/fft%0d/%s/firmware.map", PROJECT_ROOT, FFT_POINTS, mode);
            $display("[SOC FFT] HEX=%s", hex_file);
            $display("[SOC FFT] MAP=%s", map_file);
            read_map();
            // 先填 X，确保短镜像/未初始化字不会被误判为有效固件。
            for (word_index = 0; word_index < RAM_WORDS; word_index = word_index + 1)
                firmware_image[word_index] = 32'hxxxxxxxx;
            read_hex();
        end
        for (word_index = 0; word_index < RAM_WORDS; word_index = word_index + 1)
            if (^firmware_image[word_index] === 1'bx)
                fail($sformatf("Parsed HEX buffer is unknown: word=%0d value=%08h; file=%s",
                               word_index, firmware_image[word_index], hex_file));

        // 镜像完整性检查通过后才写入 DUT；CPU 此时仍处于复位状态。
        for (word_index = 0; word_index < RAM_WORDS; word_index = word_index + 1)
            dut.sram.sim_write_word(word_index, firmware_image[word_index]);
        for (word_index = 0; word_index < RAM_WORDS; word_index = word_index + 1)
            if (dut.sram.sim_read_word(word_index) !== firmware_image[word_index])
                fail($sformatf("RAM copy failed: word=%0d expected=%08h actual=%08h",
                               word_index, firmware_image[word_index], dut.sram.sim_read_word(word_index)));
        $display("[SOC FFT] Loaded and verified %0d RAM words, BANKS=%0d", RAM_WORDS, BANKS);
        sample_ram();
        if (completion_value !== 32'd0)
            fail("Completion flag is not zero in the initial image; check HEX/MAP pairing");
        if (mode != "directed" && fft_cycles_value !== 32'd0)
            fail("fft_cycles is not zero in the initial image; check HEX/MAP pairing");
        if (mode != "directed" && fft_points_value !== 32'd0)
            fail("fft_points is not zero in the initial image; check HEX/MAP pairing");

        repeat (10) @(posedge clk);
        @(negedge clk);
        if (dut.system_resetn !== 1'b0 || dut.sram.b_en !== {BANKS{1'b0}} ||
            dut.pcpi_ready !== 1'b0 || dut.pcpi_wait !== 1'b0 || fft_done !== 1'b0)
            fail("PCPI or FFT SRAM port active during reset");
        resetn = 1'b1;

        while (!saw_done) begin
            sample_cycle();
            if (dut.system_resetn === 1'b1 && completion_value === 32'd1) begin
                saw_done = 1;
                done_cycle = cycles;
                if (mode == "directed") begin
                    if (fft_done_count != 2 || fft_active)
                        fail("Program completion flag arrived before both FFT instructions retired");
                end else begin
                    if (mode == "hw" && (fft_done_count != 1 || fft_active))
                        fail("Program completion flag arrived before the hardware FFT retired");
                    check_firmware_points();
                    measured_fft_cycles = fft_cycles_value;
                    if ((^measured_fft_cycles === 1'bx) || measured_fft_cycles == 0)
                        fail($sformatf("Invalid fft_cycles=0x%08h; check rebuilt firmware and cycle counter",
                                       measured_fft_cycles));
                    if (measured_fft_cycles > done_cycle)
                        fail("fft_cycles exceeds program_cycles; check firmware/image pairing");
                end
                $display("[SOC FFT] Program completion observed at cycle %0d", done_cycle);
            end
        end

        // 再观察一段时间，检查完成后是否有异常/重复调用/意外写回。
        for (guard_cycle = 0; guard_cycle < POST_DONE_CYCLES; guard_cycle = guard_cycle + 1)
            sample_cycle();
        if (mode == "directed") begin
            check_directed_ram(16);
            check_directed_ram(32);
            $display("[SOC FFT PASS] mode=%s program_cycles=%0d fft_done_count=%0d",
                     mode, done_cycle, fft_done_count);
        end else begin
            if (fft_done_count != ((mode == "hw") ? 1 : 0))
                fail("FFT completion count does not match the selected firmware");
            check_firmware_bins(1);
            $display("[SOC FFT PERF] mode=%s N=%0d fft_cycles=%0d BANKS=%0d", mode, FFT_POINTS, measured_fft_cycles, BANKS);
            $display("[SOC FFT] fft_cycles includes call/return and timing overhead; hardware also includes PCPI and SRAM transfers. program_cycles includes startup/input preparation.");
            $display("[SOC FFT PASS] mode=%s N=%0d program_cycles=%0d fft_done_count=%0d",
                     mode, FFT_POINTS, done_cycle, fft_done_count);
        end
        $finish;
    end
endmodule
