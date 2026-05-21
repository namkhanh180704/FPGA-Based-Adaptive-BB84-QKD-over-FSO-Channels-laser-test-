// ============================================================
// alice_top_nexys3.v — Alice (Transmitter) for Digilent Nexys 3
// Board: Digilent Nexys 3 (Xilinx Spartan-6 XC6SLX16, 100 MHz)
// ============================================================
//
// PORT FROM DE1 → Nexys 3:
//   - Clock: 100 MHz (was 50 MHz on DE1)
//   - All slot_width doubled (time stays the same)
//   - Buttons: active-high (Nexys 3) vs active-low (DE1)
//   - LEDs: 8 LEDs (Nexys 3) vs 10+8 (DE1)
//   - No 7-seg on Nexys 3 (removed hex_display)
//   - TRNG: XILINX mode (LUT1 primitives)
//   - GPIO: JA pmod for laser/wire output
//
// UART PROTOCOL (same as DE1 version):
//   PC → FPGA:
//     Data byte:    any (plaintext to transmit)
//     Command:      {0xCC, mode[1:0], 0x55}
//   FPGA → PC:
//     Report:       {0xAA, plaintext, basis_byte, 0x55}
//
// CONNECTIONS:
//   JA[0] → Laser driver / wire to Bob
//   JA[1] → TX active indicator (debug)
//   USB-UART ↔ PC
//
// SWITCHES:
//   SW[0]: Enable transmission (must be ON)
//   SW[7]: Force LFSR mode (bypass TRNG)
//
// BUTTONS:
//   BTNR: Reset (active high on Nexys 3)
// ============================================================

