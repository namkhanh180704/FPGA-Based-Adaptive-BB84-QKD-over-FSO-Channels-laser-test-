// ============================================================
// trng_random.v — TRNG Wrapper (platform-independent)
// Drop-in replacement for lfsr_random
// ============================================================

module trng_random #(
    parameter SEED = 16'h0000   // Unused, kept for compatibility
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    output reg         random_bit,
    output reg  [7:0]  random_byte
);

    wire       trng_bit, trng_bit_valid;
    wire [7:0] trng_byte;
    wire       trng_byte_valid;

    trng #(.NUM_RO(4)) trng_core (
        .clk(clk), .rst_n(rst_n), .enable(1'b1),
        .random_bit(trng_bit),   .random_byte(trng_byte),
        .bit_valid(trng_bit_valid), .byte_valid(trng_byte_valid)
    );

    reg        latest_bit;
    reg [7:0]  latest_byte;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            latest_bit  <= 0;
            latest_byte <= 8'hA5;
        end else begin
            if (trng_bit_valid)  latest_bit  <= trng_bit;
            if (trng_byte_valid) latest_byte <= trng_byte;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            random_bit  <= 0;
            random_byte <= 0;
        end else if (enable) begin
            random_bit  <= latest_bit;
            random_byte <= latest_byte;
        end
    end

endmodule
