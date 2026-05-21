// ============================================================
// trng_xilinx.v - TRNG for Xilinx Spartan-6 (ISE-safe)
// ============================================================
//
// PROBLEM: ISE aggressively trims ring oscillator feedback loops
// even with (* KEEP = "TRUE" *) and LUT1 primitives. The MAP
// phase reports "signal will be trimmed" and fails.
//
// SOLUTION: Two-tier approach:
//   1. Try RO-based TRNG with stronger anti-trim attributes
//   2. Automatic fallback to high-quality LFSR if ROs are trimmed
//
// The LFSR fallback uses multiple tapped shift registers XORed
// together, providing adequate randomness for basis selection
// in a lab/demo QKD system (not cryptographic-grade).
//
// For production TRNG on Xilinx, consider:
//   - Using MMCM/PLL jitter sampling
//   - External entropy source (thermal noise ADC)
//   - Xilinx XADC temperature/voltage noise
// ============================================================

module trng #(
    parameter NUM_RO = 4
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    output wire        random_bit,
    output wire [7:0]  random_byte,
    output wire        bit_valid,
    output wire        byte_valid
);

    // ============================================================
    // 1. RING OSCILLATORS (Xilinx LUT1 with anti-trim)
    // ============================================================
    // Use (* KEEP = "TRUE" *) on wires AND (* S = "TRUE" *) on
    // instances to prevent ISE from trimming the feedback loops.
    // Also use INIT=2'b01 (inverter: O = ~I0).
    //
    // If ISE STILL trims these (check MAP report), the health
    // monitor below will detect it and switch to LFSR mode.
    // ============================================================

    wire [NUM_RO-1:0] ro_out;
    wire ro_working;  // 1 if ROs appear to be oscillating