module alice_top_nexys3 (
    input  wire        CLK_100MHZ,
    input  wire        BTNR,           // Reset (active high)
    input  wire [7:0]  SW,
    input  wire        UART_RX,        // From PC
    output wire        UART_TX,        // To PC
    output wire        JA0,            // Laser / wire output
    output wire        JA1,            // TX active indicator
    output reg  [7:0]  LED
);

    localparam CLK_FREQ = 100_000_000;
    localparam BAUD     = 115_200;

    // ---- Adaptive parameters (updated by PC commands) ----
    reg [3:0]  adp_power;
    reg [7:0]  adp_basis_thresh;
    reg [23:0] adp_slot_width;
    reg [1:0]  adp_mode;

    // Mode parameter LUT — ALL slot widths are 100MHz cycles
    // 20ms = 2,000,000 cycles @ 100MHz (was 1,000,000 @ 50MHz)
    localparam [3:0]  PWR_AGG = 4'd6,   PWR_MOD = 4'd10,  PWR_CON = 4'd15,  PWR_PAU = 4'd0;
    localparam [7:0]  BAS_AGG = 8'd128, BAS_MOD = 8'd154, BAS_CON = 8'd204, BAS_PAU = 8'd128;
    localparam [23:0] SLT_AGG = 24'd2_000_000, // 5ms @ 100MHz
                      SLT_MOD = 24'd2_000_000, // 5ms @ 100MHz
                      SLT_CON = 24'd2_000_000, // 5ms @ 100MHz
                      SLT_PAU = 24'd2_000_000;

    // FSM states
    localparam S_IDLE         = 4'd0;
    localparam S_LOAD_BIT     = 4'd1;
    localparam S_GEN_BASIS    = 4'd2;
    localparam S_ENCODE       = 4'd3;
    localparam S_TX_START     = 4'd4;
    localparam S_TX_WAIT      = 4'd5;
    localparam S_NEXT_BIT     = 4'd6;
    localparam S_REPORT_SYNC  = 4'd7;
    localparam S_REPORT_DATA  = 4'd8;
    localparam S_REPORT_BASIS = 4'd9;
    localparam S_REPORT_END   = 4'd10;
    localparam S_DONE         = 4'd11;

    wire rst_n = ~BTNR;  // Nexys 3: buttons are active-high
    wire clk   = CLK_100MHZ;

    // ============================================================
    // UART: PC interface
    // ============================================================
    wire [7:0] pc_rx_data;
    wire       pc_rx_valid;
    uart_rx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) u_pc_rx (
        .clk(clk), .rst_n(rst_n), .rx_in(UART_RX),
        .rx_data(pc_rx_data), .rx_valid(pc_rx_valid), .rx_busy()
    );

    reg [7:0] pc_tx_data;
    reg       pc_tx_start;
    wire      pc_tx_busy;
    uart_tx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) u_pc_tx (
        .clk(clk), .rst_n(rst_n),
        .tx_data(pc_tx_data), .tx_start(pc_tx_start),
        .tx_out(UART_TX), .tx_busy(pc_tx_busy)
    );

    // ============================================================
    // COMMAND PARSER: detect {0xCC, mode, 0x55}
    // ============================================================
    reg [1:0] cmd_state;
    reg [7:0] cmd_mode_byte;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cmd_state <= 0;
            adp_power <= PWR_CON;
            adp_basis_thresh <= BAS_CON;
            adp_slot_width <= SLT_CON;
            adp_mode <= 2'd2;
        end else if (pc_rx_valid && state == S_IDLE) begin
            case (cmd_state)
                2'd0: begin
                    if (pc_rx_data == 8'hCC)
                        cmd_state <= 2'd1;
                end
                2'd1: begin
                    cmd_mode_byte <= pc_rx_data;
                    cmd_state <= 2'd2;
                end
                2'd2: begin
                    if (pc_rx_data == 8'h55) begin
                        case (cmd_mode_byte[1:0])
                            2'd0: begin
                                adp_power <= PWR_AGG;
                                adp_basis_thresh <= BAS_AGG;
                                adp_slot_width <= SLT_AGG;
                                adp_mode <= 2'd0;
                            end
                            2'd1: begin
                                adp_power <= PWR_MOD;
                                adp_basis_thresh <= BAS_MOD;
                                adp_slot_width <= SLT_MOD;
                                adp_mode <= 2'd1;
                            end
                            2'd2: begin
                                adp_power <= PWR_CON;
                                adp_basis_thresh <= BAS_CON;
                                adp_slot_width <= SLT_CON;
                                adp_mode <= 2'd2;
                            end
                            2'd3: begin
                                adp_power <= PWR_PAU;
                                adp_basis_thresh <= BAS_PAU;
                                adp_slot_width <= SLT_PAU;
                                adp_mode <= 2'd3;
                            end
                        endcase
                    end
                    cmd_state <= 2'd0;
                end
                default: cmd_state <= 2'd0;
            endcase
        end
    end

    wire rx_is_data = pc_rx_valid && (cmd_state == 0) && (pc_rx_data != 8'hCC);

    // ============================================================
    // TRNG with LFSR fallback
    // ============================================================
    wire       trng_bit_raw;
    wire [7:0] trng_byte_raw;
    trng_random #(.SEED(16'h0000)) u_trng (
        .clk(clk), .rst_n(rst_n), .enable(1'b1),
        .random_bit(trng_bit_raw), .random_byte(trng_byte_raw)
    );

    // LFSR fallback
    reg [15:0] lfsr_fallback;
    reg [7:0]  lfsr_byte;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lfsr_fallback <= 16'hACE1;
            lfsr_byte <= 8'hA5;
        end else begin
            lfsr_fallback <= {lfsr_fallback[14:0],
                              lfsr_fallback[15] ^ lfsr_fallback[13] ^
                              lfsr_fallback[12] ^ lfsr_fallback[10]};
            // Simple byte generation from LFSR
            lfsr_byte <= lfsr_fallback[15:8] ^ lfsr_fallback[7:0];
        end
    end

    // TRNG health check
    reg [9:0]  health_cnt;
    reg [9:0]  health_transitions;
    reg        health_ok;
    reg        trng_prev;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            health_cnt <= 0; health_transitions <= 0;
            health_ok <= 0; trng_prev <= 0;
        end else begin
            trng_prev <= trng_bit_raw;
            health_cnt <= health_cnt + 1'b1;
            if (health_cnt == 10'd0) begin
                health_ok <= (health_transitions > 10'd10);
                health_transitions <= 0;
            end else if (trng_bit_raw != trng_prev)
                health_transitions <= health_transitions + 1'b1;
        end
    end

    wire use_trng = health_ok & ~SW[7];
    wire [7:0] trng_byte = use_trng ? trng_byte_raw : lfsr_byte;

    // Biased basis selection using adaptive threshold
    wire basis_biased = (trng_byte >= adp_basis_thresh) ? 1'b1 : 1'b0;

    // ============================================================
    // Alice Encoder
    // ============================================================
    reg        alice_data, alice_basis;
    wire [1:0] alice_qubit;
    alice u_alice (
        .a(alice_data), .b(alice_basis), .qubit(alice_qubit)
    );

    // ============================================================
    // OOK TX
    // ============================================================
    reg  tx_start;
    wire tx_serial, tx_done, tx_active;
    ook_tx_serializer u_ook_tx (
        .clk(clk), .rst_n(rst_n),
        .tx_start(tx_start), .qubit_in(alice_qubit),
        .slot_width(adp_slot_width),
        .serial_out(tx_serial), .frame_done(tx_done),
        .tx_active(tx_active)
    );

    // ============================================================
    // PWM — fixed version (no glitch at power=15)
    // ============================================================
    wire tx_powered;
    pwm_power u_pwm (
        .clk(clk), .rst_n(rst_n),
        .power_level(adp_power),
        .signal_in(tx_serial), .signal_out(tx_powered)
    );

    assign JA0 = tx_powered;   // Laser / wire output
    assign JA1 = tx_active;    // Debug: TX active

    // ============================================================
    // MAIN FSM
    // ============================================================
    reg [3:0]  state;
    reg [7:0]  plaintext;
    reg [2:0]  bit_idx;
    reg [7:0]  basis_buf, data_buf;
    reg [15:0] cnt_sent;
    reg        uart_wait;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;  bit_idx <= 0;
            plaintext <= 0;   basis_buf <= 0;  data_buf <= 0;
            alice_data <= 0;  alice_basis <= 0;
            tx_start <= 0;    pc_tx_start <= 0;  pc_tx_data <= 0;
            cnt_sent <= 0;    uart_wait <= 0;
            LED <= 0;
        end else begin
            tx_start    <= 0;
            pc_tx_start <= 0;

            // LED indicators (8 LEDs on Nexys 3)
            LED[7]   <= (state == S_IDLE);
            LED[6]   <= tx_active;
            LED[5]   <= (state >= S_REPORT_SYNC);
            LED[4:3] <= adp_mode;
            LED[2]   <= (adp_mode == 2'd3);  // PAUSE mode
            LED[1]   <= use_trng;             // TRNG health
            LED[0]   <= cnt_sent[0];          // Activity blinker

            case (state)
                S_IDLE: begin
                    uart_wait <= 0;
                    if (rx_is_data && SW[0] && adp_mode != 2'd3) begin
                        plaintext <= pc_rx_data;
                        bit_idx   <= 0;
                        basis_buf <= 0;
                        data_buf  <= 0;
                        state     <= S_LOAD_BIT;
                    end
                end

                S_LOAD_BIT: begin
                    alice_data            <= plaintext[bit_idx];
                    data_buf[bit_idx]     <= plaintext[bit_idx];
                    state <= S_GEN_BASIS;
                end

                S_GEN_BASIS: begin
                    alice_basis           <= basis_biased;
                    basis_buf[bit_idx]    <= basis_biased;
                    state <= S_ENCODE;
                end

                S_ENCODE: state <= S_TX_START;

                S_TX_START: begin
                    tx_start <= 1;
                    state    <= S_TX_WAIT;
                end

                S_TX_WAIT:
                    if (tx_done) begin
                        cnt_sent <= cnt_sent + 1;
                        state    <= S_NEXT_BIT;
                    end

                S_NEXT_BIT:
                    if (bit_idx == 7)
                        state <= S_REPORT_SYNC;
                    else begin
                        bit_idx <= bit_idx + 1;
                        state   <= S_LOAD_BIT;
                    end

                // ---- Report: {0xAA, plaintext, basis, 0x55} ----
                S_REPORT_SYNC:
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= 8'hAA;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state <= S_REPORT_DATA;
                    end

                S_REPORT_DATA:
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= plaintext;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state <= S_REPORT_BASIS;
                    end

                S_REPORT_BASIS:
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= basis_buf;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state <= S_REPORT_END;
                    end

                S_REPORT_END:
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= 8'h55;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state <= S_DONE;
                    end

                S_DONE:
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy)
                        state <= S_IDLE;

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
