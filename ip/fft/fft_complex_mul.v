`timescale 1 ns / 1 ps

module fft_complex_mul (
    input  wire clk,
    input  wire resetn,

    input  wire in_valid,

    input  wire signed [15:0] xr,
    input  wire signed [15:0] xi,
    input  wire signed [15:0] wr,
    input  wire signed [15:0] wi,

    output wire out_valid,
    output reg  signed [16:0] yr,
    output reg  signed [16:0] yi
);
    `include "common_func.vh"

    reg signed [31:0] rr;
    reg signed [31:0] ii;
    reg signed [31:0] ri;
    reg signed [31:0] ir;

    always @(posedge clk) begin
        if (in_valid) begin
            rr <= xr * wr;
            ii <= xi * wi;
            ri <= xr * wi;
            ir <= xi * wr;
        end
    end

    wire signed [32:0] real_sum = rr - ii;
    wire signed [32:0] imag_sum = ri + ir;
    reg [1:0] valid_pipe;
    always @(posedge clk) begin
        if (!resetn) begin
            valid_pipe <= 2'b00;
            yr <= 17'd0;
            yi <= 17'd0;
        end
        else begin
            valid_pipe <= {valid_pipe[0], in_valid};
            if (valid_pipe[0]) begin
                yr <= sum33_to_w17(real_sum);
                yi <= sum33_to_w17(imag_sum);
            end
        end
    end
    assign out_valid = valid_pipe[1];
endmodule