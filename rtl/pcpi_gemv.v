module pcpi_gemv  (
    input  wire         clk,
    input  wire         resetn,

    input  wire         pcpi_valid,
    input  wire [31:0]  pcpi_insn,
    input  wire [31:0]  pcpi_rs1,
    input  wire [31:0]  pcpi_rs2,
    output wire         pcpi_wr,
    output wire [31:0]  pcpi_rd,
    output wire         pcpi_wait,
    output wire         pcpi_ready,
    output wire         active, //GEMV是否在处理SRAM数据
    output wire gemv_done,
    output wire gemv_error,

    output wire [7:0]   sram_en,
    output wire [3:0]   sram_we,
    output wire [13:0]  sram_addr,
    output wire [255:0] sram_wdata,
    input  wire [255:0] sram_rdata
);
    reg [2:0] STATE,NEXT_STATE;
    localparam IDLE = 3'b000;
    localparam FETCH = 3'b001;
    localparam CAPTURE = 3'b010;
    localparam ISSUE = 3'b011;
    localparam RUN = 3'b100;
    localparam REJECT = 3'b101;

    // 1. 指令译码与任务参数锁存
    wire is_gemv = (pcpi_insn[6:0]   == 7'b0101011) &&
                   (pcpi_insn[31:25] == 7'b0100000) &&
                   (pcpi_insn[14:12] == 3'b001);

    
    wire desc_addr_ok = (pcpi_rs1[31:16] == 0) && (pcpi_rs1[1:0] == 0) &&
                        (pcpi_rs1[15:2] <= 15'd16380);
    wire rs2_ok = pcpi_rs2[31:0] == 0;
    wire gemv_request = pcpi_valid && is_gemv;//后续再加&&
    wire args_ok      = desc_addr_ok && rs2_ok;


    wire [31:0] desc_a       = sram_rdata[31:0];
    wire [31:0] desc_x       = sram_rdata[63:32];
    wire [31:0] desc_y       = sram_rdata[95:64];

    wire [13:0] desc_rows    = sram_rdata[109:96];
    wire [11:0] desc_cols    = sram_rdata[121:110];
    wire [3:0]  desc_shift   = sram_rdata[125:122];
    wire        desc_complex = sram_rdata[126];
    wire        desc_conj    = sram_rdata[127];

    wire a_addr_ok = (desc_a[31:16] == 16'd0) &&
                 (desc_a[1:0]   == 2'd0);
    wire x_addr_ok = (desc_x[31:16] == 16'd0) &&
                 (desc_x[1:0]   == 2'd0);
    wire y_addr_ok = (desc_y[31:16] == 16'd0) &&
                 (desc_y[1:0]   == 2'd0);
    wire desc_ok = a_addr_ok && x_addr_ok && y_addr_ok && !desc_cols[11] && !desc_conj;

    reg [13:0] a_addr, x_addr, y_addr;
    reg [13:0] rows, cols;
    reg [3:0] shift;
    reg       is_complex,is_conj;

    wire [7:0]   core_en;
    wire [3:0]   core_we;
    wire [13:0]  core_addr;
    wire [255:0] core_wdata;
    wire cmd_valid = resetn && (STATE == ISSUE);
    wire cmd_ready;

    wire core_done;
    wire core_error;

    always @(*) begin
        NEXT_STATE = STATE;
        case(STATE)
            IDLE: if(gemv_request) NEXT_STATE = args_ok ? FETCH : REJECT;
            FETCH: NEXT_STATE = CAPTURE;
            CAPTURE: NEXT_STATE = desc_ok ? ISSUE : REJECT;
            ISSUE: if (cmd_ready) NEXT_STATE = RUN;
            RUN: if(core_done) NEXT_STATE = IDLE;
            REJECT: NEXT_STATE = IDLE;
            default: NEXT_STATE = IDLE;
        endcase
    end
    always @(posedge clk) begin
        if (!resetn) STATE <= IDLE;
        else         STATE <= NEXT_STATE;
    end

    always @(posedge clk) begin
        if (resetn && STATE == CAPTURE && desc_ok) begin
            a_addr <= desc_a[15:2];
            x_addr <= desc_x[15:2];
            y_addr <= desc_y[15:2];
            rows <= desc_rows;
            cols <= desc_cols[10:0];
            shift <= desc_shift;
            is_complex <= desc_complex;
            is_conj <= desc_conj;
        end
    end
    assign sram_en = !resetn      ? 8'h00 :
                (STATE == FETCH)  ? 8'h0f :
                (STATE == RUN)    ? core_en : 8'h00;
    assign sram_we = !resetn ? 4'd0 : (STATE == RUN) ? core_we : 4'd0;
    assign sram_addr = !resetn    ? 14'd0 :
                (STATE == FETCH)  ? pcpi_rs1[15:2] :
                (STATE == RUN)    ? core_addr : 14'd0;
    assign sram_wdata = core_wdata;

    assign active = resetn && (STATE!=IDLE);
    assign pcpi_ready = resetn && ((STATE == RUN && core_done) || (STATE == REJECT));
    assign pcpi_wait = active && !pcpi_ready;
    assign pcpi_wr = pcpi_ready;
    assign pcpi_rd = {31'd0, core_error | (STATE == REJECT)};

    gemv core (
        .clk          (clk),
        .resetn       (resetn),

        .cmd_valid    (cmd_valid),
        .cmd_ready    (cmd_ready),

        //任务参数
        .cmd_complex  (is_complex),
        .cmd_rows     (rows),
        .cmd_cols     (cols),
        .cmd_a_addr   (a_addr),
        .cmd_x_addr   (x_addr),
        .cmd_y_addr   (y_addr),
        .cmd_shift    (shift),

        //执行状态
        .busy         (),
        .done         (core_done),
        .error        (core_error),

        .sram_en      (core_en),
        .sram_we      (core_we),
        .sram_addr    (core_addr),
        .sram_wdata   (core_wdata),
        .sram_rdata   (sram_rdata)
    );
    assign gemv_done = pcpi_valid && pcpi_ready;
    assign gemv_error = gemv_done && pcpi_rd[0];
endmodule