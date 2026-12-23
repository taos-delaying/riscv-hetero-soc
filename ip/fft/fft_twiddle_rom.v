`timescale 1 ns / 1 ps

module fft_twiddle_rom #(
    parameter INIT_FILE = "fft_twiddle_4096.hex"
)(
    input  wire         clk,
    input  wire         en,
    input  wire [8:0]   addr,
    output reg  [223:0] coeff
);

    (* rom_style = "block" *) reg [223:0] rom [0:511];

    initial begin
        $readmemh(INIT_FILE, rom);
    end
    always @(posedge clk) begin
        if (en) begin
            coeff <= rom[addr];
        end
    end


endmodule