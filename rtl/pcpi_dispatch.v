`timescale 1 ns / 1 ps

// 阻塞式 FFT 指令。PCPI 使用字节地址，SRAM 使用 32 位字地址。
// B 口每拍传输 BANKS 个连续样本，lane 0 对应 sram_addr。
module pcpi_dispatch #(
    parameter integer MAX_N = 1024,
    parameter integer MAX_N_bit = $clog2(MAX_N),
    parameter integer BANKS = 4
) (
    input  wire                  clk, resetn,
    input  wire                  pcpi_valid,
    input  wire [31:0]           pcpi_insn, pcpi_rs1, pcpi_rs2,
    output wire                  pcpi_wr,
    output wire [31:0]           pcpi_rd,
    output wire                  pcpi_wait, pcpi_ready,

    output wire [BANKS-1:0]      sram_en,
    output wire [3:0]            sram_we,
    output reg  [13:0]           sram_addr,
    output wire [32*BANKS-1:0]   sram_wdata,
    input  wire [32*BANKS-1:0]   sram_rdata
);
    localparam integer BEAT_BITS = 32 * BANKS;
    localparam integer GROUPS = (MAX_N + BANKS - 1) / BANKS;
    localparam integer INDEX_W = (GROUPS > 1) ? $clog2(GROUPS) : 1;

`ifndef SYNTHESIS
    initial begin
        if (BANKS < 1 || BANKS > 16 || (BANKS & (BANKS-1)) != 0)
            $fatal(1, "pcpi_dispatch: BANKS must be 1, 2, 4, 8 or 16");
        if (MAX_N < 4 || MAX_N > 1024 || (MAX_N & (MAX_N-1)) != 0 ||
            MAX_N_bit != $clog2(MAX_N))
            $fatal(1, "pcpi_dispatch: invalid MAX_N or MAX_N_bit");
    end
`endif

    // 保留 custom-1 编码。先用完整字节地址检查两段范围，再截取字地址。
    // 非法指令或越界缓冲区不接管 PCPI，不能让地址回绕并写到程序区。
    wire [3:0] exponent = pcpi_insn[28:25];
    wire [31:0] points = 32'd1 << exponent;
    wire [31:0] max_base = 32'd65536 - (points << 2);
    wire request = pcpi_valid && pcpi_insn[6:0] == 7'h2b &&
                   pcpi_insn[31:29] == 3'b010 && pcpi_insn[14:12] == 3'b000 &&
                   exponent >= 2 && exponent <= MAX_N_bit &&
                   pcpi_rs1[1:0] == 0 && pcpi_rs2[1:0] == 0 &&
                   pcpi_rs1 <= max_base && pcpi_rs2 <= max_base;

    localparam [3:0] IDLE    = 0, SETUP   = 1, READ   = 2,
                     DRAIN   = 3, LAUNCH  = 4, COMPUTE = 5,
                     WRITE   = 6, FINISH  = 7, ACK    = 8;
    reg [3:0] FFT_STATE;
    reg [MAX_N_bit:0] fft_n;
    reg [13:0] dst_word;
    reg [INDEX_W-1:0] group_index, last_group, response_group;
    reg [BANKS-1:0] lane_mask;
    reg read_valid;
    wire fft_compute_start = FFT_STATE == LAUNCH;
    wire fft_result_valid;
    wire reading = FFT_STATE == READ;
    wire writing = FFT_STATE == WRITE;

    assign pcpi_wr    = 1'b0;
    assign pcpi_rd    = 32'd0;
    assign pcpi_wait  = resetn && FFT_STATE != IDLE;
    assign pcpi_ready = resetn && FFT_STATE == ACK;
    assign sram_en = (resetn && (reading || writing)) ? lane_mask : {BANKS{1'b0}};
    assign sram_we = (resetn && writing) ? 4'hf : 4'h0;

    // 请求和读返回相差一拍。DRAIN 只接收最后一组，不再发读请求。
    reg [BEAT_BITS-1:0] fft_in [0:GROUPS-1];
    always @(posedge clk) begin
        if (!resetn) begin
            read_valid <= 1'b0;
            response_group <= 0;
        end else begin
            read_valid <= reading;
            if (reading)
                response_group <= group_index;
            if (read_valid)
                fft_in[response_group] <= sram_rdata;
        end
    end

    integer lane;
    always @(posedge clk) begin
        if (!resetn) begin
            FFT_STATE   <= IDLE;
            fft_n       <= 0;
            dst_word    <= 0;
            sram_addr   <= 0;
            group_index <= 0;
            last_group  <= 0;
            lane_mask   <= 0;
        end else begin
            case (FFT_STATE)
                IDLE: if (request) begin
                    fft_n     <= points[MAX_N_bit:0];
                    sram_addr <= pcpi_rs1[15:2];
                    dst_word  <= pcpi_rs2[15:2];
                    FFT_STATE <= SETUP;
                end
                SETUP: begin
                    // N 和 BANKS 均为 2 的幂。仅 N < BANKS 时需要屏蔽高位 lane。
                    // (N-1)/BANKS 是末组编号，N=4、BANKS=4 时为 0。
                    last_group  <= (fft_n - 1'b1) >> $clog2(BANKS);
                    group_index <= 0;
                    for (lane = 0; lane < BANKS; lane = lane + 1)
                        lane_mask[lane] <= lane < fft_n;
                    FFT_STATE <= READ;
                end
                READ, WRITE: begin
                    // SRAM 固定一拍接收，无反压。每个有效沿推进一整组。
                    if (group_index == last_group) begin
                        group_index <= 0;
                        FFT_STATE <= reading ? DRAIN : FINISH;
                    end else begin
                        group_index <= group_index + 1'b1;
                        sram_addr <= sram_addr + BANKS;
                    end
                end
                DRAIN: FFT_STATE <= LAUNCH;
                LAUNCH: FFT_STATE <= COMPUTE;
                COMPUTE: if (fft_result_valid) begin
                    sram_addr <= dst_word;
                    FFT_STATE <= WRITE;
                end
                // 最后一次写已进入 RAM。保持原有的写回至 PCPI 应答间隔。
                FINISH: FFT_STATE <= ACK;
                ACK:    FFT_STATE <= IDLE;
                default: FFT_STATE <= IDLE;
            endcase
        end
    end

    // 不改变 fft_top 的帧布局，样本 0 始终放在低 32 位。
    // GROUPS=1 且 MAX_N < BANKS 时，只连接有效的低 MAX_N 个样本。
    wire [BEAT_BITS*GROUPS-1:0] input_groups;
    wire [32*MAX_N-1:0] fft_out_bus;
    wire [BEAT_BITS*GROUPS-1:0] output_groups = fft_out_bus;
    genvar g;
    generate
        for (g = 0; g < GROUPS; g = g + 1) begin : frame_wiring
            assign input_groups[BEAT_BITS*g +: BEAT_BITS] = fft_in[g];
        end
    endgenerate
    assign sram_wdata = output_groups[BEAT_BITS*group_index +: BEAT_BITS];

    fft_top #(.MAX_N(MAX_N), .MAX_N_bit(MAX_N_bit)) fft_top_inst1 (
        .clk(clk),
        .rst_n(resetn),
        .N(fft_n),
        .start(fft_compute_start),
        .data_in(input_groups[32*MAX_N-1:0]),
        .data_out(fft_out_bus),
        .result_valid(fft_result_valid)
    );
endmodule
