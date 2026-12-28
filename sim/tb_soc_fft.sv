`timescale 1ns / 1ps

// directed 通过内建程序连续执行 16、32、4、8、128 和 1024 点 FFT，无需 CPU 固件文件。
// sw (NMSIS) / matched (同算法 C) / hw 从各自目录加载固件和 MAP。
// 设计使用 rtl/pcpi.v 的 pcpi_dispatch、8-bank SRAM 和 fft8_sdf。
// ip/fft 加入 include 路径，并将 fft_twiddle_4096.hex 加入工程供 ROM 初始化。
// 本文件为 SystemVerilog，仿真顶层为 tb_soc_fft。
module tb_soc_fft #(
    parameter FIRMWARE_IMPL = "matched",
    parameter PROJECT_ROOT = "D:/taosh/Documents/vivado/riscv-hetero-soc",
    parameter integer FFT_POINTS = 1024,
    parameter bit PRINT_BINS = (FFT_POINTS == 32),
    parameter integer MAX_CYCLES = (FIRMWARE_IMPL == "directed") ? 2048 :
                                   (FIRMWARE_IMPL == "matched" && FFT_POINTS == 1024) ? 50000000 :
                                   ((FFT_POINTS == 1024) ? 10000000 : 1000000)
) ();

    localparam integer RAM_WORDS = 16384;
    localparam integer FFT_BUFFER_BYTES = 4 * FFT_POINTS;
    localparam integer POST_DONE_CYCLES = 128;
    // 各缓冲区从非零 Bank 开始，字节地址均按 4 字节对齐。
    localparam integer DIRECTED_COUNT = 6;
    localparam [11:0] DONE_ADDR = 12'h500;
    integer test_n   [0:DIRECTED_COUNT-1];
    integer test_src [0:DIRECTED_COUNT-1];
    integer test_dst [0:DIRECTED_COUNT-1];
    reg [31:0] test_insn [0:DIRECTED_COUNT-1];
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
    bit command_active = 1'b0;
    bit wait_seen = 1'b0;
    integer pending_read = -1;
    integer reads = 0;
    integer writes = 0;

    // 先在 TB 内加载并检查镜像，再逐字写入 DUT，分开定位文件读取与 RAM 赋值问题。
    reg [31:0] firmware_image [0:RAM_WORDS-1];

    // 在明确的采样时刻刷新，避免固定字地址掩盖 RAM 内容的变化。
    reg [31:0] completion_value, sample0_value, fft_cycles_value, fft_points_value;

    // 本测试台是唯一镜像加载入口。保持 DUT 参数为空，避免重复 $readmemh。
    soc_top #(
        .MEM_INIT_FILE("")
    ) dut (
        .clk(clk),
        .resetn(resetn),
        .trap(trap),
        .mem_fault(mem_fault),
        .fft_done(fft_done)
    );

    `define TB_RAM dut.sram
    `include "tb_fft_banked.vh"
    `undef TB_RAM

    task automatic sample_status;
        begin
            completion_value = read_ram_word(done_word_index);
            sample0_value = read_ram_word(samples_word_index);
            if (mode != "directed") begin
                fft_cycles_value = read_ram_word(fft_cycles_word_index);
                fft_points_value = read_ram_word(fft_points_word_index);
            end
        end
    endtask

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

    // 先装入所有源/目标寄存器，再连续发出 FFT 指令，最后由 CPU 写完成标志。
    task automatic add_directed_case(input integer id, input integer exponent,
                                     input integer src, input integer dst);
        integer n, k;
        reg [4:0] rs1, rs2;
        begin
            n = 1 << exponent;
            test_n[id] = n;
            test_src[id] = src;
            test_dst[id] = dst;
            rs1 = 5 + 2*id;
            rs2 = rs1 + 1;
            test_insn[id] = fft_instruction(exponent, rs1, rs2);
            firmware_image[2*id]     = addi_from_zero(rs1, src);
            firmware_image[2*id + 1] = addi_from_zero(rs2, dst);
            firmware_image[2*DIRECTED_COUNT + id] = test_insn[id];

            for (k = 0; k < n; k = k + 1) begin
                firmware_image[src/4 + k] = 0;
                if (src != dst) firmware_image[dst/4 + k] = SENTINEL;
            end
            firmware_image[dst/4 - 1] = SENTINEL;
            firmware_image[dst/4 + n] = SENTINEL;
            case (n)
                32:         firmware_image[src/4 + 1] = 32'h20000000;  // j8192
                128, 1024:  firmware_image[src/4 + n/16] = 32'h00004000;  // c = M/2
                default:    firmware_image[src/4 + n/4] = 32'h00004000;
            endcase
        end
    endtask

    task automatic build_directed_image;
        integer i;
        begin
            for (i = 0; i < RAM_WORDS; i = i + 1)
                firmware_image[i] = 0;
            // 均在 ADDI 正立即数范围内。前三组读写的起始 Bank 不同。
            add_directed_case(0, 4, 12'h114, 12'h20c);  // FFT16
            add_directed_case(1, 5, 12'h31c, 12'h414);  // FFT32
            add_directed_case(2, 2, 12'h05c, 12'h094);  // FFT4 跨行，掩码 0x0f
            add_directed_case(3, 3, 12'h0bc, 12'h0bc);  // FFT8 原地
            add_directed_case(4, 7, 12'h514, 12'h514);  // FFT128 原地，两个 Tile
            add_directed_case(5, 10, 12'h71c, 12'h71c); // FFT1024 原地，16 个 Tile
            firmware_image[3*DIRECTED_COUNT]     = addi_from_zero(17, 1);
            firmware_image[3*DIRECTED_COUNT + 1] = store_to_address(17, DONE_ADDR);
            firmware_image[3*DIRECTED_COUNT + 2] = 32'h0000006f;  // jal x0, 0
            done_word_index = DONE_ADDR / 4;
            samples_word_index = test_dst[0] / 4;
        end
    endtask

    // 用冲激的解析频谱检查自然序频点，不引用 DUT 的旋转表。
    task automatic check_directed_bin(input integer n, input integer k, input [31:0] word);
        integer phase, amplitude;
        reg signed [15:0] pos_amp, neg_amp;
        reg [31:0] exact;
        real angle, re_error, im_error;
        begin
            if (^word === 1'bx)
                fail($sformatf("X/Z in result N=%0d k=%0d word=%h", n, k, word));
            amplitude = ((n == 32) ? 8192 : 16384) / n;
            case (n)
                32:        phase = (k + 3*n/4) % n;  // j * exp(-j*2*pi*k/N)
                128, 1024: phase = ((n/16) * k) % n;
                default:   phase = (n/4) * (k % 4);
            endcase
            if (phase % (n/4) == 0) begin
                pos_amp = amplitude;
                neg_amp = -amplitude;
                case (phase / (n/4))
                    0: exact = {16'd0, pos_amp};
                    1: exact = {neg_amp, 16'd0};
                    2: exact = {16'd0, neg_amp};
                    3: exact = {pos_amp, 16'd0};
                endcase
                if (word !== exact)
                    fail($sformatf("FFT%0d k=%0d expected=%h actual=%h", n, k, exact, word));
            end else begin
                // 非轴向频点允许旋转系数量化和逐级算术右移引入的小量误差。
                angle = 2.0 * PI * phase / n;
                re_error = $itor($signed(word[15:0]))  - amplitude * $cos(angle);
                im_error = $itor($signed(word[31:16])) + amplitude * $sin(angle);
                if (re_error < -1.1 || re_error > 1.1 || im_error < -1.1 || im_error > 1.1)
                    fail($sformatf("FFT%0d k=%0d actual=%h error=(%f,%f) LSB",
                                   n, k, word, re_error, im_error));
            end
        end
    endtask

    // 在上升沿的 NBA 更新前观察总线。reads/writes 均为该指令已完成的访问拍数。
    task automatic monitor_fft_edge;
        integer n, src, dst, beats, lane, offset, k;
        reg [7:0] mask;
        reg [31:0] actual, expected;
        begin
            if ((^{dut.pcpi_valid, dut.pcpi_ready, dut.pcpi_wait,
                   dut.sram.b_en, dut.sram.b_we}) === 1'bx)
                fail("X/Z on PCPI or SRAM controls");
            if (!dut.pcpi_valid) begin
                if (command_active || dut.pcpi_ready || dut.pcpi_wait || pending_read >= 0)
                    fail("Invalid PCPI handoff or missing read response");
                if (dut.sram.b_en !== 8'h00 || dut.sram.b_we !== 4'h0)
                    fail("SRAM B access outside an FFT instruction");
            end else begin
                if (mode == "directed") begin
                    if (fft_done_count >= DIRECTED_COUNT)
                        fail("Unexpected extra FFT instruction");
                    n   = test_n[fft_done_count];
                    src = test_src[fft_done_count];
                    dst = test_dst[fft_done_count];
                    if (dut.pcpi_insn !== test_insn[fft_done_count])
                        fail($sformatf("Unexpected instruction %h for FFT%0d", dut.pcpi_insn, n));
                end else begin
                    if (mode != "hw" || fft_done_count != 0)
                        fail("Unexpected PCPI request in firmware");
                    n = FFT_POINTS;
                    src = samples_word_index * 4;
                    dst = src;
                    if (dut.pcpi_insn[31:25] !== ((n == 32) ? 7'h25 : 7'h2a) ||
                        dut.pcpi_insn[14:0] !== 15'h002b)
                        fail($sformatf("Unexpected firmware instruction %h", dut.pcpi_insn));
                end
                if (dut.pcpi_rs1 !== src || dut.pcpi_rs2 !== dst || dut.pcpi_wr !== 1'b0)
                    fail($sformatf("Bad PCPI arguments N=%0d src=%h dst=%h wr=%b",
                                   n, dut.pcpi_rs1, dut.pcpi_rs2, dut.pcpi_wr));

                beats = frame_beats(n);
                mask = (n == 4) ? 8'h0f : 8'hff;
                if (command_active && !dut.pcpi_ready && !dut.pcpi_wait)
                    fail("PCPI wait dropped before ready");
                command_active = 1;
                if (dut.pcpi_wait) wait_seen = 1;

                // 即便进入 WRITE 后 b_en 为 0，最后一次同步读的数据仍需检查。
                if (pending_read >= 0) begin
                    for (lane = 0; lane < 8; lane = lane + 1) begin
                        if (mask[lane]) begin
                            actual = dut.sram.b_rdata[32*lane +: 32];
                            expected = (mode == "directed") ?
                                       firmware_image[pending_read + lane] : 32'h00004000;
                            if (actual !== expected)
                                fail($sformatf("Read N=%0d word=%0d lane=%0d expected=%h actual=%h",
                                               n, pending_read + lane, lane, expected, actual));
                        end
                    end
                    pending_read = -1;
                end

                if (dut.sram.b_en != 8'h00) begin
                    if (dut.sram.b_en !== mask || !dut.pcpi_wait || dut.pcpi_ready)
                        fail($sformatf("Bad B mask or handshake N=%0d en=%h", n, dut.sram.b_en));
                    case (dut.sram.b_we)
                        4'h0: begin
                            offset = read_offset(n, reads);
                            if (writes != 0 || reads >= beats || dut.sram.b_addr !== src/4 + offset)
                                fail($sformatf("Read address N=%0d beat=%0d expected=%0d actual=%0d",
                                               n, reads, src/4 + offset, dut.sram.b_addr));
                            pending_read = src/4 + offset;
                            reads = reads + 1;
                        end
                        4'hf: begin
                            offset = write_offset(n, writes);
                            if (reads != beats || writes >= beats || dut.sram.b_addr !== dst/4 + offset)
                                fail($sformatf("Write address N=%0d beat=%0d expected=%0d actual=%0d",
                                               n, writes, dst/4 + offset, dut.sram.b_addr));
                            for (lane = 0; lane < 8; lane = lane + 1) begin
                                if (mask[lane]) begin
                                    k = offset + lane;
                                    actual = dut.sram.b_wdata[32*lane +: 32];
                                    if (mode == "directed")
                                        check_directed_bin(n, k, actual);
                                    else if (actual !== ((k == 0) ? 32'h00004000 : 32'd0))
                                        fail($sformatf("Firmware write N=%0d k=%0d lane=%0d actual=%h",
                                                       n, k, lane, actual));
                                end
                            end
                            writes = writes + 1;
                        end
                        default: fail("Partial SRAM byte write");
                    endcase
                end else begin
                    if (dut.sram.b_we != 4'h0) fail("Write strobe while SRAM B is disabled");
                    if (reads > 0 && reads < beats) fail("Gap in the input burst");
                    if (writes > 0 && writes < beats) fail("Gap in the output burst");
                end

                if (dut.pcpi_ready) begin
                    if (dut.pcpi_wait || !wait_seen || reads != beats || writes != beats)
                        fail($sformatf("Bad FFT%0d ACK reads=%0d writes=%0d expected=%0d",
                                       n, reads, writes, beats));
                    $display("[SOC FFT] FFT%0d completed, read beats=%0d write beats=%0d",
                             n, reads, writes);
                    command_active = 0;
                    wait_seen = 0;
                    reads = 0;
                    writes = 0;
                end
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
                monitor_fft_edge();
                if (accepted_fft) begin
                    fft_done_count = fft_done_count + 1;
                    $display("[SOC FFT] FFT completion at cycle %0d", cycles);
                    if (mode == "sw" || mode == "matched" || (mode == "hw" && fft_done_count > 1))
                        fail("Unexpected hardware FFT completion for the selected firmware");
                    // 上一拍或更早的写回必须已进入 RAM，不能依赖当前拍的 NBA 更新。
                    if (mode == "hw") begin
                        sample_status();
                        check_firmware_points();
                        check_firmware_bins(0);
                    end
                    if (mode == "directed")
                        check_directed_ram(fft_done_count - 1);
                end
            end

            // CPU 写入的应用完成标志和计数器在 NBA 之后读取。
            #1;
            sample_status();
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

    task automatic check_directed_ram(input integer id);
        integer k, n, base, src;
        begin
            n = test_n[id];
            base = test_dst[id] / 4;
            src = test_src[id] / 4;
            for (k = 0; k < n; k = k + 1) begin
                check_directed_bin(n, k, read_ram_word(base + k));
                if (src != base && read_ram_word(src + k) !== firmware_image[src + k])
                    fail($sformatf("FFT%0d changed input word %0d", n, src + k));
            end
            if (read_ram_word(base - 1) !== SENTINEL || read_ram_word(base + n) !== SENTINEL)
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
                actual = read_ram_word(samples_word_index + k);
                expected = (k == 0) ? 32'h00004000 : 32'h00000000;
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
        if (mode != "directed" && mode != "sw" && mode != "matched" && mode != "hw")
            fail("FIRMWARE_IMPL must be directed, sw, matched or hw");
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
            write_ram_word(word_index, firmware_image[word_index]);
        for (word_index = 0; word_index < RAM_WORDS; word_index = word_index + 1)
            if (read_ram_word(word_index) !== firmware_image[word_index])
                fail($sformatf("RAM copy failed: word=%0d expected=%08h actual=%08h",
                               word_index, firmware_image[word_index], read_ram_word(word_index)));
        $display("[SOC FFT] Loaded and verified %0d RAM words", RAM_WORDS);
        sample_status();
        if (completion_value !== 32'd0)
            fail("Completion flag is not zero in the initial image; check HEX/MAP pairing");
        if (mode != "directed" && fft_cycles_value !== 32'd0)
            fail("fft_cycles is not zero in the initial image; check HEX/MAP pairing");
        if (mode != "directed" && fft_points_value !== 32'd0)
            fail("fft_points is not zero in the initial image; check HEX/MAP pairing");

        repeat (10) @(posedge clk);
        @(negedge clk);
        if (mode == "hw" || mode == "directed") begin
            for (word_index = 0; word_index < 512; word_index = word_index + 1)
                if (^dut.fft.core.u_twiddle_rom.rom[word_index] === 1'bx)
                    fail($sformatf("Twiddle ROM[%0d] is X/Z. Check fft_twiddle_4096.hex", word_index));
        end
        if (dut.system_resetn !== 1'b0 || dut.sram.b_en !== 8'h00 ||
            dut.pcpi_ready !== 1'b0 || dut.pcpi_wait !== 1'b0 || fft_done !== 1'b0)
            fail("PCPI or FFT SRAM port active during reset");
        resetn = 1'b1;

        while (!saw_done) begin
            sample_cycle();
            if (dut.system_resetn === 1'b1 && completion_value === 32'd1) begin
                saw_done = 1;
                done_cycle = cycles;
                if (mode == "directed") begin
                    if (fft_done_count != DIRECTED_COUNT || command_active)
                        fail("Program completion before all directed FFT instructions retired");
                end else begin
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
            for (word_index = 0; word_index < DIRECTED_COUNT; word_index = word_index + 1)
                check_directed_ram(word_index);
            $display("[SOC FFT PASS] mode=%s program_cycles=%0d fft_done_count=%0d",
                     mode, done_cycle, fft_done_count);
        end else begin
            if (fft_done_count != ((mode == "hw") ? 1 : 0))
                fail("FFT completion count does not match the selected firmware");
            check_firmware_bins(1);
            $display("[SOC FFT PERF] mode=%s N=%0d fft_cycles=%0d", mode, FFT_POINTS, measured_fft_cycles);
            $display("[SOC FFT] fft_cycles includes call/return and timing overhead; hardware also includes PCPI and SRAM transfers. program_cycles includes startup/input preparation.");
            $display("[SOC FFT PASS] mode=%s N=%0d program_cycles=%0d fft_done_count=%0d",
                     mode, FFT_POINTS, done_cycle, fft_done_count);
        end
        $finish;
    end
endmodule
