`timescale 1 ns / 1 ps

module fft8_stream (
    input  wire         clk,
    input  wire         resetn,

    input  wire         in_valid,
    input  wire         mode4,
    input  wire [8:0]   column,
    input  wire [255:0] in_data,

    output wire         out_valid,
    output wire [8:0]   out_column,
    output wire [255:0] out_data
);

    wire [127:0] fft4_in  [0:1];
    wire [127:0] fft4_out [0:1];

    wire [255:0] merged;

    assign fft4_in[0] = mode4 ? in_data[127:0] : {in_data[223:192], in_data[159:128], in_data[95:64],  in_data[31:0]};
    assign fft4_in[1] = {in_data[255:224], in_data[191:160], in_data[127:96], in_data[63:32]};

    reg [1:0] valid_pipe;
    reg [1:0] mode4_pipe;

    reg [8:0] column_s1;
    reg [8:0] column_s2;

    reg [127:0] fft4_s2;

    always @(posedge clk) begin
        if (!resetn) begin
            valid_pipe <= 2'b00;
            mode4_pipe <= 2'b00;
            column_s1 <= 9'd0;
            column_s2 <= 9'd0;
            fft4_s2 <= 128'd0;
        end
        else begin
            valid_pipe <= {valid_pipe[0], in_valid};
            mode4_pipe <= {mode4_pipe[0], mode4};
            column_s1 <= column;
            column_s2 <= column_s1;
            fft4_s2 <= fft4_out[0];
        end
    end
    assign out_valid = valid_pipe[1];
    assign out_column = column_s2;
    assign out_data = mode4_pipe[1] ? {128'd0, fft4_s2} : merged;

    genvar g;
    generate
        for (g = 0; g < 2; g = g + 1) begin : gen_fft4

            fft4_dit4 u_fft4 (
                .clk(clk),
                .rst_n(resetn),

                .data0_in_real(fft4_in[g][15:0]),
                .data0_in_imag(fft4_in[g][31:16]),
                .data1_in_real(fft4_in[g][47:32]),
                .data1_in_imag(fft4_in[g][63:48]),
                .data2_in_real(fft4_in[g][79:64]),
                .data2_in_imag(fft4_in[g][95:80]),
                .data3_in_real(fft4_in[g][111:96]),
                .data3_in_imag(fft4_in[g][127:112]),
                .data0_out_real(fft4_out[g][15:0]),
                .data0_out_imag(fft4_out[g][31:16]),
                .data1_out_real(fft4_out[g][47:32]),
                .data1_out_imag(fft4_out[g][63:48]),
                .data2_out_real(fft4_out[g][79:64]),
                .data2_out_imag(fft4_out[g][95:80]),
                .data3_out_real(fft4_out[g][111:96]),
                .data3_out_imag(fft4_out[g][127:112])
            );

        end
    endgenerate

    fft8_dit2 u_merge (
        .clk(clk),
        .rst_n(resetn),
        .e0_in_real(fft4_out[0][15:0]),
        .e0_in_imag(fft4_out[0][31:16]),
        .e1_in_real(fft4_out[0][47:32]),
        .e1_in_imag(fft4_out[0][63:48]),
        .e2_in_real(fft4_out[0][79:64]),
        .e2_in_imag(fft4_out[0][95:80]),
        .e3_in_real(fft4_out[0][111:96]),
        .e3_in_imag(fft4_out[0][127:112]),
        .o0_in_real(fft4_out[1][15:0]),
        .o0_in_imag(fft4_out[1][31:16]),
        .o1_in_real(fft4_out[1][47:32]),
        .o1_in_imag(fft4_out[1][63:48]),
        .o2_in_real(fft4_out[1][79:64]),
        .o2_in_imag(fft4_out[1][95:80]),
        .o3_in_real(fft4_out[1][111:96]),
        .o3_in_imag(fft4_out[1][127:112]),
        .data0_out_real(merged[15:0]),
        .data0_out_imag(merged[31:16]),
        .data1_out_real(merged[47:32]),
        .data1_out_imag(merged[63:48]),
        .data2_out_real(merged[79:64]),
        .data2_out_imag(merged[95:80]),
        .data3_out_real(merged[111:96]),
        .data3_out_imag(merged[127:112]),
        .data4_out_real(merged[143:128]),
        .data4_out_imag(merged[159:144]),
        .data5_out_real(merged[175:160]),
        .data5_out_imag(merged[191:176]),
        .data6_out_real(merged[207:192]),
        .data6_out_imag(merged[223:208]),
        .data7_out_real(merged[239:224]),
        .data7_out_imag(merged[255:240])
    );
endmodule