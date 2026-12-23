`timescale 1ns / 1ps

// Behavioral PCPI-to-SRAM regression. Set Simulation Top to tb_fft32_dit2.
// Design sources: rtl/pcpi.v, rtl/soc_sram_dp.v and the fft8_sdf dependencies.
// Add fft_twiddle_4096.hex for ROM initialization and ip/fft to the include path.
// No CPU firmware is needed. The legacy top name is kept for existing projects.
// The RAM instance is preloaded between commands and inspected at the edge
// where the CPU would sample ready. Transactions use the real synchronous B port.
// Run All and look for the final "PASS: all" line. Timing netlists are out of scope.
module tb_fft32_dit2;
    localparam integer MAX_LOG_N = 12;
    localparam integer MAX_N = 1 << MAX_LOG_N;
    localparam integer PICO_FRAME = 28;
    // Nonzero, distinct starting banks. Separate buffers and guards fit at N=4096.
    localparam integer SOURCE_WORD = 261;
    localparam integer SEPARATE_DEST_WORD = 8195;
    localparam [31:0] GUARD = 32'hb7e2_d849;
    localparam real PI = 3.14159265358979323846;

    reg clk, resetn, pcpi_valid;
    reg [31:0] pcpi_insn, pcpi_rs1, pcpi_rs2;
    wire pcpi_wait, pcpi_ready, pcpi_wr;
    wire [31:0] pcpi_rd;
    wire [7:0] sram_en;
    wire [3:0] sram_we;
    wire [13:0] sram_addr;
    wire [255:0] sram_wdata, sram_rdata;

    reg signed [15:0] x_real [0:MAX_N-1];
    reg signed [15:0] x_imag [0:MAX_N-1];
    integer ref_real [0:MAX_N-1], ref_imag [0:MAX_N-1];
    integer frame_points, frame_log2, frame_id, dest_word;
    integer seed, completed, size_log2, pattern;
    reg active;

    pcpi_dispatch #(.MAX_N(MAX_N)) dut (
        .clk(clk), .resetn(resetn), .pcpi_valid(pcpi_valid),
        .pcpi_insn(pcpi_insn), .pcpi_rs1(pcpi_rs1), .pcpi_rs2(pcpi_rs2),
        .pcpi_wait(pcpi_wait), .pcpi_ready(pcpi_ready),
        .pcpi_wr(pcpi_wr), .pcpi_rd(pcpi_rd),
        .sram_en(sram_en), .sram_we(sram_we), .sram_addr(sram_addr),
        .sram_wdata(sram_wdata), .sram_rdata(sram_rdata)
    );

    soc_sram_dp ram (
        .clk(clk),
        .a_en(1'b0), .a_we(4'b0), .a_addr(14'b0), .a_wdata(32'b0), .a_rdata(),
        .b_en(sram_en), .b_we(sram_we), .b_addr(sram_addr),
        .b_wdata(sram_wdata), .b_rdata(sram_rdata)
    );

    `define TB_RAM ram
    `include "tb_fft_banked.vh"
    `undef TB_RAM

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
        if (resetn && !active && (sram_en !== 8'h00 || sram_we !== 4'h0 || pcpi_ready !== 1'b0))
            fail("unexpected RAM access or ready with no accepted command");
    end

    function integer reverse_index;
        input integer value, width;
        integer bit_index;
        begin
            reverse_index = 0;
            for (bit_index = 0; bit_index < width; bit_index = bit_index + 1)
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

    function integer saturate17;
        input signed [63:0] value;
        begin
            if (value > 65535)       saturate17 = 65535;
            else if (value < -65536) saturate17 = -65536;
            else                     saturate17 = value;
        end
    endfunction

    // Round signed coefficients independently of the RTL lookup tables.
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

    // Transform each column of x[M*r+c] with the 4/8-point DIT front end.
    task calculate_front;
        integer rows, cols, c, r, idx, row_bits;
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
            row_bits = (frame_points == 4) ? 2 : 3;
            rows = 1 << row_bits;
            cols = frame_points / rows;
            for (c = 0; c < cols; c = c + 1) begin
                for (r = 0; r < rows; r = r + 1) begin
                    idx = c*rows + reverse_index(r, row_bits);
                    ref_real[idx] = $signed(x_real[r*cols + c]);
                    ref_imag[idx] = $signed(x_imag[r*cols + c]);
                end
            end

            for (span = 2; span <= rows; span = span * 2) begin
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

    // Cross rotation uses a Q1.15 coefficient. Identity is exact on p=0 or c=0.
    task rotate_columns;
        integer c, p, idx;
        reg signed [63:0] ar, ai, wr, wi;
        real angle;
        begin
            for (c = 1; c < frame_points/8; c = c + 1) begin
                for (p = 1; p < 8; p = p + 1) begin
                    idx = 8*c + p;
                    ar = ref_real[idx];
                    ai = ref_imag[idx];
                    angle = 2.0 * PI * p * c / frame_points;
                    wr = saturate16(coefficient_q15($cos(angle)));
                    wi = saturate16(coefficient_q15(-$sin(angle)));
                    ref_real[idx] = saturate17((ar*wr - ai*wi) >>> 15);
                    ref_imag[idx] = saturate17((ar*wi + ai*wr) >>> 15);
                end
            end
        end
    endtask

    // Model DIF in batch order, independently of the streaming feedback timing.
    // Keep the full difference through rotation. The final shift includes /2.
    task calculate_sdf;
        integer m, span, base, j, p, a, b;
        reg signed [63:0] ar, ai, br, bi, dr, di, wr, wi;
        real angle;
        begin
            m = frame_points / 8;
            for (span = m; span >= 2; span = span / 2) begin
                for (j = 0; j < span/2; j = j + 1) begin
                    angle = 2.0 * PI * j / span;
                    // SDF coefficients use 17 bits, so +32768 is representable.
                    wr = coefficient_q15($cos(angle));
                    wi = coefficient_q15(-$sin(angle));
                    for (base = 0; base < m; base = base + span) begin
                        for (p = 0; p < 8; p = p + 1) begin
                            a = 8*(base + j) + p;
                            b = a + 8*(span/2);
                            ar = ref_real[a];
                            ai = ref_imag[a];
                            br = ref_real[b];
                            bi = ref_imag[b];
                            dr = ar - br;
                            di = ai - bi;
                            ref_real[a] = (ar + br) >>> 1;
                            ref_imag[a] = (ai + bi) >>> 1;
                            ref_real[b] = saturate17((dr*wr - di*wi) >>> 16);
                            ref_imag[b] = saturate17((dr*wi + di*wr) >>> 16);
                        end
                    end
                end
            end
        end
    endtask

    task calculate_reference;
        begin
            calculate_front;
            if (frame_points > 8) begin
                rotate_columns;
                calculate_sdf;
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
                    // At p=4 the rotated columns alternate A+jA and a purely
                    // real term. Bin 4 must saturate after the four-point DIF.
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
        integer idx;
        begin
            // DIF produces time groups in bit-reversed order. Keep p natural.
            idx = bin;
            if (frame_points > 8)
                idx = 8*reverse_index(bin/8, frame_log2 - 3) + (bin % 8);
            expected_word = {saturate16(ref_imag[idx]), saturate16(ref_real[idx])};
        end
    endfunction

    function [31:0] fft_instruction;
        input [3:0] exponent;
        begin
            // R-type custom-1, funct7={010, exponent}, funct3=000, rd=x0.
            fft_instruction = {3'b010, exponent, 5'd2, 5'd1, 3'b000, 5'd0, 7'h2b};
        end
    endfunction

    // The CPU may read the completed buffer as soon as it accepts ready.
    task check_completed_frame;
        integer k;
        reg [31:0] observed, analytic;
        reg signed [15:0] impulse_re, impulse_im;
        begin
            impulse_re = 8192 / frame_points;
            impulse_im = -4096 / frame_points;
            for (k = 0; k < frame_points; k = k + 1) begin
                observed = read_ram_word(dest_word + k);
                if (observed !== expected_word(k)) begin
                    $display("bin=%0d RAM=%h expected=%h", k, observed, expected_word(k));
                    fail("FFT result in RAM at ready");
                end
                if (dest_word != SOURCE_WORD && read_ram_word(SOURCE_WORD+k) !== input_word(k))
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
            if (read_ram_word(SOURCE_WORD-1) !== GUARD || read_ram_word(SOURCE_WORD+frame_points) !== GUARD ||
                read_ram_word(dest_word-1) !== GUARD || read_ram_word(dest_word+frame_points) !== GUARD)
                fail("buffer guard word changed");
        end
    endtask

    task run_frame;
        input integer exponent, id;
        input in_place;
        integer k, cycles, reads, writes, previous_read, beats, offset, lane;
        reg [7:0] mask;
        reg [31:0] actual;
        reg finished;
        begin
            // Drive only on falling edges. A single low-valid sampling edge
            // separates successive commands, including changes in FFT length.
            @(negedge clk);
            frame_log2 = exponent;
            frame_points = 1 << exponent;
            frame_id = id;
            beats = frame_beats(frame_points);
            mask = (frame_points == 4) ? 8'h0f : 8'hff;
            dest_word = in_place ? SOURCE_WORD : SEPARATE_DEST_WORD;
            prepare_frame(id);
            calculate_reference;
            for (k = 0; k < frame_points; k = k + 1) begin
                write_ram_word(SOURCE_WORD+k, input_word(k));
                if (!in_place)
                    write_ram_word(dest_word+k, 32'hdead_beef);
            end
            write_ram_word(SOURCE_WORD-1, GUARD);
            write_ram_word(SOURCE_WORD+frame_points, GUARD);
            write_ram_word(dest_word-1, GUARD);
            write_ram_word(dest_word+frame_points, GUARD);

            pcpi_insn = fft_instruction(exponent);
            pcpi_rs1 = SOURCE_WORD * 4;
            pcpi_rs2 = dest_word * 4;
            pcpi_valid = 1;
            active = 1;
            reads = 0;
            writes = 0;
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
                if ((^{sram_en, sram_we}) === 1'bx)
                    fail("unknown SRAM control");
                // Check the previous read even after READ has switched to WRITE.
                if (previous_read >= 0) begin
                    for (lane = 0; lane < 8; lane = lane + 1) begin
                        if (mask[lane]) begin
                            k = previous_read + lane;
                            actual = sram_rdata[32*lane +: 32];
                            if (actual !== input_word(k)) begin
                                $display("sample=%0d lane=%0d SRAM=%h expected=%h",
                                         k, lane, actual, input_word(k));
                                fail("synchronous read data mismatch");
                            end
                        end
                    end
                    previous_read = -1;
                end

                if (pcpi_ready) begin
                    if (reads != beats || writes != beats) begin
                        $display("read beats=%0d write beats=%0d expected=%0d", reads, writes, beats);
                        fail("ready before all expected transfers");
                    end
                    if (sram_en != 8'h00 || sram_we != 4'h0 || pcpi_wait)
                        fail("unexpected SRAM access or wait at ready");
                    check_completed_frame;
                    finished = 1;
                end else begin
                    if (cycles > 1 && !pcpi_wait)
                        fail("PCPI wait missing during the command");
                    if (sram_en == 8'h00) begin
                        if (sram_we != 4'h0) fail("write strobe with no lanes enabled");
                        if ((reads > 0 && reads < beats) || (writes > 0 && writes < beats))
                            fail("gap inside a contiguous SRAM burst");
                    end else begin
                        if (sram_en !== mask || !pcpi_wait)
                            fail("incorrect lane mask or missing wait");
                        case (sram_we)
                            4'h0: begin
                                offset = read_offset(frame_points, reads);
                                if (writes != 0 || reads >= beats ||
                                    sram_addr !== SOURCE_WORD + offset)
                                    fail("unexpected read count, order or address");
                                previous_read = offset;
                                reads = reads + 1;
                            end
                            4'hf: begin
                                offset = write_offset(frame_points, writes);
                                if (reads != beats || writes >= beats ||
                                    sram_addr !== dest_word + offset)
                                    fail("unexpected write count, order or address");
                                for (lane = 0; lane < 8; lane = lane + 1) begin
                                    if (mask[lane]) begin
                                        k = offset + lane;
                                        actual = sram_wdata[32*lane +: 32];
                                        if (actual !== expected_word(k)) begin
                                            $display("bin=%0d lane=%0d bus=%h expected=%h",
                                                     k, lane, actual, expected_word(k));
                                            fail("incorrect data on SRAM write");
                                        end
                                    end
                                end
                                writes = writes + 1;
                            end
                            default: fail("partial SRAM byte enables");
                        endcase
                    end
                end
            end

            @(negedge clk);
            pcpi_valid = 0;
            active = 0;
            completed = completed + 1;
            $display("PASS frame=%0d N=%0d in_place=%0d read_beats=%0d write_beats=%0d cycles=%0d",
                     frame_id, frame_points, in_place, reads, writes, cycles);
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
        for (pattern = 0; pattern < 512; pattern = pattern + 1)
            if (^dut.core.u_twiddle_rom.rom[pattern] === 1'bx)
                fail("twiddle ROM is X/Z, check fft_twiddle_4096.hex");
        resetn = 1;

        try_unsupported(fft_instruction(1));
        try_unsupported(fft_instruction(MAX_LOG_N + 1));
        try_unsupported(fft_instruction(5) | 32'h0000_1000);
        pcpi_rs1 = 32'h0000_0002;              // not word-aligned
        try_unsupported(fft_instruction(2));
        pcpi_rs1 = 0;
        pcpi_rs2 = 32'h0000_fff4;              // only three words left
        try_unsupported(fft_instruction(2));
        pcpi_rs2 = 0;

        // Run the original vectors first to preserve the seeded random stream.
        for (pattern = 0; pattern <= PICO_FRAME; pattern = pattern + 1)
            run_frame(5, pattern, (pattern % 2) == 0);

        for (size_log2 = 2; size_log2 <= MAX_LOG_N; size_log2 = size_log2 + 1) begin
            if (size_log2 != 5) begin
                run_frame(size_log2, 1, 1'b1);   // closed-form complex impulse
                run_frame(size_log2, 4, 1'b0);   // shifted impulse, distinct source/destination
                run_frame(size_log2, 18, 1'b1);  // nonsymmetric full-range complex data
            end
        end
        run_frame(2, 4, 1'b0);                  // 4096 -> 4 -> 32 without reset
        run_frame(5, PICO_FRAME, 1'b1);
        repeat (8) @(posedge clk);
        if (pcpi_wait !== 1'b0 || pcpi_ready !== 1'b0 || sram_en !== 8'h00)
            fail("handshake or memory interface remained active after completion");
        if (completed != (PICO_FRAME + 1) + 3*(MAX_LOG_N - 2) + 2)
            fail("unexpected completed frame count");
        $display("PASS: all %0d frames matched the SDF reference at PCPI completion (N=4..%0d).", completed, MAX_N);
        $finish;
    end
endmodule
