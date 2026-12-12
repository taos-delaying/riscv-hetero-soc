`timescale 1 ns / 1 ps

// Verilog-2001. Run with BANKS = 1, 2, 4, 8 or 16.
module tb_soc_sram_dp #(parameter integer BANKS = 4);
    localparam integer WORDS = 16384;
    localparam [BANKS-1:0] ALL = {BANKS{1'b1}};
    reg clk = 0;
    always #5 clk = ~clk;

    reg a_en = 0;
    reg [BANKS-1:0] b_en = 0;
    reg [3:0] a_we, b_we;
    reg [13:0] a_addr, b_addr;
    reg [31:0] a_wdata;
    reg [32*BANKS-1:0] b_wdata;
    wire [31:0] a_rdata;
    wire [32*BANKS-1:0] b_rdata;

    soc_sram_dp #(.BANKS(BANKS)) dut (
        .clk(clk),
        .a_en(a_en), .a_we(a_we), .a_addr(a_addr),
        .a_wdata(a_wdata), .a_rdata(a_rdata),
        .b_en(b_en), .b_we(b_we), .b_addr(b_addr),
        .b_wdata(b_wdata), .b_rdata(b_rdata)
    );

    // Flat word-addressed reference, independent of physical bank mapping.
    reg [31:0] model [0:WORDS-1];
    task check_word;
        input integer lane;  // -1 for CPU
        input integer addr;
        input [3:0] mask;
        input [31:0] data_in, data_out;
        integer k;
        begin
            if (mask == 0 && data_out !== model[addr]) begin
                $display("[SRAM FAIL] BANKS=%0d lane=%0d word=%0d got=%h expected=%h",
                         BANKS, lane, addr, data_out, model[addr]);
                $finish;
            end
            for (k = 0; k < 4; k = k + 1)
                if (mask[k])
                    model[addr][8*k +: 8] = data_in[8*k +: 8];
        end
    endtask

    task access_ports;
        input ae;
        input [13:0] aa;
        input [3:0] aw;
        input [31:0] ad;
        input [BANKS-1:0] be;
        input [13:0] ba;
        input [3:0] bw;
        input [31:0] seed;
        integer i;
        begin
            @(negedge clk);
            a_en = ae; a_addr = aa; a_we = aw; a_wdata = ad;
            b_en = be; b_addr = ba; b_we = bw;
            for (i = 0; i < BANKS; i = i + 1)
                b_wdata[32*i +: 32] = seed ^ (i * 32'h01010101);
            @(posedge clk);
            // Synchronous read selection must follow the sampled addresses.
            #1;
            a_addr = ~aa;
            b_addr = ba ^ 14'h0041;
            #1;
            if (ae)
                check_word(-1, aa, aw, ad, a_rdata);
            for (i = 0; i < BANKS; i = i + 1)
                if (be[i])
                    check_word(i, ba+i, bw, b_wdata[32*i +: 32], b_rdata[32*i +: 32]);
        end
    endtask

    integer n, base;
    initial begin
        // Fill every word, then exercise all CPU byte enables.
        for (n = 0; n < WORDS; n = n + 1)
            access_ports(1, n, 4'hf, 32'ha55a0000 ^ n, 0, 0, 0, 0);
        for (n = 0; n < 4; n = n + 1)
            access_ports(1, n, 1 << n, 32'h12345678, 0, 0, 0, 0);

        // Every start-bank rotation, including cross-row reads and writes.
        // CPU also uses the same banks, always at different word addresses.
        for (n = 0; n < BANKS; n = n + 1) begin
            base = 256 + n * (BANKS + 1);  // one guard word between vectors
            access_ports(1, 32+n, 4'hf, 32'h11223344 ^ n, ALL, n, 0, 0);
            access_ports(1, 64+n, 4'hf, n, ALL, base, 4'hf, 32'h87654321 ^ n);
            access_ports(1, 64+n, 0, 0, ALL, base, 0, 0);
            access_ports(1, 64+n, 0, 0, 1 << n, base, 4'h5, 32'hdeadbeef);
            access_ports(1, n, 0, 0, ALL, base, 0, 0);
        end

        // Disabled writes must not affect storage. Inactive tail lanes at
        // the top of memory must never wrap around and overwrite word zero.
        access_ports(0, 0, 4'hf, 0, 0, 128, 4'hf, 0);
        for (n = BANKS; n > 0; n = n - 1) begin
            access_ports(1, 0, 0, 0, ALL >> (BANKS-n), WORDS-n, 4'hf, 32'hcafe1200 + n);
            access_ports(1, 0, 0, 0, ALL >> (BANKS-n), WORDS-n, 0, 0);
        end

        // Back-to-back CPU reads check B-to-A visibility and every guard.
        for (n = 0; n < WORDS; n = n + 1)
            access_ports(1, n, 0, 0, 0, 0, 0, 0);
        $display("[SRAM PASS] BANKS=%0d", BANKS);
        $finish;
    end
endmodule
