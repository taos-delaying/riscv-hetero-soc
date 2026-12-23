`timescale 1 ns / 1 ps

// 一次处理一帧 FFT。CPU 传入字节地址，64 KiB SRAM 的 B 口使用字地址。
// 硬件位宽固定按 4096 点设计。保留 MAX_N，允许上层限制可接收的点数。
module pcpi_dispatch #(
    parameter integer MAX_N = 4096
) (
    input  wire         clk,
    input  wire         resetn,

    input  wire         pcpi_valid,
    input  wire [31:0]  pcpi_insn,
    input  wire [31:0]  pcpi_rs1,
    input  wire [31:0]  pcpi_rs2,
    output wire         pcpi_wr,
    output wire [31:0]  pcpi_rd,
    output wire         pcpi_wait,
    output wire         pcpi_ready,

    output wire [7:0]   sram_en,
    output wire [3:0]   sram_we,
    output wire [13:0]  sram_addr,
    output wire [255:0] sram_wdata,
    input  wire [255:0] sram_rdata
);
    localparam [1:0] IDLE  = 2'b00;
    localparam [1:0] READ  = 2'b01;
    localparam [1:0] WRITE = 2'b10;
    localparam [1:0] ACK   = 2'b11;

    reg [1:0] FFT_STATE, FFT_NEXT;

    // 1. 指令译码与任务参数锁存
    wire [3:0] log2_n = pcpi_insn[28:25];
    wire is_fft = (pcpi_insn[6:0]   == 7'b0101011) &&
                  (pcpi_insn[31:29] == 3'b010)     &&
                  (pcpi_insn[14:12] == 3'b000);

    // 缓冲区只需按 4 字节对齐，允许从任意 Bank 开始。
    // 末尾的下一个字地址可以等于 16384。多保留一位，避免越界时回绕。
    wire [14:0] frame_words = 15'd1 << log2_n;
    wire [14:0] src_end = {1'b0, pcpi_rs1[15:2]} + frame_words;
    wire [14:0] dst_end = {1'b0, pcpi_rs2[15:2]} + frame_words;
    wire src_ok = (pcpi_rs1[31:16] == 0) && (pcpi_rs1[1:0] == 0) &&
                  (src_end <= 15'd16384);
    wire dst_ok = (pcpi_rs2[31:16] == 0) && (pcpi_rs2[1:0] == 0) &&
                  (dst_end <= 15'd16384);
    wire request = pcpi_valid && is_fft && (log2_n >= 4'd2) &&
                   (log2_n <= 4'd12) && (frame_words <= MAX_N) &&
                   src_ok && dst_ok;

    reg [13:0] src, dst;
    reg [3:0]  log2_M;
    reg        mode4;

    // pcpi_valid 在执行期间可以持续为高。只在 IDLE 接收一次任务。
    always @(posedge clk) begin
        if (!resetn) begin
            src    <= 14'd0;
            dst    <= 14'd0;
            log2_M <= 4'd0;
            mode4  <= 1'b0;
        end else if (FFT_STATE == IDLE && request) begin
            src    <= pcpi_rs1[15:2];
            dst    <= pcpi_rs2[15:2];
            log2_M <= (log2_n > 4'd3) ? log2_n - 4'd3 : 4'd0;
            mode4  <= (log2_n == 4'd2);
        end
    end

    // 2. 访存状态机与 PCPI 握手
    // N >= 8 时每帧 M = N/8 拍。FFT4 和 FFT8 都只需一拍，last 为 0。
    wire [8:0] last = 9'h1ff >> (4'd9 - log2_M);//last = M-1
    reg  [8:0] rd_counter, wr_counter;
    wire result_valid;
    wire reading = resetn && (FFT_STATE == READ);
    wire writing = resetn && (FFT_STATE == WRITE) && result_valid;

    // 结果直接写回 SRAM，CPU 无需写通用寄存器。
    assign pcpi_wr    = 1'b0;
    assign pcpi_rd    = 32'd0;
    assign pcpi_wait  = resetn && (FFT_STATE[0] != FFT_STATE[1]);//处于READ/WRITE状态
    assign pcpi_ready = resetn && (FFT_STATE == ACK);

    always @(*) begin
        FFT_NEXT = FFT_STATE;
        case (FFT_STATE)
            IDLE:    if (request)                             FFT_NEXT = READ;
            READ:    if (rd_counter == last)                  FFT_NEXT = WRITE;
            WRITE:   if (result_valid && wr_counter == last) FFT_NEXT = ACK;
            ACK:                                              FFT_NEXT = IDLE;
            default:                                          FFT_NEXT = IDLE;
        endcase
    end

    always @(posedge clk) begin
        if (!resetn) FFT_STATE <= IDLE;
        else         FFT_STATE <= FFT_NEXT;
    end

    // 计数器表示本拍访问的编号。WRITE 可以等多拍，实际写入才推进。
    always @(posedge clk) begin
        if (!resetn || FFT_STATE == IDLE) begin
            rd_counter <= 9'd0;
            wr_counter <= 9'd0;
        end else begin
            if (reading && rd_counter != last)
                rd_counter <= rd_counter + 1'b1;
            if (writing && wr_counter != last)
                wr_counter <= wr_counter + 1'b1;
        end
    end

    // 3. 读地址。每个 8x8 Tile 按行读取，Lane j 对应 x[row*M + tile*8 + j]。
    // N < 64 时一拍可装下多个短行，直接按连续的 8 个字读取。
    wire [5:0]  tile = rd_counter[8:3];
    wire [2:0]  row  = rd_counter[2:0];
    wire [11:0] row_start  = {9'b0, row} << log2_M;
    wire [11:0] tile_start = {3'b0, tile, 3'b0};
    wire [11:0] rd_offset  = (log2_M < 4'd3) ? {rd_counter, 3'b0}
                                             : row_start + tile_start;
    wire [13:0] rd_addr = src + {2'b0, rd_offset};

    // 4. 同步 SRAM 读延迟一拍。进入 WRITE 后，最后一拍读数据仍要送入核。
    reg       read_valid;
    reg [8:0] read_index;
    always @(posedge clk) begin
        if (!resetn) begin
            read_valid <= 1'b0;
            read_index <= 9'd0;
        end else begin
            read_valid <= reading;
            if (reading)
                read_index <= rd_counter;
        end
    end

    // 5. DIF-SDF 按位反转顺序输出 q。只反转 wr_counter 的低 log2_M 位。
    // 同一拍的 Lane p 已经对应 X[8*q + p]，按原顺序写回连续的字。
    wire [8:0] reversed = {wr_counter[0], wr_counter[1], wr_counter[2],
                           wr_counter[3], wr_counter[4], wr_counter[5],
                           wr_counter[6], wr_counter[7], wr_counter[8]};
    wire [8:0]  q       = reversed >> (4'd9 - log2_M);
    wire [13:0] wr_addr = dst + {2'b0, q, 3'b0};

    // sram_en 按 Lane 选择字，sram_we 选择每个有效字内的字节。
    assign sram_addr = reading ? rd_addr : (writing ? wr_addr : 14'd0);
    assign sram_en   = (reading || writing) ? (mode4 ? 8'h0f : 8'hff) : 8'h00;
    assign sram_we   = writing ? 4'hf : 4'h0;

    // 6. 计算核内部完成 Ping-Pong 转置、FFT8、级间旋转和各路 SDF。
    // 核在收到最后一拍输入后才产生首拍结果，允许源和目的缓冲区同址。
    fft8_sdf core (
        .clk       (clk),
        .resetn    (resetn),
        .log2_M    (log2_M),
        .mode4     (mode4),
        .in_valid  (read_valid),
        .in_index  (read_index),
        .in_data   (sram_rdata),
        .out_valid (result_valid),
        .out_data  (sram_wdata)
    );
endmodule
