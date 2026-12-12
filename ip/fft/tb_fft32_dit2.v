`timescale 1ns / 1ps

// Behavioral PCPI-to-SRAM regression. Set Simulation Top to tb_fft32_dit2.
// Design sources: rtl/pcpi_dispatch.v, rtl/soc_sram_dp.v, ip/fft/fft_top.v,
// fft4_dit4.v, fft8_dit2.v through fft1024_dit2.v, and butterfly_radix2_dit.v.
// Add ip/fft to the Verilog include path for common_func.vh. No firmware needed.
// The RAM instance is preloaded between commands and inspected at the edge
// where the CPU would sample ready. Transactions use the real synchronous B port.
// Run All and look for the final "PASS: all" line. Timing netlists are out of scope.
module tb_fft32_dit2 #(
    parameter integer BANKS = 4
) ();
    localparam integer MAX_N = 1024;
    localparam integer PICO_FRAME = 28;
    localparam integer SOURCE_BASE_WORD = 256;
    localparam integer SEPARATE_DEST_WORD = 4096;
    localparam integer GUARD_WORDS = (BANKS > 4) ? BANKS : 4;
    localparam [BANKS-1:0] NO_LANES = {BANKS{1'b0}};
    localparam [31:0] GUARD = 32'hb7e2_d849;
    localparam real PI = 3.14159265358979323846;

    reg clk, resetn, pcpi_valid;
    reg [31:0] pcpi_insn, pcpi_rs1, pcpi_rs2;
    wire pcpi_wait, pcpi_ready, pcpi_wr;
    wire [31:0] pcpi_rd;
    wire [BANKS-1:0] sram_en;
    wire [3:0] sram_we;
    wire [13:0] sram_addr;
    wire [32*BANKS-1:0] sram_wdata, sram_rdata;

    reg signed [15:0] x_real [0:MAX_N-1];
    reg signed [15:0] x_imag [0:MAX_N-1];
    integer ref_real [0:MAX_N-1], ref_imag [0:MAX_N-1];
    integer frame_points, frame_log2, frame_id, source_word, dest_word;
    integer seed, completed, size_log2, pattern;
    reg active;

    pcpi_dispatch #(.MAX_N(MAX_N), .BANKS(BANKS)) dut (
        .clk(clk), .resetn(resetn), .pcpi_valid(pcpi_valid),
        .pcpi_insn(pcpi_insn), .pcpi_rs1(pcpi_rs1), .pcpi_rs2(pcpi_rs2),
        .pcpi_wait(pcpi_wait), .pcpi_ready(pcpi_ready),
        .pcpi_wr(pcpi_wr), .pcpi_rd(pcpi_rd),
        .sram_en(sram_en), .sram_we(sram_we), .sram_addr(sram_addr),
        .sram_wdata(sram_wdata), .sram_rdata(sram_rdata)
    );

    soc_sram_dp #(.BANKS(BANKS)) ram (
        .clk(clk),
        .a_en(1'b0), .a_we(4'b0), .a_addr(14'b0), .a_wdata(32'b0), .a_rdata(),
        .b_en(sram_en), .b_we(sram_we), .b_addr(sram_addr),
        .b_wdata(sram_wdata), .b_rdata(sram_rdata)
    );

    always #5 clk = ~clk;

    task fail;
        input [8*96-1:0] reason;
        begin
            $fatal(1, "FAIL: %0s | time=%0t N=%0d frame=%0d ready=%b wait=%b en=%b we=%h addr=%h",
                   reason, $time, frame_points, frame_id, pcpi_ready, pcpi_wait,
                   sram_en, sram_we, sram_addr);
        end
    endtask

    always @(posedge clk) begin
        if (resetn && !active && (sram_en !== NO_LANES || pcpi_ready !== 1'b0))
            fail("unexpected RAM access or ready with no accepted command");
    end

    // The B port returns samples in address order, regardless of bank rotation.
    function [BANKS-1:0] expected_lanes;
        input integer first_sample;
        integer lane;
        begin
            for (lane = 0; lane < BANKS; lane = lane + 1)
                expected_lanes[lane] = (first_sample + lane < frame_points);
        end
    endfunction

    function integer reverse_index;
        input integer value;
        integer bit_index;
        begin
            reverse_index = 0;
            for (bit_index = 0; bit_index < frame_log2; bit_index = bit_index + 1)
                reverse_index = (reverse_index << 1) | ((value >> bit_index) & 1);
        end
    endfunction

    // Explicit signed, wide arithmetic avoids overflow in the reference.
    function signed [15:0] saturate16;
        input signed [63:0] value;
        begin
            if (value > 64'sd32767)
                saturate16 = 16'sh7fff;
            else if (value < -64'sd32768)
                saturate16 = 16'sh8000;
            else
                saturate16 = value[15:0];
        end
    endfunction

    // Nearest-integer Q15 coefficient generation for nontrivial rotations.
    // W=1 and W=-j are handled exactly without coefficient multiplication.
    function integer coefficient_q15;
        input real value;
        real scaled;
        begin
            scaled = value * 32768.0;
            if (scaled >= 0.0)
                coefficient_q15 = $rtoi(scaled + 0.5);
            else
                coefficient_q15 = $rtoi(scaled - 0.5);
        end
    endfunction

    // Numerators have 30 fractional bits. Shift 15 for Q1.15 and 1 for /2.
    function signed [15:0] scaled_radix2;
        input signed [63:0] numerator;
        begin
            scaled_radix2 = saturate16(numerator >>> 16);
        end
    endfunction

    task calculate_reference;
        integer n;
        integer span;
        integer half_span;
        integer base;
        integer j;
        integer even_index;
        integer odd_index;
        integer ar, ai, br, bi;
        integer wr, wi;
        reg signed [63:0] even_r_q30, even_i_q30;
        reg signed [63:0] product_r;
        reg signed [63:0] product_i;
        real angle;
        begin
            for (n = 0; n < frame_points; n = n + 1) begin
                ref_real[reverse_index(n)] = $signed(x_real[n]);
                ref_imag[reverse_index(n)] = $signed(x_imag[n]);
            end

            for (span = 2; span <= frame_points; span = span * 2) begin
                half_span = span / 2;
                for (base = 0; base < frame_points; base = base + span) begin
                    for (j = 0; j < half_span; j = j + 1) begin
                        even_index = base + j;
                        odd_index = even_index + half_span;
                        ar = ref_real[even_index];
                        ai = ref_imag[even_index];
                        br = ref_real[odd_index];
                        bi = ref_imag[odd_index];

                        if (span == 2) begin
                            // First half of one radix-4 transform: keep the
                            // full sums/differences until the span=4 step.
                            ref_real[even_index] = ar + br;
                            ref_imag[even_index] = ai + bi;
                            ref_real[odd_index]  = ar - br;
                            ref_imag[odd_index]  = ai - bi;
                        end else if (span == 4) begin
                            // Complete the radix-4 stage, one truncation only.
                            if (j == 1) begin
                                // Exact -j rotation. Keep the signed guard bits.
                                product_r = bi;
                                product_i = -br;
                            end else begin
                                product_r = br;
                                product_i = bi;
                            end
                            ref_real[even_index] = (ar + product_r) >>> 2;
                            ref_imag[even_index] = (ai + product_i) >>> 2;
                            ref_real[odd_index]  = (ar - product_r) >>> 2;
                            ref_imag[odd_index]  = (ai - product_i) >>> 2;
                        end else begin
                            // Coefficients remain wide in the reference. This
                            // permits +1 (=32768) in the W=1 and -j shortcuts.
                            if (j == 0) begin
                                wr = 32768;
                                wi = 0;
                            end else if (4*j == span) begin
                                wr = 0;
                                wi = -32768;
                            end else begin
                                angle = 2.0 * PI * j / span;
                                wr = coefficient_q15($cos(angle));
                                wi = coefficient_q15(-$sin(angle));
                            end
                            even_r_q30 = ar * 64'sd32768;
                            even_i_q30 = ai * 64'sd32768;
                            product_r = br * wr - bi * wi;
                            product_i = br * wi + bi * wr;
                            ref_real[even_index] = scaled_radix2(even_r_q30 + product_r);
                            ref_imag[even_index] = scaled_radix2(even_i_q30 + product_i);
                            ref_real[odd_index]  = scaled_radix2(even_r_q30 - product_r);
                            ref_imag[odd_index]  = scaled_radix2(even_i_q30 - product_i);
                        end
                    end
                end
            end

        end
    endtask

    task clear_inputs;
        integer n;
        begin
            for (n = 0; n < frame_points; n = n + 1) begin
                x_real[n] = 16'sd0;
                x_imag[n] = 16'sd0;
            end
        end
    endtask

    // Frames 0..9 are directed, 10..17 small random and 18..25 full-range
    // random. At 32 points, frames 26/27 force opposite saturation in bin 4.
    task prepare_frame;
        input integer id;
        integer n;
        integer amplitude;
        begin
            clear_inputs;
            case (id)
                0: begin end
                1: begin
                    x_real[0] = 16'sd8192;
                    x_imag[0] = -16'sd4096;
                end
                2: begin
                    for (n = 0; n < frame_points; n = n + 1) begin
                        x_real[n] = 16'sd128;
                        x_imag[n] = -16'sd64;
                    end
                end
                3: begin
                    for (n = 0; n < frame_points; n = n + 1)
                        x_real[n] = (n % 2 == 0) ? 16'sd256 : -16'sd256;
                end
                4: begin
                    x_real[1] = 16'sd16384;
                    x_imag[1] = 16'sd8192;
                end
                5: begin
                    x_real[7 % frame_points] = 16'sd12288;
                    x_imag[7 % frame_points] = -16'sd6144;
                end
                6: begin
                    for (n = 0; n < frame_points; n = n + 1)
                        x_real[n] = 16'sd2048;
                end
                7: begin
                    for (n = 0; n < frame_points; n = n + 1)
                        x_real[n] = -16'sd2048;
                end
                8: begin
                    for (n = 0; n < frame_points; n = n + 1) begin
                        x_real[n] = (n % 2 == 0) ? 16'sh7fff : 16'sh8000;
                        x_imag[n] = (n % 4 < 2) ? 16'sh8000 : 16'sh7fff;
                    end
                end
                9: begin
                    x_real[3] = 16'sh8000;
                    x_imag[3] = 16'sh8000;
                end
                PICO_FRAME: begin
                    // Match the PicoRV32 firmware: 32 copies of 0.5 + j0.
                    for (n = 0; n < frame_points; n = n + 1)
                        x_real[n] = 16'sd16384;
                end
                26, 27: begin
                    // Both 16-point child FFTs produce A+jA in bin 4:
                    // each sees a quarter-turn tone (A+jA)*j**m. The top
                    // W=(23170-j23170)/32768 rotates the odd child's bin.
                    // Before limiting, the scaled real code is +39552/-39553.
                    amplitude = (id == 26) ? 32767 : -32767;
                    for (n = 0; n < frame_points; n = n + 1) begin
                        case ((n / 2) % 4)
                            0: begin x_real[n] =  amplitude; x_imag[n] =  amplitude; end
                            1: begin x_real[n] = -amplitude; x_imag[n] =  amplitude; end
                            2: begin x_real[n] = -amplitude; x_imag[n] = -amplitude; end
                            3: begin x_real[n] =  amplitude; x_imag[n] = -amplitude; end
                        endcase
                    end
                end
                default: begin
                    for (n = 0; n < frame_points; n = n + 1) begin
                        if (id < 18) begin
                            x_real[n] = $random(seed) % 1024;
                            x_imag[n] = $random(seed) % 1024;
                        end else begin
                            x_real[n] = $random(seed);
                            x_imag[n] = $random(seed);
                        end
                    end
                end
            endcase
        end
    endtask

    function [31:0] input_word;
        input integer sample;
        begin
            input_word = {x_imag[sample], x_real[sample]};
        end
    endfunction

    function [31:0] expected_word;
        input integer bin;
        begin
            expected_word = {ref_imag[bin][15:0], ref_real[bin][15:0]};
        end
    endfunction

    function [31:0] fft_instruction;
        input [3:0] exponent;
        begin
            // R-type custom-1, funct7={010, exponent}, funct3=000, rd=x0.
            fft_instruction = {3'b010, exponent, 5'd2, 5'd1, 3'b000, 5'd0, 7'h2b};
        end
    endfunction

    // Detect a stray write on either side of a frame, including masked lanes
    // in a short transfer. Distinct addresses get distinct guard values.
    task buffer_guards;
        input integer first_word;
        input initialize;
        integer k, before_word, after_word;
        begin
            for (k = 0; k < GUARD_WORDS; k = k + 1) begin
                before_word = first_word - 1 - k;
                after_word = first_word + frame_points + k;
                if (initialize) begin
                    ram.sim_write_word(before_word, GUARD ^ before_word);
                    ram.sim_write_word(after_word, GUARD ^ after_word);
                end else begin
                    if (ram.sim_read_word(before_word) !== (GUARD ^ before_word)) begin
                        $display("guard before buffer changed at word %0d", before_word);
                        fail("leading guard word changed");
                    end
                    if (ram.sim_read_word(after_word) !== (GUARD ^ after_word)) begin
                        $display("guard after buffer changed at word %0d", after_word);
                        fail("trailing guard word changed");
                    end
                end
            end
        end
    endtask

    // The CPU may read the completed buffer as soon as it accepts ready.
    task check_completed_frame;
        integer k;
        reg [31:0] observed, analytic;
        reg signed [15:0] impulse_re, impulse_im;
        begin
            impulse_re = 8192 / frame_points;
            impulse_im = -4096 / frame_points;
            for (k = 0; k < frame_points; k = k + 1) begin
                observed = ram.sim_read_word(dest_word+k);
                if (observed !== expected_word(k)) begin
                    $display("bin=%0d RAM=%h expected=%h", k, observed, expected_word(k));
                    fail("FFT result in RAM at ready");
                end
                if (dest_word != source_word && ram.sim_read_word(source_word+k) !== input_word(k))
                    fail("non-overlapping source changed");

                // Closed-form checks independent of the bit-exact model.
                case (frame_id)
                    1: if (observed !== {impulse_im, impulse_re})
                           fail("complex impulse normalization");
                    2, PICO_FRAME: begin
                        analytic = (k == 0) ? input_word(0) : 32'd0;
                        if (observed !== analytic)
                            fail("constant input DC spectrum");
                    end
                    26: if (frame_points == 32 && k == 4 && observed !== 32'h3fff_7fff)
                            fail("positive saturation");
                    27: if (frame_points == 32 && k == 4 && observed !== 32'hc000_8000)
                            fail("negative saturation");
                endcase
            end
            buffer_guards(source_word, 1'b0);
            if (dest_word != source_word)
                buffer_guards(dest_word, 1'b0);
        end
    endtask

    task run_frame;
        input integer exponent, id;
        input in_place;
        integer k, lane, cycles, reads, writes, previous_read;
        integer read_beats, write_beats, expected_beats;
        reg finished;
        begin
            // Drive only on falling edges. A single low-valid sampling edge
            // separates successive commands, including changes in FFT length.
            @(negedge clk);
            frame_log2 = exponent;
            frame_points = 1 << exponent;
            frame_id = id;
            // Preserve an aligned firmware case. For BANKS >= 4, frame 4
            // crosses a row on both reads and writes at different offsets.
            source_word = SOURCE_BASE_WORD + (id % BANKS);
            dest_word = SEPARATE_DEST_WORD + ((id + 1) % BANKS);
            if (id == PICO_FRAME)
                source_word = SOURCE_BASE_WORD;
            if (id == 4) begin
                source_word = SOURCE_BASE_WORD + BANKS - 1;
                dest_word = SEPARATE_DEST_WORD + ((BANKS >= 4) ? BANKS - 3 : 0);
            end
            if (in_place)
                dest_word = source_word;
            prepare_frame(id);
            calculate_reference;
            for (k = 0; k < frame_points; k = k + 1) begin
                ram.sim_write_word(source_word+k, input_word(k));
                if (!in_place)
                    ram.sim_write_word(dest_word+k, 32'hdead_beef);
            end
            buffer_guards(source_word, 1'b1);
            if (!in_place)
                buffer_guards(dest_word, 1'b1);

            pcpi_insn = fft_instruction(exponent);
            pcpi_rs1 = source_word * 4;
            pcpi_rs2 = dest_word * 4;
            pcpi_valid = 1;
            active = 1;
            reads = 0;
            writes = 0;
            read_beats = 0;
            write_beats = 0;
            expected_beats = (frame_points + BANKS - 1) / BANKS;
            cycles = 0;
            previous_read = -1;
            finished = 0;

            while (!finished) begin
                @(posedge clk);
                // Sample pins before nonblocking assignments, just like the RAM/CPU.
                cycles = cycles + 1;
                if (cycles > 4*frame_points + 64)
                    fail("timeout waiting for ready");
                if ((pcpi_ready !== 1'b0 && pcpi_ready !== 1'b1) ||
                    (pcpi_wait !== 1'b0 && pcpi_wait !== 1'b1))
                    fail("unknown PCPI handshake");
                if (pcpi_wr !== 1'b0)
                    fail("unexpected write to a CPU register");
                if (^sram_en === 1'bx)
                    fail("unknown SRAM lane enable");
                // Only lanes requested on the previous rising edge are valid.
                if (previous_read >= 0) begin
                    for (lane = 0; lane < BANKS; lane = lane + 1) begin
                        if (previous_read + lane < frame_points) begin
                            if (sram_rdata[32*lane +: 32] !== input_word(previous_read + lane)) begin
                                $display("sample=%0d lane=%0d SRAM=%h expected=%h",
                                         previous_read + lane, lane, sram_rdata[32*lane +: 32],
                                         input_word(previous_read + lane));
                                fail("synchronous read data mismatch");
                            end
                        end
                    end
                end
                previous_read = -1;

                if (pcpi_ready) begin
                    if (reads != frame_points || writes != frame_points) begin
                        $display("accepted reads=%0d writes=%0d expected=%0d", reads, writes, frame_points);
                        fail("ready before all expected transfers");
                    end
                    if (read_beats != expected_beats || write_beats != expected_beats) begin
                        $display("read_beats=%0d write_beats=%0d expected_per_direction=%0d",
                                 read_beats, write_beats, expected_beats);
                        fail("incorrect SRAM beat count");
                    end
                    if (sram_en !== NO_LANES)
                        fail("unexpected SRAM access at ready");
                    check_completed_frame;
                    finished = 1;
                end else begin
                    if ((reads != 0 || cycles >= 16 || sram_en !== NO_LANES) && pcpi_wait !== 1'b1)
                        fail("PCPI wait missing during the command");
                    if (sram_en === NO_LANES &&
                        ((reads > 0 && reads < frame_points) ||
                         (writes > 0 && writes < frame_points)))
                        fail("bubble inside a continuous SRAM burst");
                    if (sram_en !== NO_LANES) begin
                        case (sram_we)
                            4'b0000: begin
                                if (writes != 0 || reads >= frame_points ||
                                    sram_addr !== source_word + reads)
                                    fail("unexpected read count, order or address");
                                if (sram_en !== expected_lanes(reads))
                                    fail("incorrect read lane mask");
                                previous_read = reads;
                                read_beats = read_beats + 1;
                                for (lane = 0; lane < BANKS; lane = lane + 1)
                                    if (sram_en[lane])
                                        reads = reads + 1;
                            end
                            4'b1111: begin
                                if (reads != frame_points || writes >= frame_points ||
                                    sram_addr !== dest_word + writes)
                                    fail("unexpected write count, order or address");
                                if (sram_en !== expected_lanes(writes))
                                    fail("incorrect write lane mask");
                                write_beats = write_beats + 1;
                                for (lane = 0; lane < BANKS; lane = lane + 1) begin
                                    if (sram_en[lane]) begin
                                        if (sram_wdata[32*lane +: 32] !== expected_word(writes)) begin
                                            $display("bin=%0d lane=%0d bus=%h expected=%h", writes,
                                                     lane, sram_wdata[32*lane +: 32], expected_word(writes));
                                            fail("incorrect data on SRAM write");
                                        end
                                        writes = writes + 1;
                                    end
                                end
                            end
                            default: fail("partial or unknown SRAM byte enables");
                        endcase
                    end
                end
            end

            @(negedge clk);
            pcpi_valid = 0;
            active = 0;
            completed = completed + 1;
            $display("PASS frame=%0d N=%0d in_place=%0d reads=%0d writes=%0d cycles=%0d BANKS=%0d read_beats=%0d write_beats=%0d src_word=%0d dst_word=%0d",
                     frame_id, frame_points, in_place, reads, writes, cycles, BANKS,
                     read_beats, write_beats, source_word, dest_word);
        end
    endtask

    task try_unsupported;
        input [31:0] instruction;
        integer k;
        begin
            @(negedge clk);
            pcpi_insn = instruction;
            pcpi_valid = 1;
            for (k = 0; k < 18; k = k + 1) begin
                @(posedge clk);
                if (pcpi_wait !== 1'b0 || pcpi_ready !== 1'b0 || pcpi_wr !== 1'b0)
                    fail("unsupported instruction was claimed");
            end
            @(negedge clk);
            pcpi_valid = 0;
        end
    endtask

    initial begin
        clk = 0;
        resetn = 0;
        pcpi_valid = 0;
        pcpi_insn = 0;
        pcpi_rs1 = 0;
        pcpi_rs2 = 0;
        active = 0;
        completed = 0;
        frame_id = -1;
        frame_points = 0;
        seed = 32'h13579bdf;
        repeat (5) @(negedge clk);
        resetn = 1;

        try_unsupported(fft_instruction(1));
        try_unsupported(fft_instruction(11));
        try_unsupported(fft_instruction(5) | 32'h0000_1000);

        // 4-byte alignment is sufficient. Reject byte offsets, upper-address
        // aliases and frames that would wrap from word 16383 to word zero.
        pcpi_rs1 = 32'h0000_0102;
        try_unsupported(fft_instruction(2));
        pcpi_rs1 = 32'h0001_0000;
        try_unsupported(fft_instruction(5));
        pcpi_rs1 = 32'h0000_f004;
        try_unsupported(fft_instruction(10));
        pcpi_rs1 = 0;
        pcpi_rs2 = 32'h0000_f004;
        try_unsupported(fft_instruction(10));
        pcpi_rs2 = 32'h0000_0101;
        try_unsupported(fft_instruction(2));
        pcpi_rs2 = 0;

        // Run the original vectors first to preserve the seeded random stream.
        for (pattern = 0; pattern <= PICO_FRAME; pattern = pattern + 1)
            run_frame(5, pattern, (pattern % 2) == 0);

        for (size_log2 = 2; size_log2 <= 10; size_log2 = size_log2 + 1) begin
            if (size_log2 != 5) begin
                run_frame(size_log2, 1, 1'b1);   // closed-form complex impulse
                run_frame(size_log2, 4, 1'b0);   // shifted impulse, distinct source/destination
                run_frame(size_log2, 18, 1'b1);  // nonsymmetric full-range complex data
            end
        end
        run_frame(2, 4, 1'b0);                  // 1024 -> 4 -> 32 without reset
        run_frame(5, PICO_FRAME, 1'b1);
        repeat (8) @(posedge clk);
        if (pcpi_wait !== 1'b0 || pcpi_ready !== 1'b0 || sram_en !== NO_LANES)
            fail("handshake or memory interface remained active after completion");
        if (completed != 55)
            fail("unexpected completed frame count");
        $display("PASS: all %0d frames matched FFT/N at PCPI completion (N=4..1024).", completed);
        $finish;
    end
endmodule
