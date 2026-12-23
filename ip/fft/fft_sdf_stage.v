`timescale 1 ns / 1 ps

// 一级 Radix-2 DIF-SDF。8 个 Lane 共用计数器、反馈地址和旋转因子。
// 每拍 8 个 Q2.15 复数，每个 Lane 从高到低为 {im[16:0], re[16:0]}。
// LOG_D = 0..8。每帧 M = last + 1 拍，M 是 2*D 的整数倍，最大 512。
// 帧内可以暂停输入。最后一拍后留出 D 拍排空，期间不接收下一帧。
module fft_sdf_stage #(
    parameter integer LOG_D = 6
) (
    input  wire         clk,
    input  wire         resetn,
    input  wire [8:0]   last,
    input  wire         in_valid,
    input  wire [271:0] in_data,
    output wire         out_valid,
    output wire [271:0] out_data
);
    localparam integer D = 1 << LOG_D;
    localparam [8:0] SLOT_MASK = D - 1;

    // 1. pos 在输入期间遍历整帧，排空时复用它遍历最后 D 个差值。
    reg [8:0] pos;
    reg       draining;

    wire       take_input = resetn && in_valid && !draining;
    wire       butterfly  = pos[LOG_D];
    wire [8:0] slot       = pos & SLOT_MASK;
    wire       emit       = draining || (take_input && pos >= D);

    always @(posedge clk) begin
        if (!resetn) begin
            pos      <= 9'd0;
            draining <= 1'b0;
        end
        else if (draining) begin
            if (pos == SLOT_MASK) begin
                pos      <= 9'd0;
                draining <= 1'b0;
            end
            else begin
                pos <= pos + 1'b1;
            end
        end
        else if (take_input) begin
            if (pos == last) begin
                pos      <= 9'd0;
                draining <= 1'b1;
            end
            else begin
                pos <= pos + 1'b1;
            end
        end
    end

    // 2. 异步读取旧值，在时钟上升沿写回同一地址。
    // 每组前 D 拍存 A，同时送出上一组的差值。首组没有旧差值，由 emit 屏蔽。
    // 每组后 D 拍送出 (A+B)/2，写回 (A-B)/2。排空期间只读。
    (* ram_style = "distributed" *) reg [287:0] delay_mem [0:D-1];
    wire [287:0] previous = delay_mem[slot];
    wire [287:0] feedback;
    wire [287:0] selected;

    always @(posedge clk) begin
        if (take_input)
            delay_mem[slot] <= feedback;
    end

    genvar p;
    generate
        for (p = 0; p < 8; p = p + 1) begin : butterfly_lane
            // 存 A 时低位补 0，Q2.15 转为 Q2.16。参与蝶形时取回原来的 17 位。
            wire signed [16:0] ar = previous[36*p+1  +: 17];
            wire signed [16:0] ai = previous[36*p+19 +: 17];
            wire signed [16:0] br = in_data [34*p    +: 17];
            wire signed [16:0] bi = in_data [34*p+17 +: 17];

            // 18 位和、差按 Q2.16 解释，恰好完成 /2，保留最低位直到旋转结束。
            wire signed [17:0] sum_r  = ar + br;
            wire signed [17:0] sum_i  = ai + bi;
            wire signed [17:0] diff_r = ar - br;
            wire signed [17:0] diff_i = ai - bi;

            assign feedback[36*p +: 36] = butterfly
                ? {diff_i, diff_r} : {bi, 1'b0, br, 1'b0};
            assign selected[36*p +: 36] = butterfly
                ? {sum_i, sum_r} : previous[36*p +: 36];
        end
    endgenerate

    // 3. 旋转后从 31 位小数截到 15 位，超出 Q2.15 范围时饱和。
    function automatic signed [16:0] to_q2_15;
        input signed [35:0] value;
        begin
            if (value[35:33] != {3{value[32]}})
                to_q2_15 = value[35] ? 17'sh10000 : 17'sh0ffff;
            else
                to_q2_15 = value[32:16];
        end
    endfunction

    generate
        if (LOG_D >= 2) begin : general_rotation
            // W_(2D)^slot = W_512^(slot * 256/D)。和值乘精确的 +1。
            wire [7:0] phase = butterfly ? 8'd0 : (slot[7:0] << (8 - LOG_D));
            wire signed [16:0] wr, wi;
            fft_sdf_twiddle u_twiddle (
                .clk   (clk),
                .en    (emit),
                .phase (phase),
                .wr    (wr),
                .wi    (wi)
            );

            // emit 到 out_valid 共 3 拍，依次完成查表、四个实乘、复数加减。
            reg [2:0] valid_pipe;
            always @(posedge clk) begin
                if (!resetn)
                    valid_pipe <= 3'b000;
                else
                    valid_pipe <= {valid_pipe[1:0], emit};
            end
            assign out_valid = valid_pipe[2];

            for (p = 0; p < 8; p = p + 1) begin : rotate_lane
                reg signed [17:0] xr, xi;
                reg signed [34:0] rr, ii, ri, ir;
                wire signed [35:0] real_sum = rr - ii;
                wire signed [35:0] imag_sum = ri + ir;
                reg [33:0] result;

                always @(posedge clk) begin
                    if (emit) begin
                        xr <= selected[36*p    +: 18];
                        xi <= selected[36*p+18 +: 18];
                    end
                    if (valid_pipe[0]) begin
                        rr <= xr * wr;
                        ii <= xi * wi;
                        ri <= xr * wi;
                        ir <= xi * wr;
                    end
                    if (valid_pipe[1])
                        result <= {to_q2_15(imag_sum), to_q2_15(real_sum)};
                end
                assign out_data[34*p +: 34] = result;
            end
        end
        else begin : simple_rotation
            // D=1 只需直通。D=2 仅差值的 slot=1 需要乘 -j，即 (re,im) -> (im,-re)。
            wire minus_j = (LOG_D == 1) && !butterfly && slot[0];
            reg valid_q;
            always @(posedge clk) begin
                if (!resetn)
                    valid_q <= 1'b0;
                else
                    valid_q <= emit;
            end
            assign out_valid = valid_q;

            for (p = 0; p < 8; p = p + 1) begin : rotate_lane
                wire signed [17:0] xr = selected[36*p    +: 18];
                wire signed [17:0] xi = selected[36*p+18 +: 18];
                wire signed [17:0] neg_r = -xr;
                reg [33:0] result;

                always @(posedge clk) begin
                    if (emit)
                        result <= minus_j ? {neg_r[17:1], xi[17:1]}
                                          : {xi[17:1],    xr[17:1]};
                end
                assign out_data[34*p +: 34] = result;
            end
        end
    endgenerate
endmodule

// SDF 最大子变换为 4096/8 = 512 点，只用到 W_512 的前半周。
// 每级每拍查一组系数，8 路共享。用 17 位有符号数精确表示 +1 和 -1。
module fft_sdf_twiddle (
    input  wire               clk,
    input  wire               en,
    input  wire [7:0]         phase,
    output reg signed [16:0]  wr,
    output reg signed [16:0]  wi
);
    // 四分之一周期的无符号幅值。表项为 round(32768 * sin(pi * i / 256))。
    function automatic [15:0] sin_q15;
        input [7:0] i;
        begin
            case (i)
                8'd0  : sin_q15 = 16'h0000;
                8'd1  : sin_q15 = 16'h0192;
                8'd2  : sin_q15 = 16'h0324;
                8'd3  : sin_q15 = 16'h04b6;
                8'd4  : sin_q15 = 16'h0648;
                8'd5  : sin_q15 = 16'h07d9;
                8'd6  : sin_q15 = 16'h096b;
                8'd7  : sin_q15 = 16'h0afb;
                8'd8  : sin_q15 = 16'h0c8c;
                8'd9  : sin_q15 = 16'h0e1c;
                8'd10 : sin_q15 = 16'h0fab;
                8'd11 : sin_q15 = 16'h113a;
                8'd12 : sin_q15 = 16'h12c8;
                8'd13 : sin_q15 = 16'h1455;
                8'd14 : sin_q15 = 16'h15e2;
                8'd15 : sin_q15 = 16'h176e;
                8'd16 : sin_q15 = 16'h18f9;
                8'd17 : sin_q15 = 16'h1a83;
                8'd18 : sin_q15 = 16'h1c0c;
                8'd19 : sin_q15 = 16'h1d93;
                8'd20 : sin_q15 = 16'h1f1a;
                8'd21 : sin_q15 = 16'h209f;
                8'd22 : sin_q15 = 16'h2224;
                8'd23 : sin_q15 = 16'h23a7;
                8'd24 : sin_q15 = 16'h2528;
                8'd25 : sin_q15 = 16'h26a8;
                8'd26 : sin_q15 = 16'h2827;
                8'd27 : sin_q15 = 16'h29a4;
                8'd28 : sin_q15 = 16'h2b1f;
                8'd29 : sin_q15 = 16'h2c99;
                8'd30 : sin_q15 = 16'h2e11;
                8'd31 : sin_q15 = 16'h2f87;
                8'd32 : sin_q15 = 16'h30fc;
                8'd33 : sin_q15 = 16'h326e;
                8'd34 : sin_q15 = 16'h33df;
                8'd35 : sin_q15 = 16'h354e;
                8'd36 : sin_q15 = 16'h36ba;
                8'd37 : sin_q15 = 16'h3825;
                8'd38 : sin_q15 = 16'h398d;
                8'd39 : sin_q15 = 16'h3af3;
                8'd40 : sin_q15 = 16'h3c57;
                8'd41 : sin_q15 = 16'h3db8;
                8'd42 : sin_q15 = 16'h3f17;
                8'd43 : sin_q15 = 16'h4074;
                8'd44 : sin_q15 = 16'h41ce;
                8'd45 : sin_q15 = 16'h4326;
                8'd46 : sin_q15 = 16'h447b;
                8'd47 : sin_q15 = 16'h45cd;
                8'd48 : sin_q15 = 16'h471d;
                8'd49 : sin_q15 = 16'h486a;
                8'd50 : sin_q15 = 16'h49b4;
                8'd51 : sin_q15 = 16'h4afb;
                8'd52 : sin_q15 = 16'h4c40;
                8'd53 : sin_q15 = 16'h4d81;
                8'd54 : sin_q15 = 16'h4ec0;
                8'd55 : sin_q15 = 16'h4ffb;
                8'd56 : sin_q15 = 16'h5134;
                8'd57 : sin_q15 = 16'h5269;
                8'd58 : sin_q15 = 16'h539b;
                8'd59 : sin_q15 = 16'h54ca;
                8'd60 : sin_q15 = 16'h55f6;
                8'd61 : sin_q15 = 16'h571e;
                8'd62 : sin_q15 = 16'h5843;
                8'd63 : sin_q15 = 16'h5964;
                8'd64 : sin_q15 = 16'h5a82;
                8'd65 : sin_q15 = 16'h5b9d;
                8'd66 : sin_q15 = 16'h5cb4;
                8'd67 : sin_q15 = 16'h5dc8;
                8'd68 : sin_q15 = 16'h5ed7;
                8'd69 : sin_q15 = 16'h5fe4;
                8'd70 : sin_q15 = 16'h60ec;
                8'd71 : sin_q15 = 16'h61f1;
                8'd72 : sin_q15 = 16'h62f2;
                8'd73 : sin_q15 = 16'h63ef;
                8'd74 : sin_q15 = 16'h64e9;
                8'd75 : sin_q15 = 16'h65de;
                8'd76 : sin_q15 = 16'h66d0;
                8'd77 : sin_q15 = 16'h67bd;
                8'd78 : sin_q15 = 16'h68a7;
                8'd79 : sin_q15 = 16'h698c;
                8'd80 : sin_q15 = 16'h6a6e;
                8'd81 : sin_q15 = 16'h6b4b;
                8'd82 : sin_q15 = 16'h6c24;
                8'd83 : sin_q15 = 16'h6cf9;
                8'd84 : sin_q15 = 16'h6dca;
                8'd85 : sin_q15 = 16'h6e97;
                8'd86 : sin_q15 = 16'h6f5f;
                8'd87 : sin_q15 = 16'h7023;
                8'd88 : sin_q15 = 16'h70e3;
                8'd89 : sin_q15 = 16'h719e;
                8'd90 : sin_q15 = 16'h7255;
                8'd91 : sin_q15 = 16'h7308;
                8'd92 : sin_q15 = 16'h73b6;
                8'd93 : sin_q15 = 16'h7460;
                8'd94 : sin_q15 = 16'h7505;
                8'd95 : sin_q15 = 16'h75a6;
                8'd96 : sin_q15 = 16'h7642;
                8'd97 : sin_q15 = 16'h76d9;
                8'd98 : sin_q15 = 16'h776c;
                8'd99 : sin_q15 = 16'h77fb;
                8'd100: sin_q15 = 16'h7885;
                8'd101: sin_q15 = 16'h790a;
                8'd102: sin_q15 = 16'h798a;
                8'd103: sin_q15 = 16'h7a06;
                8'd104: sin_q15 = 16'h7a7d;
                8'd105: sin_q15 = 16'h7aef;
                8'd106: sin_q15 = 16'h7b5d;
                8'd107: sin_q15 = 16'h7bc6;
                8'd108: sin_q15 = 16'h7c2a;
                8'd109: sin_q15 = 16'h7c89;
                8'd110: sin_q15 = 16'h7ce4;
                8'd111: sin_q15 = 16'h7d3a;
                8'd112: sin_q15 = 16'h7d8a;
                8'd113: sin_q15 = 16'h7dd6;
                8'd114: sin_q15 = 16'h7e1e;
                8'd115: sin_q15 = 16'h7e60;
                8'd116: sin_q15 = 16'h7e9d;
                8'd117: sin_q15 = 16'h7ed6;
                8'd118: sin_q15 = 16'h7f0a;
                8'd119: sin_q15 = 16'h7f38;
                8'd120: sin_q15 = 16'h7f62;
                8'd121: sin_q15 = 16'h7f87;
                8'd122: sin_q15 = 16'h7fa7;
                8'd123: sin_q15 = 16'h7fc2;
                8'd124: sin_q15 = 16'h7fd9;
                8'd125: sin_q15 = 16'h7fea;
                8'd126: sin_q15 = 16'h7ff6;
                8'd127: sin_q15 = 16'h7ffe;
                8'd128: sin_q15 = 16'h8000;
                default: sin_q15 = 16'd0;
            endcase
        end
    endfunction

    wire [7:0] index_q = {1'b0, phase[6:0]};
    wire signed [16:0] s = {1'b0, sin_q15(index_q)};
    wire signed [16:0] c = {1'b0, sin_q15(8'd128 - index_q)};

    always @(posedge clk) begin
        if (en) begin
            wr <= phase[7] ? -s :  c;
            wi <= phase[7] ? -c : -s;
        end
    end
endmodule
