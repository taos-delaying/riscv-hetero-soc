`timescale 1ns / 1ps

// 独立行为仿真。使用实际的 8-bank SRAM，无需 CPU 或固件。
// 将 ip/fft 加入仿真 include 路径，顶层选 tb_gemv。
module tb_gemv;
    localparam integer A = 13, X = 8199, Y = 12099;  // 字地址，分别从 Bank 5、7、3 开始
    localparam [31:0] GUARD = 32'h6ace_d017;
    logic clk = 0, resetn = 0, cmd_valid = 0, cmd_complex;
    logic [13:0] cmd_rows, cmd_cols, cmd_a_addr, cmd_x_addr, cmd_y_addr;
    logic [3:0] cmd_shift;
    wire cmd_ready, busy, done, error;
    wire [7:0] sram_en;
    wire [3:0] sram_we;
    wire [13:0] sram_addr;
    wire [255:0] sram_wdata, sram_rdata;
    logic [31:0] expected [0:63];  // 本测试台的用例最多 64 个结果字

    always #5 clk = ~clk;
    gemv dut (.*);
    soc_sram_dp ram (
        .clk(clk),
        .a_en(1'b0), .a_we(4'b0), .a_addr(14'b0), .a_wdata(32'b0), .a_rdata(),
        .b_en(sram_en), .b_we(sram_we), .b_addr(sram_addr),
        .b_wdata(sram_wdata), .b_rdata(sram_rdata)
    );
    `define TB_RAM ram
    `include "tb_fft_banked.vh"
    `undef TB_RAM

    // 两个不同的有符号分量，便于发现实虚部对调或 Lane 错位。
    function automatic [31:0] pattern(input integer i);
        pattern[15:0]  = (1973*i + 257) % 8191 - 4095;
        pattern[31:16] = (917*i + 3331) % 8191 - 4095;
    endfunction

    function automatic [15:0] quantize(input logic signed [63:0] acc);
        logic signed [63:0] v;
        v = acc >>> (15 + cmd_shift);
        if (v > 32767)       quantize = 16'h7fff;
        else if (v < -32768) quantize = 16'h8000;
        else                 quantize = v[15:0];
    endfunction

    // 从初始 RAM 逐元素计算 y，不依赖 DUT 的分组、流水线和向量缓存。
    task automatic reference_row(input integer row, stride);
        integer j, w;
        logic [31:0] a_word, x_word;
        logic signed [63:0] ar, ai, xr, xi, sr, si;
        sr = 0;
        si = 0;
        for (j = 0; j < cmd_cols; j = j + 1) begin
            w = cmd_complex ? j : j/2;
            a_word = read_ram_word(cmd_a_addr + row*stride + w);
            x_word = read_ram_word(cmd_x_addr + w);
            if (cmd_complex) begin
                ar = $signed(a_word[15:0]);
                ai = $signed(a_word[31:16]);
                xr = $signed(x_word[15:0]);
                xi = $signed(x_word[31:16]);
                sr = sr + ar*xr - ai*xi;
                si = si + ar*xi + ai*xr;
            end else begin
                ar = $signed(a_word[16*(j%2) +: 16]);
                xr = $signed(x_word[16*(j%2) +: 16]);
                sr = sr + ar*xr;
            end
        end
        if (cmd_complex)
            expected[row] = {quantize(si), quantize(sr)};
        else
            expected[row/2][16*(row%2) +: 16] = quantize(sr);
    endtask

    // 调用者在下降沿准备命令。上升沿观察 SRAM 发出的请求及完成信号。
    task automatic submit(input bit invalid);
        integer reads, writes, stride, burst, word_offset, expected_addr, cycles;
        logic [7:0] expected_mask;
        reads = 0;
        writes = 0;
        cycles = 0;
        stride = cmd_complex ? cmd_cols : (cmd_cols + 1)/2;
        burst = (stride + 7)/8;
        while (cmd_ready !== 1'b1) @(negedge clk);
        cmd_valid = 1;
        @(posedge clk);
        if (sram_en !== 0) $fatal(1, "SRAM active before command acceptance");
        @(negedge clk);
        cmd_valid = 0;
        do begin
            @(posedge clk);
            cycles = cycles + 1;
            if ((^{sram_en,sram_we,done,busy,error,cmd_ready}) === 1'bx)
                $fatal(1, "Unknown control signal");
            if (cmd_ready || busy == done || (!done && error))
                $fatal(1, "Unexpected command handshake");
            if ((done && sram_en != 0) || (sram_en == 0 && sram_we != 0))
                $fatal(1, "Unexpected SRAM strobes");
            if (sram_en != 0) begin
                if (invalid) $fatal(1, "Rejected command accessed SRAM");
                if (sram_we == 0) begin
                    // 读序列应为 x、A 第 0 行、A 第 1 行……每行单独计算尾拍掩码。
                    word_offset = (reads % burst) * 8;
                    expected_addr = (reads < burst ? cmd_x_addr :
                                     cmd_a_addr + (reads / burst - 1)*stride) + word_offset;
                    expected_mask = (stride - word_offset >= 8) ? 8'hff :
                                    ((1 << (stride - word_offset)) - 1);
                    if (sram_addr !== expected_addr || sram_en !== expected_mask)
                        $fatal(1, "Read %0d addr=%0d/%0d mask=%h/%h",
                               reads, sram_addr, expected_addr, sram_en, expected_mask);
                    reads = reads + 1;
                end else begin
                    if (sram_en != 8'h01 ||
                        reads != (writes+2)*burst ||
                        sram_addr !== cmd_y_addr + (cmd_complex ? writes : writes/2) ||
                        sram_we != (cmd_complex ? 4'hf : (writes % 2 ? 4'hc : 4'h3)))
                        $fatal(1, "Incorrect write for row %0d", writes);
                    writes = writes + 1;
                end
            end
        end while (!done);
        if (error !== invalid) $fatal(1, "Unexpected error=%b", error);
        if (!invalid && (reads != (cmd_rows+1)*burst || writes != cmd_rows))
            $fatal(1, "Unexpected read/write counts %0d/%0d", reads, writes);
        $display("GEMV cycles=%0d read_beats=%0d writes=%0d error=%b",
                 cycles, reads, writes, error);
        @(negedge clk);
    endtask

    task automatic run_case(input bit cx, input integer m, n, scale,
                            input bit in_place, full_scale, input integer x_start);
        integer r, w, stride, y_words;
        logic [31:0] before_y, after_y;
        cmd_complex = cx;
        cmd_rows = m;
        cmd_cols = n;
        cmd_shift = scale;
        cmd_a_addr = A;
        cmd_x_addr = x_start;
        cmd_y_addr = in_place ? x_start : Y;
        stride = cx ? n : (n+1)/2;
        y_words = cx ? m : (m+1)/2;
        for (w = -1; w <= y_words; w = w + 1)
            write_ram_word(cmd_y_addr + w, GUARD);
        for (w = 0; w < stride; w = w + 1) begin
            write_ram_word(x_start + w, full_scale ? 32'h8000_8000 : pattern(w+23));
            for (r = 0; r < m; r = r + 1)
                write_ram_word(A + r*stride + w, full_scale ?
                    (r % 2 ? 32'h7fff_7fff : 32'h8000_8000) : pattern(11*r+w));
        end
        // 原地计算时，输出尾部的保护字可能本身就是 x 的元素。
        before_y = read_ram_word(cmd_y_addr - 1);
        after_y = read_ram_word(cmd_y_addr + y_words);
        for (w = 0; w < y_words; w = w + 1)
            expected[w] = read_ram_word(cmd_y_addr + w);  // 保留未写的高半字
        for (r = 0; r < m; r = r + 1)
            reference_row(r, stride);

        submit(0);
        for (w = 0; w < y_words; w = w + 1)
            if (read_ram_word(cmd_y_addr+w) !== expected[w])
                $fatal(1, "cx=%b M=%0d N=%0d word=%0d expected=%h got=%h",
                       cx, m, n, w, expected[w], read_ram_word(cmd_y_addr+w));
        if (read_ram_word(cmd_y_addr-1) !== before_y ||
            read_ram_word(cmd_y_addr+y_words) !== after_y)
            $fatal(1, "Output guard changed");
        $display("PASS cx=%b M=%0d N=%0d shift=%0d in_place=%b", cx, m, n, scale, in_place);
    endtask

    initial begin
        repeat (5) @(negedge clk);
        resetn = 1;
        // 复数模式、行数、列数、额外右移位数、是否原地、是否满幅、x 字地址
        run_case(0,  3,   19,  0, 0, 0, X);  // 奇数行列，第二拍只读两个字
        run_case(0, 64,   64,  2, 0, 0, X);
        run_case(1,  2,   16,  1, 0, 0, X);
        run_case(1,  3,   13,  0, 1, 0, X);  // 尾拍的高半组只有一个复数
        run_case(1,  2,    3,  0, 0, 1, 16381); // x 恰好读至末字，复乘虚部需 33 位
        run_case(0,  3,   17,  0, 0, 1, X);  // 正、负饱和
        run_case(0,  1, 1024, 15, 0, 1, X);
        run_case(1,  1,  512, 15, 0, 1, X);

        cmd_cols = 513; submit(1);         // 超出复数列数上限
        cmd_cols = 0;   submit(1);
        cmd_cols = 2;
        cmd_y_addr = A; submit(1);         // y 与 A 重叠
        cmd_y_addr = Y;
        cmd_x_addr = 14'h3fff; submit(1);  // 向量跨过 SRAM 末端
        run_case(0, 1, 1, 0, 0, 0, X);    // 错误后可直接接收合法命令
        $display("PASS: all GEMV cases");
        $finish;
    end

    initial begin
        #1000000;
        $fatal(1, "GEMV timeout");
    end
endmodule
