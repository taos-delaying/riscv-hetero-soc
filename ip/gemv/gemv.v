`timescale 1 ns / 1 ps

// y = A*x。A 为 M 行 N 列，每行从一个新字开始，按行连续存储。
// 所有地址都是 32 bit 字地址。实数每字两个 Q15，复数每字一个 {im,re}。
// cmd_valid && cmd_ready 提交一次命令。完成或拒绝时 done 拉高一拍。
// 执行期间独占 soc_sram_dp 的 B 口，读延迟固定一拍。
module gemv (
    input  wire         clk,
    input  wire         resetn,
    input  wire         cmd_valid,//外部是否输入了一份有效的计算任务
    output wire         cmd_ready,//只有在IDLE状态为1
    input  wire         cmd_complex,
    input  wire [13:0]  cmd_rows,
    input  wire [13:0]  cmd_cols,
    input  wire [13:0]  cmd_a_addr,
    input  wire [13:0]  cmd_x_addr,
    input  wire [13:0]  cmd_y_addr,
    input  wire [3:0]   cmd_shift,   // 恢复 Q15 后额外右移的位数，通常设为 0
    output wire         busy,
    output wire         done,
    output wire         error,

    output wire [7:0]   sram_en,
    output wire [3:0]   sram_we,
    output wire [13:0]  sram_addr,
    output wire [255:0] sram_wdata,
    input  wire [255:0] sram_rdata
);
    localparam [3:0] IDLE   = 4'd0, CHECK  = 4'd1, LOAD_X = 4'd2,
                     X_TAIL = 4'd3, READ_A = 4'd4, DRAIN  = 4'd5,
                     STORE  = 4'd6, FINISH = 4'd7, REJECT = 4'd8;
    reg [3:0] state;
    reg       is_complex;
    reg [3:0] shift;
    reg [13:0] rows, cols, a_row, x_base, y_base;
    reg [13:0] row;
    reg [5:0]  beat;      // x 或 A 当前行内的访问拍号，最多 64 拍

    assign cmd_ready = resetn && (state == IDLE);
    assign busy  = resetn && (state != IDLE) && (state != FINISH) && (state != REJECT);
    assign done  = resetn && ((state == FINISH) || (state == REJECT));
    assign error = resetn && (state == REJECT);

    // 1. 长度以字计。实数行尾为奇数时，最后一个字的高半字不属于下一行。
    wire [13:0] row_words = is_complex ? cols : ((cols >> 1) + cols[0]);
    wire [13:0] y_words   = is_complex ? rows : ((rows >> 1) + rows[0]);

    // 只在 CHECK 使用这些结束地址（开区间）。先扩位，防止越界被截成合法地址。
    // x 会完整缓存，允许 y 覆盖 x。禁止 y 覆盖 A，以免改写尚未读取的行。
    wire [27:0] matrix_words = rows * row_words;
    wire [27:0] a_end = {14'd0, a_row} + matrix_words;
    wire [14:0] x_end = {1'b0, x_base} + {1'b0, row_words};
    wire [14:0] y_end = {1'b0, y_base} + {1'b0, y_words};
    wire overlap = ({14'd0, y_base} < a_end) && ({1'b0, a_row} < y_end);
    wire invalid = (rows == 0) || (cols == 0) || (row_words > 14'd512) ||
                   (a_end > 28'd16384) || (x_end > 15'd16384) ||
                   (y_end > 15'd16384) || overlap;

    // 2. 一次请求最多返回 8 个字。最后一拍只使能低位有效 Lane。
    wire [13:0] last_word = row_words - 14'd1;
    wire [5:0]  last_beat = last_word[8:3];
    wire [2:0]  last_lane = last_word[2:0];
    wire        at_last   = (beat == last_beat);
    wire [7:0]  lane_mask = at_last ? (8'hff >> (3'd7 - last_lane)) : 8'hff;
    wire [13:0] offset    = {5'd0, beat, 3'd0};

    // rsp_* 属于上一拍的读请求。复数时，Lane 4 有效才需再用一拍算高半部。
    reg rsp_x, rsp_a, rsp_last;
    reg [7:0] rsp_mask;
    reg [5:0] rsp_beat;
    wire need_upper = rsp_a && is_complex && rsp_mask[4];
    wire read_x = resetn && (state == LOAD_X);
    wire read_a = resetn && (state == READ_A) && !need_upper;
    wire write_y = resetn && (state == STORE);

    wire [13:0] y_addr = y_base + (is_complex ? row : (row >> 1));
    assign sram_addr = read_x  ? x_base + offset :
                       read_a  ? a_row  + offset :
                       write_y ? y_addr : 14'd0;
    assign sram_en = (read_x || read_a) ? lane_mask : (write_y ? 8'h01 : 8'h00);
    assign sram_we = !write_y ? 4'h0 : is_complex ? 4'hf : (row[0] ? 4'hc : 4'h3);

    always @(posedge clk) begin
        if (!resetn) begin
            rsp_x    <= 1'b0;
            rsp_a    <= 1'b0;
            rsp_last <= 1'b0;
            rsp_mask <= 8'd0;
            rsp_beat <= 6'd0;
        end else begin
            rsp_x <= read_x;
            rsp_a <= read_a;
            if (read_x || read_a) begin
                rsp_last <= at_last;
                rsp_mask <= lane_mask;
                rsp_beat <= beat;
            end
        end
    end

    // 未使能 Lane 可能仍有旧值，A 和 x 都显式补零，以免 X 参与乘法。
    wire [255:0] clean_data;
    genvar k;
    generate
        for (k = 0; k < 8; k = k + 1) begin : mask_lane
            wire pad_high = !is_complex && cols[0] && rsp_last && (k == last_lane);
            assign clean_data[32*k +: 16] = rsp_mask[k] ?
                                            sram_rdata[32*k +: 16] : 16'd0;
            assign clean_data[32*k+16 +: 16] = (rsp_mask[k] && !pad_high) ?
                                               sram_rdata[32*k+16 +: 16] : 16'd0;
        end
    endgenerate

    // 3. 用 2 KiB 缓存整条 x。发出 A 的读请求时，同步读取同一拍号的 x。
    // X_TAIL 等最后一次 x 写入完成，避免短向量在同址读写时拿到旧数据。
    reg [255:0] x_cache [0:63];
    reg [255:0] x_data;
    always @(posedge clk) begin
        if (rsp_x)  x_cache[rsp_beat] <= clean_data;
        if (read_a) x_data <= x_cache[beat];
    end

    // 复数模式先算低四个复数，再算高四个。第二次计算可同时发下一拍读请求。
    // 高半部送入乘法器前没有新的 A 读请求，故 x_data 和 rsp_last 保持原值。
    reg upper_valid;
    reg [127:0] a_upper;
    always @(posedge clk) begin
        if (!resetn)
            upper_valid <= 1'b0;
        else
            upper_valid <= need_upper;
        if (need_upper)
            a_upper <= clean_data[255:128];
    end

    wire dot_valid, dot_last;
    wire signed [35:0] dot_re, dot_im;
    gemv_dot16 u_dot (
        .clk        (clk),
        .resetn     (resetn),
        .in_valid   (rsp_a || upper_valid),
        .in_last    (rsp_last && !need_upper),
        .in_complex (is_complex),
        .in_upper   (upper_valid),
        .in_a       (upper_valid ? {a_upper, 128'd0} : clean_data),
        .in_x       (x_data),
        .out_valid  (dot_valid),
        .out_last   (dot_last),
        .out_re     (dot_re),
        .out_im     (dot_im)
    );

    // 4. 每个输出分量最多累加 1024 个实乘积，绝对值最多为 2^40。
    // 42 位有符号数可容纳正的 2^40。整行保留 30 位小数，只在写回时截位。
    reg signed [41:0] acc_re, acc_im;
    always @(posedge clk) begin
        if (!resetn || state == IDLE || state == STORE) begin
            acc_re <= 42'sd0;
            acc_im <= 42'sd0;
        end else if (dot_valid) begin
            acc_re <= acc_re + dot_re;
            acc_im <= acc_im + dot_im;
        end
    end

    function automatic signed [15:0] to_q15;
        input signed [41:0] value;
        input [3:0] extra_shift;
        reg signed [41:0] scaled;
        begin
            scaled = value >>> (5'd15 + {1'b0, extra_shift});
            if (scaled > 42'sd32767)       to_q15 = 16'h7fff;
            else if (scaled < -42'sd32768) to_q15 = 16'h8000;
            else                           to_q15 = scaled[15:0];
        end
    endfunction

    wire [15:0] y_re = to_q15(acc_re, shift);
    wire [15:0] y_im = to_q15(acc_im, shift);
    // 实数把结果复制到两个半字，sram_we 只写选中的那个，保留另一个。
    assign sram_wdata = {224'd0, (is_complex ? y_im : y_re), y_re};

    // 5. 每次只处理一行，等最后一组的加法完成后，再写回并开始下一行。
    always @(posedge clk) begin
        if (!resetn) begin
            state <= IDLE;
            row   <= 14'd0;
            beat  <= 6'd0;
        end else begin
            case (state)
                IDLE: if (cmd_valid && cmd_ready) begin
                    is_complex <= cmd_complex;
                    shift      <= cmd_shift;
                    rows       <= cmd_rows;
                    cols       <= cmd_cols;
                    a_row      <= cmd_a_addr;
                    x_base     <= cmd_x_addr;
                    y_base     <= cmd_y_addr;
                    row        <= 14'd0;
                    beat       <= 6'd0;
                    state      <= CHECK;
                end
                CHECK: state <= invalid ? REJECT : LOAD_X;
                LOAD_X: begin
                    if (at_last) begin
                        beat  <= 6'd0;
                        state <= X_TAIL;
                    end else
                        beat <= beat + 1'b1;
                end
                X_TAIL: state <= READ_A;
                READ_A: if (read_a) begin
                    if (at_last) begin
                        beat  <= 6'd0;
                        state <= DRAIN;
                    end else
                        beat <= beat + 1'b1;
                end
                DRAIN: if (dot_valid && dot_last)
                    state <= STORE;
                STORE: begin
                    if (row == rows - 1'b1)
                        state <= FINISH;
                    else begin
                        row   <= row + 1'b1;
                        a_row <= a_row + row_words;
                        state <= READ_A;
                    end
                end
                FINISH, REJECT: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule
