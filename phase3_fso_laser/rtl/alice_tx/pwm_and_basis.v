// ============================================================
// PWM POWER CONTROLLER — Fixed (v2)
// ============================================================
// FIX: power_level=15 no longer produces 1/1024 LOW glitch
//
// v1 bug: threshold = {power_level, 6'b111111} = 1023 for power=15
//         pwm_high = (pwm_cnt < 1023) → LOW when counter=1023
//         This creates a ~20ns LOW glitch every ~20µs
//
// v2 fix: Use <= comparison and proper scaling
//         power_level=15 → always HIGH (no glitch)
//         power_level=0  → always LOW
// ============================================================

module pwm_power (
    input  wire        clk,
    input  wire        rst_n,
    input  wire [3:0]  power_level, // 0-15
    input  wire        signal_in,   // Original TX signal
    output wire        signal_out   // Power-modulated signal
);
    // PWM counter: 10-bit → ~49kHz at 50MHz
    reg [9:0] pwm_cnt;

    // FIX: Special-case power=0 (always OFF) and power=15 (always ON)
    // Original bug: power=15 → threshold=1023, counter=1023 → 1 cycle LOW glitch
    // Fixed: explicit bypass for edge cases, clean 4-bit compare for mid-range
    wire pwm_high = (power_level == 4'd0)  ? 1'b0 :   // OFF
                    (power_level == 4'd15) ? 1'b1 :   // FULL ON (no glitch)
                    (pwm_cnt[9:6] < power_level);     // 1/16 to 14/16 duty

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            pwm_cnt <= 10'd0;
        else
            pwm_cnt <= pwm_cnt + 1'b1;
    end

    // Output: signal AND pwm
    // power=15: pwm_high always 1 → signal_out = signal_in (clean)
    // power=0:  pwm_high always 0 → signal_out = 0
    assign signal_out = signal_in & pwm_high;

endmodule


// ============================================================
// BIASED BASIS SELECTOR (unchanged from v1)
// ============================================================
module biased_basis_selector (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    input  wire [7:0]  basis_prob_z,
    input  wire        random_bit_0,
    input  wire        random_bit_1,
    input  wire        random_bit_2,
    input  wire        random_bit_3,
    input  wire        random_bit_4,
    input  wire        random_bit_5,
    input  wire        random_bit_6,
    input  wire        random_bit_7,
    output reg         basis_out
);
    wire [7:0] rand_byte = {random_bit_7, random_bit_6, random_bit_5, random_bit_4,
                             random_bit_3, random_bit_2, random_bit_1, random_bit_0};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            basis_out <= 1'b0;
        else if (enable)
            basis_out <= (rand_byte >= basis_prob_z) ? 1'b1 : 1'b0;
    end

endmodule
