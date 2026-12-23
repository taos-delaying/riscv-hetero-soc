`timescale 1 ns / 1 ps

// 16384 words x 32 bits = 64 KiB; both ports use WORD addresses.
// Synchronous read: an enabled rising edge samples the address and updates
// rdata after that edge. rdata holds its value while the port is disabled.
// Write masks select individual byte lanes; zero means a read-only access.
//
// This is an FPGA RAM inference model, not an ASIC SRAM macro instance.
// Neither the array nor read-output registers are reset.
// Keep CPU code/stack and FFT buffers separate. Simultaneous accesses to the
// same word on different ports, with either port writing, are not supported.
module soc_sram_dp #(
    parameter INIT_FILE = ""
) (
    input  wire        clk,
    input  wire        a_en,
    input  wire [ 3:0] a_we,
    input  wire [13:0] a_addr,
    input  wire [31:0] a_wdata,
    output wire [31:0] a_rdata,
    input  wire [ 7:0] b_en,//表示8个lane的访存使能，是lane顺序，而非bank顺序
    input  wire [ 3:0] b_we,
    input  wire [13:0] b_addr,//为防止sram地址越界，要求b_addr <= 14'b11111111111000 即16376(8个Lane全部使能时)
    input  wire [255:0] b_wdata,
    output wire [255:0] b_rdata
);

    wire [2:0] a_first_bank = a_addr[2:0];
    wire [2:0] b_first_bank = b_addr[2:0];//可以任意起始字地址开始访问
    reg  [2:0] a_first_bank_q,b_first_bank_q;
    wire [10:0] a_first_row = a_addr[13:3];
    wire [10:0] b_first_row = b_addr[13:3];

    wire [31:0] a_rdata_bank [0:7];
    wire [31:0] b_rdata_bank [0:7];

    genvar k;
    generate
        for (k = 0; k < 8; k = k + 1) begin : bank//这里k表示bank编号
            (* ram_style = "block" *) reg [31:0] mem [0:2047];

            if (INIT_FILE != "") begin : init
                reg [31:0] image [0:16383];
                integer r;
                initial begin
                    $readmemh(INIT_FILE, image);
                    for (r = 0; r < 2048; r = r + 1) begin
                        mem[r] = image[8*r+k];
                    end
                end
            end

            reg [31:0] qa,qb;
            wire [10:0] b_row = (k < b_first_bank) ? (b_first_row + 1) : b_first_row;
            wire [2:0] lane_id = k - b_first_bank;
            wire [31:0] b_word_data = b_wdata[32*lane_id +: 32];

            always @(posedge clk) begin
                if (a_en && a_first_bank == k) begin
                    if (a_we[0]) mem[a_first_row][ 7: 0] <= a_wdata[ 7: 0];
                    if (a_we[1]) mem[a_first_row][15: 8] <= a_wdata[15: 8];
                    if (a_we[2]) mem[a_first_row][23:16] <= a_wdata[23:16];
                    if (a_we[3]) mem[a_first_row][31:24] <= a_wdata[31:24];
                    qa <= mem[a_first_row];
                end
            end
            assign a_rdata_bank[k] = qa;

            always @(posedge clk) begin
                if (b_en[lane_id]) begin
                    if (b_we[0]) mem[b_row][ 7: 0] <= b_word_data[ 7: 0];
                    if (b_we[1]) mem[b_row][15: 8] <= b_word_data[15: 8];
                    if (b_we[2]) mem[b_row][23:16] <= b_word_data[23:16];
                    if (b_we[3]) mem[b_row][31:24] <= b_word_data[31:24];
                    qb <= mem[b_row];
                end
            end
            assign b_rdata_bank[k] = qb;
        end

    endgenerate

    genvar j;
    generate
        for (j = 0; j < 8; j = j + 1) begin : lane//这里j表示lane编号
            wire [2:0] read_bank = j + b_first_bank_q;
            assign b_rdata[32*j+:32] = b_rdata_bank[read_bank];//未使能的lane可能也会放进去，但是只有 FFT4 存在部分 Lane 未使能的情况，所以不怎么影响
        end
    endgenerate

    always @(posedge clk) begin
        if (a_en)  a_first_bank_q <= a_first_bank;
        if (|b_en) b_first_bank_q <= b_first_bank;
    end
    assign a_rdata = a_rdata_bank[a_first_bank_q];

endmodule
