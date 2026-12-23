`timescale 1 ns / 1 ps
// 每次只处理一帧FFT。
// 输入数据必须连续有效，in_index从0递增至last。
// log2_M和mode4在整个任务期间保持不变。
// 上一帧结果全部输出后，才能启动下一帧。
module fft8_sdf (
    input  wire         clk,
    input  wire         resetn,

    // FFT任务配置
    input  wire [3:0]   log2_M,
    input  wire         mode4,

    input  wire         in_valid,
    input  wire [8:0]   in_index,
    input  wire [255:0] in_data,
    output wire         out_valid,
    output wire [255:0] out_data
);
    `include "common_func.vh"
    reg [255:0] ping [0:7];
    reg [255:0] pong [0:7];

    // 复位时由上游拉低 in_valid，禁止写入。每个待读位置都会先写入本帧数据，因此无需清零 ping/pong。
    always @(posedge clk) begin
        if (in_valid) begin
            if (in_index[3])
                pong[in_index[2:0]] <= in_data;
            else
                ping[in_index[2:0]] <= in_data;
        end
    end


    reg       emitting;//当前是否正在向 FFT8 提供有效输入
    reg [8:0] column;//当前正在向 FFT8 提供矩阵的第几列
    wire [8:0] last = 9'h1ff >> (4'd9 - log2_M);//last = M-1
    // 首个 Tile 写满 8 拍或整帧提前写完后，下一拍开始输出第 0 列。
    // FFT4 和 FFT8 只需 1 拍输入，last 和 first_tile_end 均为 0。
    wire [8:0] first_tile_end = (log2_M >= 4'd3) ? 9'd7 : last;
    always @(posedge clk) begin
        if (!resetn) begin
            emitting <= 1'b0;
            column <= 9'd0;
        end
        else if (in_valid && in_index == first_tile_end) begin
            emitting <= 1'b1;
            column <= 9'd0;
        end
        else if (emitting) begin
            if (column == last) begin
                emitting <= 1'b0;
                column <= 9'd0;
            end
            else begin
                column <= column + 1'b1;
            end
        end
    end

    wire [255:0] rows [0:7];//表示当前读取的ping/pong的8行数据，按行排列
    wire [255:0] samples;
    genvar r;
    generate
        for (r = 0; r < 8; r = r + 1) begin : transpose
            assign rows[r] = column[3] ? pong[r] : ping[r];
            assign samples[32*r +: 32] = 
                (log2_M == 0) ? rows[0][32*r +: 32] :
                (log2_M == 1) ? rows[r/4][32*(2*(r%4) + column[0]) +: 32] :
                (log2_M == 2) ? rows[r/2][32*(4*(r%2) + column[1:0]) +: 32]:
                                rows[r][32*column[2:0] +: 32];
        end
    endgenerate

    wire         fft_valid;
    wire [8:0]   fft_column;
    wire [255:0] fft_data;

    fft8_stream u_fft8_stream (
        .clk        (clk),
        .resetn     (resetn),

        .in_valid   (emitting),
        .mode4      (mode4),
        .column     (column),
        .in_data    (samples),

        .out_valid  (fft_valid),
        .out_column (fft_column),
        .out_data   (fft_data)
    );

    wire [8:0]   rom_addr;
    wire [223:0] coeff;
    assign rom_addr = fft_column << (4'd9 - log2_M);

    wire rotate_valid = fft_valid && (log2_M != 4'd0);
    wire rom_en = rotate_valid && (fft_column != 9'd0);
    fft_twiddle_rom u_twiddle_rom (
        .clk   (clk),
        .en    (rom_en),
        .addr  (rom_addr),
        .coeff (coeff)
    );

    reg [255:0] fft_data_q;
    reg         rotate_valid_q;
    reg         bypass_q;

    always @(posedge clk) begin
        if (!resetn) begin
            fft_data_q <= 256'd0;
            rotate_valid_q <= 1'd0;
            bypass_q <= 1'd0;
        end
        else begin
            if(rotate_valid) fft_data_q <= fft_data;
            rotate_valid_q <= rotate_valid;
            bypass_q <= (fft_column == 9'd0);
        end
    end

    wire [271:0] extended_data;

    reg [271:0] bypass_data_s1;
    reg [271:0] bypass_data_s2;

    reg [1:0] bypass_pipe;
    reg [1:0] rotate_valid_pipe;

    genvar p;
    generate
        for (p = 0; p < 8; p = p + 1) begin : sign_extend

            wire [15:0] re = fft_data_q[32*p+:16];
            wire [15:0] im = fft_data_q[32*p+16+:16];

            assign extended_data[34*p+:34] =
                                    {im[15], im, re[15], re};//专门为旁路准备的

        end
    endgenerate

    always @(posedge clk) begin
        if (!resetn) begin
            bypass_data_s1 <= 272'd0;
            bypass_data_s2 <= 272'd0;
            bypass_pipe <= 2'd0;
            rotate_valid_pipe <= 2'd0;
        end
        else begin
            if (rotate_valid_q) bypass_data_s1 <= extended_data;
            if (rotate_valid_pipe[0]) bypass_data_s2 <= bypass_data_s1;
            bypass_pipe <= {bypass_pipe[0], bypass_q};
            rotate_valid_pipe <= {rotate_valid_pipe[0], rotate_valid_q};
        end
    end

    wire [271:0] mixed;
    wire         mixed_valid;

    assign mixed_valid = rotate_valid_pipe[1];
    assign mixed[33:0] = bypass_data_s2[33:0];//p=0与c=0都需要旁路

    generate
        for (p = 1; p < 8; p = p + 1) begin : cross_twiddle

            wire signed [16:0] yr;
            wire signed [16:0] yi;

            fft_complex_mul u_mul (
                .clk       (clk),
                .resetn    (resetn),
                .in_valid  (rotate_valid_q && !bypass_q),

                .xr        (fft_data_q[32*p+:16]),
                .xi        (fft_data_q[32*p+16+:16]),
                .wr        (coeff[32*(p-1)+:16]),
                .wi        (coeff[32*(p-1)+16+:16]),

                .out_valid (),
                .yr        (yr),
                .yi        (yi)
            );

            assign mixed[34*p +: 34] = bypass_pipe[1] ? bypass_data_s2[34*p +: 34] : {yi, yr};

        end
    endgenerate

    wire [271:0] stage_data [0:9];
    wire [9:0]   stage_valid;

    assign stage_data[9]  = 272'd0;
    assign stage_valid[9] = 1'b0;

    genvar s;
    generate
        for (s = 0; s < 9; s = s + 1) begin : sdf

            wire first_stage = (log2_M == s + 1);

            fft_sdf_stage #(
                .LOG_D(s)
            ) u_stage (
                .clk       (clk),
                .resetn    (resetn),
                .last      (last),

                .in_valid  (first_stage ? mixed_valid : stage_valid[s+1]),
                .in_data   (first_stage ? mixed : stage_data[s+1]),

                .out_valid (stage_valid[s]),
                .out_data  (stage_data[s])
            );

        end
    endgenerate


    wire [255:0] packed_result;

    genvar k;
    for (k = 0; k < 16; k = k + 1) begin:narrow
        assign packed_result[16*k+:16] = w17_to_w16(stage_data[0][17*k+:17]);
    end

    assign out_valid = log2_M == 0 ? fft_valid : stage_valid[0];
    assign out_data  = log2_M == 0 ? fft_data : packed_result;

endmodule