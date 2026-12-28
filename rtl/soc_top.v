`timescale 1 ns / 1 ps

// CPU and FFT share 64 KiB of synchronous, true-dual-port memory.
// CPU byte addresses: 0x0000_0000 through 0x0000_ffff.
// The existing dispatcher supplies 14-bit word addresses on memory port B.
module soc_top #(
    parameter MEM_INIT_FILE = "",
    parameter [31:0] PROGADDR_RESET = 32'h0000_0000,
    parameter [31:0] STACKADDR = 32'h0001_0000
) (
    input  wire clk,
    input  wire resetn,
    output wire trap,
    output wire mem_fault,
    output wire fft_done,
    output wire gemv_done,
    output wire gemv_error
);
    // Assert external reset across at least one rising clock edge.
    // Delay release so CPU, dispatcher and memory bridge share several reset
    // edges. In particular, this drains the dispatcher's decode/wait pipeline.
    reg [1:0] reset_release;
    always @(posedge clk) begin
        if (!resetn)
            reset_release <= 2'b00;
        else
            reset_release <= {reset_release[0], 1'b1};
    end
    wire system_resetn = resetn && reset_release[1];

    wire cpu_trap;
    wire        mem_valid;
    wire        mem_ready;
    wire [31:0] mem_addr;
    wire [31:0] mem_wdata;
    wire [ 3:0] mem_wstrb;
    wire [31:0] mem_rdata;

    wire        pcpi_valid;
    wire [31:0] pcpi_insn;
    wire [31:0] pcpi_rs1;
    wire [31:0] pcpi_rs2;
    wire        pcpi_wr;
    wire [31:0] pcpi_rd;
    wire        pcpi_wait;
    wire        pcpi_ready;

    wire [ 7:0] fft_sram_en;
    wire [ 3:0] fft_sram_we;
    wire [13:0] fft_sram_addr;
    wire [255:0] fft_sram_wdata;
    wire [255:0] b_rdata;

    wire [7:0]   gemv_sram_en;
    wire [3:0]   gemv_sram_we;
    wire [13:0]  gemv_sram_addr;
    wire [255:0] gemv_sram_wdata;

    // FFT PCPI
    wire        fft_wr;
    wire [31:0] fft_rd;
    wire        fft_wait;
    wire        fft_ready;

    // GEMV PCPI
    wire        gemv_wr;
    wire [31:0] gemv_rd;
    wire        gemv_wait;
    wire        gemv_ready;

    wire        gemv_active;
    
    assign pcpi_ready = gemv_active ? gemv_ready : fft_ready;
    assign pcpi_wait = gemv_active ? gemv_wait : fft_wait;
    assign pcpi_wr = gemv_active ? gemv_wr : fft_wr;
    assign pcpi_rd = gemv_active ? gemv_rd : fft_rd;

    picorv32_new #(
        .ENABLE_PCPI   (1),
        .PROGADDR_RESET(PROGADDR_RESET),
        .STACKADDR     (STACKADDR)
    ) cpu (
        .clk         (clk),
        .resetn      (system_resetn),
        .trap        (cpu_trap),

        .mem_valid   (mem_valid),
        .mem_instr   (),
        .mem_ready   (mem_ready),
        .mem_addr    (mem_addr),
        .mem_wdata   (mem_wdata),
        .mem_wstrb   (mem_wstrb),
        .mem_rdata   (mem_rdata),

        .mem_la_read (),
        .mem_la_write(),
        .mem_la_addr (),
        .mem_la_wdata(),
        .mem_la_wstrb(),

        .pcpi_valid  (pcpi_valid),
        .pcpi_insn   (pcpi_insn),
        .pcpi_rs1    (pcpi_rs1),
        .pcpi_rs2    (pcpi_rs2),
        .pcpi_wr     (pcpi_wr),
        .pcpi_rd     (pcpi_rd),
        .pcpi_wait   (pcpi_wait),
        .pcpi_ready  (pcpi_ready),

        .irq         (32'b0),
        .eoi         (),
        .trace_valid (),
        .trace_data  ()
    );

    pcpi_fft fft (
        .clk         (clk),
        .resetn      (system_resetn),
        .pcpi_valid  (pcpi_valid),
        .pcpi_insn   (pcpi_insn),
        .pcpi_rs1    (pcpi_rs1),
        .pcpi_rs2    (pcpi_rs2),
        .pcpi_wr     (fft_wr),
        .pcpi_rd     (fft_rd),
        .pcpi_wait   (fft_wait),
        .pcpi_ready  (fft_ready),
        .sram_en     (fft_sram_en),
        .sram_we     (fft_sram_we),
        .sram_addr   (fft_sram_addr),
        .sram_wdata  (fft_sram_wdata),
        .sram_rdata  (b_rdata)
    );

    pcpi_gemv gemv (
        .clk         (clk),
        .resetn      (system_resetn),
        .pcpi_valid  (pcpi_valid),
        .pcpi_insn   (pcpi_insn),
        .pcpi_rs1    (pcpi_rs1),
        .pcpi_rs2    (pcpi_rs2),
        .pcpi_wr     (gemv_wr),
        .pcpi_rd     (gemv_rd),
        .pcpi_wait   (gemv_wait),
        .pcpi_ready  (gemv_ready),
        .gemv_done   (gemv_done),
        .gemv_error  (gemv_error),
        .active      (gemv_active),
        .sram_en     (gemv_sram_en),
        .sram_we     (gemv_sram_we),
        .sram_addr   (gemv_sram_addr),
        .sram_wdata  (gemv_sram_wdata),
        .sram_rdata  (b_rdata)
    );

    // Native CPU valid/ready -> synchronous RAM port A.
    // Edge 1: RAM accepts a request and updates its registered read output;
    //         cpu_mem_pending becomes 1.
    // Edge 2: CPU samples ready/data. RAM is NOT enabled again for this request.
    // The CPU holds its request until the ready handshake, as required by its
    // native interface. Read data remains available through edge 2.
    reg cpu_mem_pending;
    reg cpu_mem_fault;
    wire cpu_addr_in_range = mem_addr[31:16] == 16'b0;
    wire cpu_mem_request = system_resetn && mem_valid &&
                           !cpu_mem_pending && !cpu_mem_fault;
    wire cpu_sram_en = cpu_mem_request && cpu_addr_in_range;

    always @(posedge clk) begin
        if (!system_resetn) begin
            cpu_mem_pending <= 1'b0;
            cpu_mem_fault <= 1'b0;
        end else begin
            cpu_mem_pending <= 1'b0;
            if (cpu_mem_request) begin
                if (cpu_addr_in_range)
                    cpu_mem_pending <= 1'b1;
                else
                    cpu_mem_fault <= 1'b1;
            end
        end
    end

    assign mem_ready = system_resetn && cpu_mem_pending && !cpu_mem_fault;
    assign mem_fault = cpu_mem_fault;
    // mem_fault is a system-level fault: an unmapped CPU request is left
    // unacknowledged until reset. It is not an exception injected into the CPU.
    assign trap = cpu_trap || cpu_mem_fault;
    assign fft_done = system_resetn && pcpi_valid && fft_ready;

    soc_sram_dp #(
        .INIT_FILE(MEM_INIT_FILE)
    ) sram (
        .clk    (clk),
        .a_en   (cpu_sram_en),
        .a_we   (mem_wstrb),
        .a_addr (mem_addr[15:2]),
        .a_wdata(mem_wdata),
        .a_rdata(mem_rdata),
        .b_en   (system_resetn ? (gemv_sram_en | fft_sram_en) : 8'b0),//如果将来改为非阻塞式架构，这里就必须重新设计仲裁逻辑
        .b_we   (gemv_active ? gemv_sram_we : fft_sram_we),
        .b_addr (gemv_active ? gemv_sram_addr : fft_sram_addr),
        .b_wdata(gemv_active ? gemv_sram_wdata : fft_sram_wdata),
        .b_rdata(b_rdata)//b_rdata相比于gemv_active晚了一拍
    );
endmodule
