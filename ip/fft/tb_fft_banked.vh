// 仅供仿真。调用者在模块内定义 TB_RAM，指向自己的 soc_sram_dp 实例。
// bank[k] 是 generate 层次，k 必须为常量。mem 的行号可以动态选择。
// 这里使用字地址，读写任务只用于装入镜像和观察 RAM，不驱动 DUT 端口。
function automatic [31:0] read_ram_word;
    input integer word_index;
    integer row;
    begin
        row = word_index >> 3;
        case (word_index[2:0])
            3'd0: read_ram_word = `TB_RAM.bank[0].mem[row];
            3'd1: read_ram_word = `TB_RAM.bank[1].mem[row];
            3'd2: read_ram_word = `TB_RAM.bank[2].mem[row];
            3'd3: read_ram_word = `TB_RAM.bank[3].mem[row];
            3'd4: read_ram_word = `TB_RAM.bank[4].mem[row];
            3'd5: read_ram_word = `TB_RAM.bank[5].mem[row];
            3'd6: read_ram_word = `TB_RAM.bank[6].mem[row];
            3'd7: read_ram_word = `TB_RAM.bank[7].mem[row];
            default: read_ram_word = 32'hxxxx_xxxx;
        endcase
    end
endfunction

task automatic write_ram_word;
    input integer word_index;
    input [31:0] data;
    integer row;
    begin
        row = word_index >> 3;
        case (word_index[2:0])
            3'd0: `TB_RAM.bank[0].mem[row] = data;
            3'd1: `TB_RAM.bank[1].mem[row] = data;
            3'd2: `TB_RAM.bank[2].mem[row] = data;
            3'd3: `TB_RAM.bank[3].mem[row] = data;
            3'd4: `TB_RAM.bank[4].mem[row] = data;
            3'd5: `TB_RAM.bank[5].mem[row] = data;
            3'd6: `TB_RAM.bank[6].mem[row] = data;
            3'd7: `TB_RAM.bank[7].mem[row] = data;
            default: $fatal(1, "Unknown SRAM bank for word %0d", word_index);
        endcase
    end
endtask

// 每次访问以一拍计数，FFT4 只有低四个 Lane 有效。
function automatic integer frame_beats;
    input integer n;
    begin
        frame_beats = (n + 7) / 8;
    end
endfunction

// 按输入矩阵推导期望地址，不读取 DUT 的内部计数器或地址计算结果。
function automatic integer read_offset;
    input integer n, beat;
    begin
        if (n < 64)
            read_offset = 8 * beat;
        else
            read_offset = (beat % 8) * (n / 8) + (beat / 8) * 8;
    end
endfunction

// 逐位反转组号 q。每组内部的 8 个频点保持自然序。
function automatic integer write_offset;
    input integer n, beat;
    integer groups, q, index_value;
    begin
        index_value = beat;
        q = 0;
        for (groups = frame_beats(n); groups > 1; groups = groups / 2) begin
            q = 2 * q + index_value % 2;
            index_value = index_value / 2;
        end
        write_offset = 8 * q;
    end
endfunction
