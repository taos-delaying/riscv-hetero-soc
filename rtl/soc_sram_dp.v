`timescale 1 ns / 1 ps

// 64 KiB, interleaved by WORD address. Each physical bank has two ports.
// A: one CPU word. B: lane j accesses b_addr+j when b_en[j] is set.
// b_we is the byte mask shared by all enabled B lanes (zero for reads).
// Addresses need not be aligned to a bank group. Each enabled word must
// be in range. Simultaneous A/B accesses to the same word require two reads.
module soc_sram_dp #(
    parameter INIT_FILE = "",
    parameter integer BANKS = 4
) (
    input  wire                  clk,
    input  wire                  a_en,
    input  wire [3:0]            a_we,
    input  wire [13:0]           a_addr,
    input  wire [31:0]           a_wdata,
    output wire [31:0]           a_rdata,
    input  wire [BANKS-1:0]      b_en,
    input  wire [3:0]            b_we,
    input  wire [13:0]           b_addr,
    input  wire [32*BANKS-1:0]   b_wdata,
    output wire [32*BANKS-1:0]   b_rdata
);
    localparam integer WORDS = 16384;
    localparam integer ROWS = WORDS / BANKS;
    localparam integer SHIFT = $clog2(BANKS);
    localparam integer SEL_W = (BANKS == 1) ? 1 : SHIFT;
    localparam integer ROW_W = 14 - SHIFT;

    wire [SEL_W-1:0] a_bank = a_addr & (BANKS-1);
    wire [SEL_W-1:0] b_first = b_addr & (BANKS-1);
    wire [ROW_W-1:0] a_row = a_addr >> SHIFT;
    wire [ROW_W-1:0] b_base_row = b_addr >> SHIFT;
    reg  [SEL_W-1:0] a_bank_q, b_first_q;
    wire [31:0] a_data [0:BANKS-1];
    wire [31:0] b_data [0:BANKS-1];

    // The select bits must follow the registered BRAM outputs, even when
    // the next request immediately changes banks. No extra read cycle.
    always @(posedge clk) begin
        if (a_en)  a_bank_q  <= a_bank;
        if (|b_en) b_first_q <= b_first;
    end
    assign a_rdata = a_data[a_bank_q];

`ifndef SYNTHESIS
    initial begin
        if (BANKS < 1 || BANKS > 16 || (BANKS & (BANKS-1)) != 0)
            $fatal(1, "soc_sram_dp: BANKS must be 1, 2, 4, 8 or 16");
    end

    // Simulation backdoor for the existing linear HEX loader and scoreboards.
    // A variable index cannot select a generate scope in Verilog. Keep the
    // same bank/row layout in a 2-D array in simulation; no shadow copies.
    reg [31:0] sim_banks [0:BANKS-1][0:ROWS-1];
    function automatic [31:0] sim_read_word;
        input integer word_index;
        begin
            sim_read_word = sim_banks[word_index % BANKS][word_index / BANKS];
        end
    endfunction
    task automatic sim_write_word;
        input integer word_index;
        input [31:0] value;
        begin
            sim_banks[word_index % BANKS][word_index / BANKS] = value;
        end
    endtask
`endif

    genvar k;
    generate
        for (k = 0; k < BANKS; k = k + 1) begin : bank
            // For base word 55 and four banks, banks 3,0,1,2 supply lanes
            // 0,1,2,3. Banks before the first bank use the following row.
            localparam [SEL_W-1:0] ID = k;
            wire [SEL_W-1:0] lane = (ID - b_first) & (BANKS-1);
            wire [ROW_W-1:0] b_row = b_base_row + (ID < b_first);
            wire [31:0] wdata = b_wdata[32*lane +: 32];
            wire [SEL_W-1:0] read_bank = (b_first_q + ID) & (BANKS-1);
            reg [31:0] qa, qb;

            assign a_data[k] = qa;
            assign b_data[k] = qb;
            assign b_rdata[32*k +: 32] = b_data[read_bank];

            // Keep one conventional, one-dimensional dual-port RAM per
            // generate instance for synthesis. Both builds use the same RTL
            // below for initialization, addressing, byte enables and reads.
`ifdef SYNTHESIS
            (* ram_style = "block" *) reg [31:0] mem [0:ROWS-1];
`define SOC_SRAM_BANK_MEM mem
`else
`define SOC_SRAM_BANK_MEM sim_banks[k]
`endif
            if (INIT_FILE != "") begin : init
                reg [31:0] image [0:WORDS-1];
                integer r;
                initial begin
                    $readmemh(INIT_FILE, image);
                    for (r = 0; r < ROWS; r = r + 1)
                        `SOC_SRAM_BANK_MEM[r] = image[r*BANKS + k];
                end
            end

            always @(posedge clk) begin
                if (a_en && a_bank == ID) begin
                    if (a_we[0]) `SOC_SRAM_BANK_MEM[a_row][ 7: 0] <= a_wdata[ 7: 0];
                    if (a_we[1]) `SOC_SRAM_BANK_MEM[a_row][15: 8] <= a_wdata[15: 8];
                    if (a_we[2]) `SOC_SRAM_BANK_MEM[a_row][23:16] <= a_wdata[23:16];
                    if (a_we[3]) `SOC_SRAM_BANK_MEM[a_row][31:24] <= a_wdata[31:24];
                    qa <= `SOC_SRAM_BANK_MEM[a_row];
                end
            end

            always @(posedge clk) begin
                if (b_en[lane]) begin
                    if (b_we[0]) `SOC_SRAM_BANK_MEM[b_row][ 7: 0] <= wdata[ 7: 0];
                    if (b_we[1]) `SOC_SRAM_BANK_MEM[b_row][15: 8] <= wdata[15: 8];
                    if (b_we[2]) `SOC_SRAM_BANK_MEM[b_row][23:16] <= wdata[23:16];
                    if (b_we[3]) `SOC_SRAM_BANK_MEM[b_row][31:24] <= wdata[31:24];
                    qb <= `SOC_SRAM_BANK_MEM[b_row];
                end
            end
`undef SOC_SRAM_BANK_MEM
        end
    endgenerate
endmodule