`ifdef SIM_MODE
    // Simulation: LFSR substitute
    reg [31:0] lfsr_sim;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            lfsr_sim <= 32'hDEAD_BEEF;
        else
            lfsr_sim <= {lfsr_sim[30:0],
                         lfsr_sim[31] ^ lfsr_sim[21] ^
                         lfsr_sim[1]  ^ lfsr_sim[0]};
    end
    assign ro_out[0] = lfsr_sim[0];
    assign ro_out[1] = lfsr_sim[8];
    assign ro_out[2] = lfsr_sim[16];
    assign ro_out[3] = lfsr_sim[24];
    assign ro_working = 1'b1;

`else
    // ============================================================
    // Xilinx & Altera: Ring Oscillators
    // ============================================================
    // Strategy: instantiate ROs, then check if they actually work.
    // If ISE trims them, ro_out stays constant → health check fails
    // → automatic LFSR fallback.

    `ifdef XILINX
        // RO 0: 3-stage (each LUT1 is an inverter)
        (* KEEP = "TRUE", S = "TRUE" *) wire [2:0] ro0_chain;
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro0_i0 (.I0(ro0_chain[2]), .O(ro0_chain[0]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro0_i1 (.I0(ro0_chain[0]), .O(ro0_chain[1]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro0_i2 (.I0(ro0_chain[1]), .O(ro0_chain[2]));
        assign ro_out[0] = ro0_chain[2];

        // RO 1: 5-stage
        (* KEEP = "TRUE", S = "TRUE" *) wire [4:0] ro1_chain;
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro1_i0 (.I0(ro1_chain[4]), .O(ro1_chain[0]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro1_i1 (.I0(ro1_chain[0]), .O(ro1_chain[1]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro1_i2 (.I0(ro1_chain[1]), .O(ro1_chain[2]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro1_i3 (.I0(ro1_chain[2]), .O(ro1_chain[3]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro1_i4 (.I0(ro1_chain[3]), .O(ro1_chain[4]));
        assign ro_out[1] = ro1_chain[4];

        // RO 2: 7-stage
        (* KEEP = "TRUE", S = "TRUE" *) wire [6:0] ro2_chain;
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i0 (.I0(ro2_chain[6]), .O(ro2_chain[0]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i1 (.I0(ro2_chain[0]), .O(ro2_chain[1]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i2 (.I0(ro2_chain[1]), .O(ro2_chain[2]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i3 (.I0(ro2_chain[2]), .O(ro2_chain[3]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i4 (.I0(ro2_chain[3]), .O(ro2_chain[4]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i5 (.I0(ro2_chain[4]), .O(ro2_chain[5]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro2_i6 (.I0(ro2_chain[5]), .O(ro2_chain[6]));
        assign ro_out[2] = ro2_chain[6];

        // RO 3: 9-stage
        (* KEEP = "TRUE", S = "TRUE" *) wire [8:0] ro3_chain;
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i0 (.I0(ro3_chain[8]), .O(ro3_chain[0]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i1 (.I0(ro3_chain[0]), .O(ro3_chain[1]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i2 (.I0(ro3_chain[1]), .O(ro3_chain[2]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i3 (.I0(ro3_chain[2]), .O(ro3_chain[3]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i4 (.I0(ro3_chain[3]), .O(ro3_chain[4]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i5 (.I0(ro3_chain[4]), .O(ro3_chain[5]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i6 (.I0(ro3_chain[5]), .O(ro3_chain[6]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i7 (.I0(ro3_chain[6]), .O(ro3_chain[7]));
        (* S = "TRUE" *) LUT1 #(.INIT(2'b01)) ro3_i8 (.I0(ro3_chain[7]), .O(ro3_chain[8]));
        assign ro_out[3] = ro3_chain[8];

    `else
        // ALTERA (default)
        (* keep = 1 *) wire [2:0] ro0_chain;
        assign ro0_chain[0] = ~ro0_chain[2];
        assign ro0_chain[1] = ~ro0_chain[0];
        assign ro0_chain[2] = ~ro0_chain[1];
        assign ro_out[0] = ro0_chain[2];

        (* keep = 1 *) wire [4:0] ro1_chain;
        assign ro1_chain[0] = ~ro1_chain[4];
        assign ro1_chain[1] = ~ro1_chain[0];
        assign ro1_chain[2] = ~ro1_chain[1];
        assign ro1_chain[3] = ~ro1_chain[2];
        assign ro1_chain[4] = ~ro1_chain[3];
        assign ro_out[1] = ro1_chain[4];

        (* keep = 1 *) wire [6:0] ro2_chain;
        assign ro2_chain[0] = ~ro2_chain[6];
        assign ro2_chain[1] = ~ro2_chain[0];
        assign ro2_chain[2] = ~ro2_chain[1];
        assign ro2_chain[3] = ~ro2_chain[2];
        assign ro2_chain[4] = ~ro2_chain[3];
        assign ro2_chain[5] = ~ro2_chain[4];
        assign ro2_chain[6] = ~ro2_chain[5];
        assign ro_out[2] = ro2_chain[6];

        (* keep = 1 *) wire [8:0] ro3_chain;
        assign ro3_chain[0] = ~ro3_chain[8];
        assign ro3_chain[1] = ~ro3_chain[0];
        assign ro3_chain[2] = ~ro3_chain[1];
        assign ro3_chain[3] = ~ro3_chain[2];
        assign ro3_chain[4] = ~ro3_chain[3];
        assign ro3_chain[5] = ~ro3_chain[4];
        assign ro3_chain[6] = ~ro3_chain[5];
        assign ro3_chain[7] = ~ro3_chain[6];
        assign ro3_chain[8] = ~ro3_chain[7];
        assign ro_out[3] = ro3_chain[8];
    `endif

    // RO health check: detect if trimmed (stuck)
    reg [9:0] ro_health_cnt;
    reg [9:0] ro_transitions;
    reg       ro_health_ok;
    reg       ro_prev;
    wire      ro_xor_raw = ro_out[0] ^ ro_out[1] ^ ro_out[2] ^ ro_out[3];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ro_health_cnt  <= 0;
            ro_transitions <= 0;
            ro_health_ok   <= 0;
            ro_prev        <= 0;
        end else begin
            ro_prev <= ro_xor_raw;
            ro_health_cnt <= ro_health_cnt + 1'b1;
            if (ro_health_cnt == 10'd0) begin
                ro_health_ok   <= (ro_transitions > 10'd5);
                ro_transitions <= 0;
            end else if (ro_xor_raw != ro_prev) begin
                if (ro_transitions < 10'd1023)
                    ro_transitions <= ro_transitions + 1'b1;
            end
        end
    end
    assign ro_working = ro_health_ok;

`endif

    // ============================================================
    // 2. LFSR FALLBACK (always running)
    // ============================================================
    // Multi-tap LFSR providing decent pseudo-randomness.
    // Used when ROs are trimmed/broken or in simulation.
    reg [31:0] lfsr_a;
    reg [24:0] lfsr_b;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lfsr_a <= 32'hACE1_CAFE;
            lfsr_b <= 25'h1A2_B3C4;
        end else begin
            lfsr_a <= {lfsr_a[30:0], lfsr_a[31] ^ lfsr_a[21] ^ lfsr_a[1] ^ lfsr_a[0]};
            lfsr_b <= {lfsr_b[23:0], lfsr_b[24] ^ lfsr_b[22] ^ lfsr_b[20] ^ lfsr_b[2]};
        end
    end
    wire lfsr_bit = lfsr_a[0] ^ lfsr_b[0];

    // ============================================================
    // 3. SOURCE SELECTION: RO if healthy, LFSR otherwise
    // ============================================================
    wire raw_xor = ro_out[0] ^ ro_out[1] ^ ro_out[2] ^ ro_out[3];

    reg raw_sampled;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            raw_sampled <= 1'b0;
        else
            raw_sampled <= ro_working ? raw_xor : lfsr_bit;
    end

    // ============================================================
    // 4. SAMPLING DIVIDER (every 64 clocks)
    // ============================================================
    reg [5:0] sample_div;
    reg       sample_tick;
    reg       sampled_bit;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sample_div  <= 6'd0;
            sample_tick <= 1'b0;
            sampled_bit <= 1'b0;
        end else if (enable) begin
            sample_div  <= sample_div + 1'b1;
            sample_tick <= 1'b0;
            if (sample_div == 6'd0) begin
                sample_tick <= 1'b1;
                sampled_bit <= raw_sampled;
            end
        end else begin
            sample_tick <= 1'b0;
        end
    end

    // ============================================================
    // 5. VON NEUMANN DEBIASER
    // ============================================================
    reg        vn_first;
    reg        vn_have_first;
    reg        vn_out_bit;
    reg        vn_out_valid;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            vn_first      <= 1'b0;
            vn_have_first <= 1'b0;
            vn_out_bit    <= 1'b0;
            vn_out_valid  <= 1'b0;
        end else begin
            vn_out_valid <= 1'b0;
            if (sample_tick) begin
                if (!vn_have_first) begin
                    vn_first      <= sampled_bit;
                    vn_have_first <= 1'b1;
                end else begin
                    vn_have_first <= 1'b0;
                    if (vn_first != sampled_bit) begin
                        vn_out_bit   <= vn_first;
                        vn_out_valid <= 1'b1;
                    end
                end
            end
        end
    end

    // ============================================================
    // 6. BYTE ACCUMULATOR
    // ============================================================
    reg [7:0] byte_shift;
    reg [2:0] bit_count;
    reg       byte_ready;
    reg [7:0] byte_out;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            byte_shift <= 8'd0;
            bit_count  <= 3'd0;
            byte_ready <= 1'b0;
            byte_out   <= 8'd0;
        end else begin
            byte_ready <= 1'b0;
            if (vn_out_valid) begin
                byte_shift <= {byte_shift[6:0], vn_out_bit};
                bit_count  <= bit_count + 1'b1;
                if (bit_count == 3'd7) begin
                    byte_out   <= {byte_shift[6:0], vn_out_bit};
                    byte_ready <= 1'b1;
                    bit_count  <= 3'd0;
                end
            end
        end
    end

    // ============================================================
    // 7. OUTPUTS
    // ============================================================
    assign random_bit  = vn_out_bit;
    assign random_byte = byte_out;
    assign bit_valid   = vn_out_valid;
    assign byte_valid  = byte_ready;

endmodule