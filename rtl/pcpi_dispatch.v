`timescale 1 ns / 1 ps

module pcpi_dispatch#(
    //由于指令中只拿出了4位来表示指数，最大数为15，MAX_N需不超过 2**15 = 32768
    // 现在硬件实现只写到1024
    //MAX_N的值必须是2的幂次方
    parameter integer MAX_N = 1024,
    parameter integer MAX_N_bit = $clog2(MAX_N)
)(
    input clk, resetn,

    input             pcpi_valid,
	input      [31:0] pcpi_insn,
	input      [31:0] pcpi_rs1,
	input      [31:0] pcpi_rs2,
	output            pcpi_wr,
	output     [31:0] pcpi_rd,
	output reg        pcpi_wait,
	output reg        pcpi_ready,//只有一个周期为1是否符合约定？

    output     [7:0]  sram_en,//本拍是否访问SRAM
    output reg [3:0]  sram_we,//4个字节的写使能
    output reg [13:0] sram_addr,//要访问的字下标。SRAM总大小64KiB
    output     [255:0] sram_wdata,
    input      [255:0] sram_rdata
);
    assign pcpi_rd = 32'd0;
    assign pcpi_wr = 1'b0;

    // reg instr_fft_32, instr_fft_16;
    // wire instr_any_fft = |{instr_fft_32, instr_fft_16};
    //wire instr_any_fft = |pcpi_insn[28:25]; 不能这样写，忽略了pcpi_valid信号
    reg instr_any_fft;
    reg pcpi_wait_q;
    reg [MAX_N_bit:0] fft_n;
	wire fft_start = pcpi_wait & !pcpi_wait_q;

    //译码单元
	always @(posedge clk) begin
		// instr_fft_32 <= 0;
		// instr_fft_16 <= 0;
        instr_any_fft <= 0;

		if (resetn && pcpi_valid && pcpi_insn[6:0] == 7'b0101011 && pcpi_insn[31:29] == 3'b010 && pcpi_insn[14:12] == 3'b000) begin
			// case (pcpi_insn[28:25])
			// 	4'b0101: instr_fft_32 <= 1;
			// 	4'b0100: instr_fft_16 <= 1;
			// endcase
            if(pcpi_insn[28:25] >= 4'd2 && pcpi_insn[28:25] <= MAX_N_bit) begin
                fft_n <= 32'd1 << pcpi_insn[28:25];
                instr_any_fft <= 1;
            end
		end
	end

    always @(posedge clk) begin
        if (!resetn) begin
            pcpi_wait <= 0;
            pcpi_wait_q <= 0;
        end else begin
            pcpi_wait <= instr_any_fft;
            pcpi_wait_q <= pcpi_wait;
        end
    end

    reg [MAX_N_bit-1:0] fft_counter;
    reg fft_waiting;
    reg [31:0] fft_in [0:MAX_N-1];
    wire [31:0] fft_out [0:MAX_N-1];

    reg read_sram_en, write_sram_en, read_valid;
    assign sram_en = read_sram_en | write_sram_en;

    //读SRAM，用于FFT计算
    always @(posedge clk) begin//给它地址，下一拍才能读到你要的数据，所以地址要比数据早1拍
        if (resetn && read_valid) begin
            fft_in[fft_counter] <= sram_rdata;
        end
    end

    always @(posedge clk) begin
        if (!resetn) begin
            read_valid <= 0;
        end
        else begin
            read_valid <= read_sram_en;
        end
    end

    reg fft_compute_start, fft_finish;
    wire fft_result_valid;
    reg [13:0] output_sram_addr;

    //控制逻辑
    reg [1:0] FFT_STATE, FFT_NEXT;
    localparam IDLE = 2'b00;
    localparam READ = 2'b01;
    localparam WRITE = 2'b10;
    localparam ACK = 2'b11;

    // 次态组合逻辑 ///今天学到非常棒的这一招：时序逻辑里面用作条件判断的是组合逻辑信号！
    always @(*) begin
        FFT_NEXT = FFT_STATE;            // 默认保持
        case (FFT_STATE)
            IDLE:        if (fft_start) FFT_NEXT = READ_BEGIN;
            READ_BEGIN:  FFT_NEXT = READ_MIDDLE;
            READ_MIDDLE: if (fft_counter == fft_n - 2) FFT_NEXT = READ_END;
            READ_END:    FFT_NEXT = COMPUTE_START;
            COMPUTE_START: FFT_NEXT = COMPUTE_MIDDLE;
            COMPUTE_MIDDLE: if(fft_result_valid) FFT_NEXT = COMPUTE_END;
            COMPUTE_END: FFT_NEXT = WRITE_MIDDLE;
            WRITE_MIDDLE:if (fft_counter == fft_n - 1) FFT_NEXT = WRITE_END;
            WRITE_END:   FFT_NEXT = IDLE;
            default:     FFT_NEXT = IDLE;
        endcase
    end

    // 状态寄存器
    always @(posedge clk) begin
        if (!resetn) FFT_STATE <= IDLE;
        else         FFT_STATE <= FFT_NEXT;
    end

    // 动作逻辑：基于 next_state（或 next_state 与当前 state 结合）
    always @(posedge clk) begin
        if (!resetn) begin
            read_sram_en  <= 0;
            write_sram_en <= 0;
            sram_we       <= 4'b0000;
            fft_compute_start <= 0;
            fft_finish <= 0;
        end
        else begin
            case (FFT_NEXT)
                IDLE:begin
                    sram_addr        <= pcpi_rs1[15:2];
                    read_sram_en     <= instr_any_fft & !pcpi_wait;
                    fft_counter      <= 0;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                READ_BEGIN: begin
                    read_sram_en <= 1;
                    sram_addr <= sram_addr + 1;
                    fft_counter <= 0;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                READ_MIDDLE: begin
                    read_sram_en <= 1;
                    sram_addr <= sram_addr + 1;
                    fft_counter <= fft_counter + 1;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                READ_END:begin
                    read_sram_en <= 0;
                    sram_addr <= 14'd0;
                    fft_counter <= fft_counter + 1;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                COMPUTE_START:begin
                    read_sram_en <= 0;
                    sram_addr <= 14'd0;
                    fft_counter <= 0;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 1;
                    fft_finish <= 0;
                end
                COMPUTE_MIDDLE:begin
                    read_sram_en <= 0;
                    sram_addr <= 14'd0;
                    fft_counter <= 0;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                COMPUTE_END:begin
                    read_sram_en <= 0;
                    sram_addr <= pcpi_rs2[15:2];
                    fft_counter <= 0;
                    write_sram_en    <= 1;
                    sram_we          <= 4'b1111;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                WRITE_MIDDLE:begin
                    read_sram_en <= 0;
                    sram_addr <= sram_addr + 1;
                    fft_counter <= fft_counter + 1;
                    write_sram_en    <= 1;
                    sram_we          <= 4'b1111;
                    fft_compute_start <= 0;
                    fft_finish <= 0;
                end
                WRITE_END:begin
                    read_sram_en <= 0;
                    sram_addr <= 14'd0;
                    fft_counter <= 0;
                    write_sram_en    <= 0;
                    sram_we          <= 4'b0000;
                    fft_compute_start <= 0;
                    fft_finish <= 1;
                end
            endcase
        end
    end

    //写SRAM，用于保存FFT计算结果
    assign sram_wdata = fft_out[fft_counter];

    wire [32*MAX_N-1:0] fft_in_bus;
    wire [32*MAX_N-1:0] fft_out_bus;

    genvar sample;
    generate
        for (sample = 0; sample < MAX_N; sample = sample + 1) begin : frame_wiring
            assign fft_in_bus[32*sample +: 32] = fft_in[sample];
            assign fft_out[sample] = fft_out_bus[32*sample +: 32];
        end
    endgenerate

    fft_top #(.MAX_N(MAX_N), .MAX_N_bit(MAX_N_bit)) fft_top_inst1
        (
        .clk(clk),
        .rst_n(resetn),
        .N(fft_n),
        .start(fft_compute_start),
        .data_in(fft_in_bus),
        .data_out(fft_out_bus),
        .result_valid(fft_result_valid)
    );

	always @(posedge clk) begin
		//pcpi_wr <= 0;只有后续有需要时，在这里加
		pcpi_ready <= 0;
		if (fft_finish && resetn) begin
			//pcpi_wr <= 1;
			pcpi_ready <= 1;
		end
	end

endmodule