`timescale 1 ns / 1 ps

// 一次输入产生一个局部点积。实数模式用 16 对 Q15，复数模式用 4 对复数。
// 复数按 {im, re} 存放，in_upper 选 256 bit 中的高/低 128 bit。
// 结果有 30 位小数，在整行累加完成前不截位。支持连续输入和任意空拍。
module gemv_dot16 (
    input  wire               clk,
    input  wire               resetn,
    input  wire               in_valid,
    input  wire               in_last,       // 本行最后一组乘法
    input  wire               in_complex,
    input  wire               in_upper,
    input  wire [255:0]       in_a,
    input  wire [255:0]       in_x,
    output wire               out_valid,
    output wire               out_last,
    output reg  signed [35:0] out_re,
    output reg  signed [35:0] out_im
);
    // 五级流水。数据无效时不读取对应寄存器，只需复位控制信息。
    reg [4:0] valid_pipe, last_pipe;
    reg [1:0] complex_pipe;
    always @(posedge clk) begin
        if (!resetn) begin
            valid_pipe   <= 5'd0;
            last_pipe    <= 5'd0;
            complex_pipe <= 2'd0;
        end else begin
            valid_pipe   <= {valid_pipe[3:0], in_valid};//数据是否有效
            last_pipe    <= {last_pipe[3:0], in_last};//是否是最后一次乘法
            complex_pipe <= {complex_pipe[0], in_complex};//是否是复数乘法
        end
    end
    assign out_valid = valid_pipe[4];
    assign out_last  = valid_pipe[4] && last_pipe[4];

    wire [127:0] complex_a = in_upper ? in_a[255:128] : in_a[127:0];//因为16路乘法器支持16个实数乘法/4个复数乘法；4个复数只占128bit，所以要选择输入数据中的位置
    wire [127:0] complex_x = in_upper ? in_x[255:128] : in_x[127:0];
    wire signed [33:0] group_re [0:3];
    wire signed [33:0] group_im [0:3];

    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : group
            // 每组 4 个乘法器。复数模式按 p0..p3 的顺序排列操作数：
            // ar*xr, ai*xi, ar*xi, ai*xr。普通复乘，不取共轭。
            wire [15:0] ar = complex_a[32*g    +: 16];
            wire [15:0] ai = complex_a[32*g+16 +: 16];
            wire [15:0] xr = complex_x[32*g    +: 16];
            wire [15:0] xi = complex_x[32*g+16 +: 16];
            wire [63:0] lhs = in_complex ? {ai, ar, ai, ar} : in_a[64*g +: 64];
            wire [63:0] rhs = in_complex ? {xr, xi, xi, xr} : in_x[64*g +: 64];

            reg signed [31:0] p0, p1, p2, p3;
            reg signed [32:0] s01, s23;
            reg signed [33:0] re_q, im_q;
            always @(posedge clk) begin
                // 第 1 级。切片是无符号的，乘法前显式转回有符号数。
                if (in_valid) begin
                    p0 <= $signed(lhs[15:0])  * $signed(rhs[15:0]);
                    p1 <= $signed(lhs[31:16]) * $signed(rhs[31:16]);
                    p2 <= $signed(lhs[47:32]) * $signed(rhs[47:32]);
                    p3 <= $signed(lhs[63:48]) * $signed(rhs[63:48]);
                end
                // 第 2 级。复数实部用减法，实数点积全部用加法。
                if (valid_pipe[0]) begin
                    s01 <= complex_pipe[0] ? (p0 - p1) : (p0 + p1);
                    s23 <= p2 + p3;
                end
                // 第 3 级。实数模式再求一次和，复数模式保留实、虚两路。
                if (valid_pipe[1]) begin
                    re_q <= complex_pipe[1] ? s01 : (s01 + s23);
                    im_q <= complex_pipe[1] ? s23 : 34'sd0;
                end
            end
            assign group_re[g] = re_q;
            assign group_im[g] = im_q;
        end
    endgenerate

    // 第 4、5 级。四组结果做两层加法树，实部与虚部分开求和。
    reg signed [34:0] re01, re23, im01, im23;
    always @(posedge clk) begin
        if (valid_pipe[2]) begin
            re01 <= group_re[0] + group_re[1];
            re23 <= group_re[2] + group_re[3];
            im01 <= group_im[0] + group_im[1];
            im23 <= group_im[2] + group_im[3];
        end
        if (valid_pipe[3]) begin
            out_re <= re01 + re23;
            out_im <= im01 + im23;
        end
    end
endmodule
