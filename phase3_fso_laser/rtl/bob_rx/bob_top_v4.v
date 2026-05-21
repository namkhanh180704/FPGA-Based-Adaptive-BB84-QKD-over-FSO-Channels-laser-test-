// ============================================================
// bob_top_v4.v — Bob (Receiver) — Wire + Laser (E3F-20L)
// Board: Digilent Nexys 3 (Xilinx Spartan-6, 100 MHz)
// ============================================================
//
// v4 changes vs v3:
//   - SW[2]: Signal inversion for E3F-20L NPN NO receiver
//     SW[2]=0: Direct (wire test mode)
//     SW[2]=1: Inverted (laser mode, E3F-20C1 NPN NO output)
//
// SWITCH MAP:
//   SW[0]:   Enable RX
//   SW[1:0]: Slot width (00=20ms, 01=10ms, 10=5ms, 11=20ms)
//   SW[2]:   Signal inversion (0=wire, 1=laser E3F NPN)
//   SW[7]:   Force LFSR mode (bypass TRNG)
//
// LED MAP:
//   LED[7]:   IDLE (ready)
//   LED[6]:   Signal detect
//   LED[5]:   RX active (frame arriving)
//   LED[4]:   Reporting to PC
//   LED[3]:   TRNG health
//   LED[2:0]: Current bit index
// ============================================================

module bob_top_v4 (
    input  wire        CLK_100MHZ,
    input  wire        BTNR,           // Reset (active high)
    input  wire [7:0]  SW,
    input  wire        UART_RX,
    output wire        UART_TX,
    input  wire        JA0,            // Quantum channel input
    output wire        JA1,            // RX active indicator
    output reg  [7:0]  LED
);

    localparam CLK_FREQ = 100_000_000;
    localparam BAUD     = 115_200;

    // ============================================================
    // SLOT WIDTH — SW[1:0] selects to match Alice mode
    // All values are in 100MHz clock cycles
    // ============================================================
    reg [23:0] slot_width;
    always @(*) begin
        case (SW[1:0])
            2'b00: slot_width = 24'd2_000_000; // 20ms — CON (default)
            2'b01: slot_width = 24'd1_000_000; // 10ms — MOD
            2'b10: slot_width = 24'd500_000;   //  5ms — AGG
            2'b11: slot_width = 24'd2_000_000; // 20ms — fallback
        endcase
    end

    // FSM states
    localparam S_IDLE        = 4'd0;
    localparam S_RX_WAIT     = 4'd1;
    localparam S_MEASURE     = 4'd2;
    localparam S_STORE       = 4'd3;
    localparam S_NEXT_BIT    = 4'd4;
    localparam S_REPORT_SYNC = 4'd5;
    localparam S_REPORT_DATA = 4'd6;
    localparam S_REPORT_BASIS= 4'd7;
    localparam S_REPORT_END  = 4'd8;
    localparam S_DONE        = 4'd9;

    wire rst_n = ~BTNR;
    wire clk   = CLK_100MHZ;

    // ============================================================
    // UART TX: PC interface
    // ============================================================
    reg [7:0] pc_tx_data;
    reg       pc_tx_start;
    wire      pc_tx_busy;
    uart_tx #(.CLK_FREQ(CLK_FREQ), .BAUD(BAUD)) u_pc_tx (
        .clk(clk), .rst_n(rst_n),
        .tx_data(pc_tx_data), .tx_start(pc_tx_start),
        .tx_out(UART_TX), .tx_busy(pc_tx_busy)
    );

    // ============================================================
    // TRNG with health monitoring + LFSR fallback
    // ============================================================
    wire trng_bit_raw;
    wire trng_bit_valid;
    trng_random #(.SEED(16'hBEEF)) u_trng (
        .clk(clk), .rst_n(rst_n), .enable(1'b1),
        .random_bit(trng_bit_raw), .random_byte()
    );

    // LFSR fallback (always running, for when TRNG fails)
    reg [15:0] lfsr_fallback;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            lfsr_fallback <= 16'hBEEF;
        else
            lfsr_fallback <= {lfsr_fallback[14:0],
                              lfsr_fallback[15] ^ lfsr_fallback[13] ^
                              lfsr_fallback[12] ^ lfsr_fallback[10]};
    end

    // TRNG health check: count transitions over 1024 cycles
    // If TRNG is working, trng_bit should toggle frequently
    // If stuck, transition count stays 0 → use LFSR
    reg [9:0]  health_cnt;
    reg [9:0]  health_transitions;
    reg        health_ok;
    reg        trng_prev;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            health_cnt <= 0;
            health_transitions <= 0;
            health_ok <= 0;
            trng_prev <= 0;
        end else begin
            trng_prev <= trng_bit_raw;
            health_cnt <= health_cnt + 1'b1;

            if (health_cnt == 10'd0) begin
                // End of window: check transitions
                health_ok <= (health_transitions > 10'd10); // At least 10 transitions
                health_transitions <= 0;
            end else if (trng_bit_raw != trng_prev) begin
                health_transitions <= health_transitions + 1'b1;
            end
        end
    end

    // Select random source: TRNG if healthy, LFSR if not
    // SW[7] = 1: force LFSR mode for debugging
    wire use_trng = health_ok & ~SW[7];
    wire trng_bit = use_trng ? trng_bit_raw : lfsr_fallback[0];

    // ============================================================
    // OOK RX — slot_width from SW[1:0]
    // Signal inversion: SW[2]=1 for E3F-20L NPN NO receiver
    //   NPN NO: laser ON → receiver triggers → output LOW (inverted)
    //   So we invert the input to restore correct polarity
    // ============================================================
    wire serial_in_raw = SW[2] ? ~JA0 : JA0;  // Invert for laser mode

    wire [1:0] rx_qubit;
    wire       rx_valid, rx_active, signal_detect;
    ook_rx_deserializer u_ook_rx (
        .clk(clk), .rst_n(rst_n),
        .serial_in(serial_in_raw),   // ← Use inverted/direct based on SW[2]
        .slot_width(slot_width),
        .qubit_out(rx_qubit),
        .qubit_valid(rx_valid),
        .rx_active(rx_active),
        .signal_detect(signal_detect)
    );
    assign JA1 = rx_active;

    // ============================================================
    // Bob Decoder
    // ============================================================
    reg        bob_basis;
    wire       bob_decoded;
    bob u_bob (
        .qubit(rx_qubit),
        .b_prime(bob_basis),
        .spy_control(1'b0),
        .a1(bob_decoded)
    );

    // ============================================================
    // MAIN FSM — with uart_wait fix
    // ============================================================
    reg [3:0]  state;
    reg [2:0]  bit_idx;
    reg [7:0]  bob_basis_buf;
    reg [7:0]  bob_data_buf;
    reg [15:0] cnt_received;
    reg        uart_wait;  // ← FIX: 1-cycle guard for tx_busy latency

    // Timeout: 2s without qubit → end byte reception
    reg [27:0] timeout_cnt;
    localparam TIMEOUT = 28'd200_000_000; // 2s @ 100MHz

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state         <= S_IDLE;
            bit_idx       <= 0;
            bob_basis_buf <= 0;
            bob_data_buf  <= 0;
            bob_basis     <= 0;
            pc_tx_start   <= 0;
            pc_tx_data    <= 0;
            cnt_received  <= 0;
            timeout_cnt   <= 0;
            uart_wait     <= 0;
            LED           <= 0;
        end else begin
            pc_tx_start <= 0;

            LED[7] <= (state == S_IDLE);        // Ready
            LED[6] <= signal_detect;            // Signal present
            LED[5] <= rx_active;                // Frame arriving
            LED[4] <= (state >= S_REPORT_SYNC); // Reporting
            LED[3] <= SW[2];                 // Laser mode (1=inverted input)
            LED[2:0] <= bit_idx;                // Current bit

            case (state)
                S_IDLE: begin
                    bit_idx       <= 0;
                    bob_basis_buf <= 0;
                    bob_data_buf  <= 0;
                    timeout_cnt   <= 0;
                    uart_wait     <= 0;
                    if (SW[0]) begin
                        bob_basis <= trng_bit;
                        bob_basis_buf[0] <= trng_bit;
                        state <= S_RX_WAIT;
                    end
                end

                S_RX_WAIT: begin
                    timeout_cnt <= timeout_cnt + 1;
                    if (rx_valid) begin
                        timeout_cnt <= 0;
                        state <= S_MEASURE;
                    end else if (timeout_cnt >= TIMEOUT) begin
                        if (bit_idx > 0)
                            state <= S_REPORT_SYNC;
                        else
                            state <= S_IDLE;
                    end
                end

                S_MEASURE:
                    state <= S_STORE;

                S_STORE: begin
                    bob_data_buf[bit_idx] <= bob_decoded;
                    cnt_received <= cnt_received + 1;
                    state <= S_NEXT_BIT;
                end

                S_NEXT_BIT:
                    if (bit_idx == 7)
                        state <= S_REPORT_SYNC;
                    else begin
                        bit_idx <= bit_idx + 1;
                        bob_basis <= trng_bit;
                        bob_basis_buf[bit_idx + 1] <= trng_bit;
                        state <= S_RX_WAIT;
                    end

                // ============================================================
                // UART Report: {0xBB, data, basis, 0x55}
                // FIX: uart_wait guards 1-cycle delay between tx_start pulse
                // and pc_tx_busy going HIGH. Without it, FSM advances too fast
                // and bytes get skipped.
                //
                // Pattern:
                //   1. Wait for !pc_tx_busy (UART idle)
                //   2. Fire pc_tx_start, set uart_wait=1
                //   3. Wait for pc_tx_busy to go HIGH (uart_wait phase)
                //   4. Clear uart_wait, advance to next state
                //   5. Next state waits for !pc_tx_busy again
                // ============================================================

                S_REPORT_SYNC: begin
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= 8'hBB;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state       <= S_REPORT_DATA;
                    end
                end

                S_REPORT_DATA: begin
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= bob_data_buf;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state       <= S_REPORT_BASIS;
                    end
                end

                S_REPORT_BASIS: begin
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= bob_basis_buf;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state       <= S_REPORT_END;
                    end
                end

                S_REPORT_END: begin
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy) begin
                        pc_tx_data  <= 8'h55;
                        pc_tx_start <= 1;
                        uart_wait   <= 1;
                        state       <= S_DONE;
                    end
                end

                S_DONE: begin
                    if (uart_wait) begin
                        if (pc_tx_busy) uart_wait <= 0;
                    end else if (!pc_tx_busy)
                        state <= S_IDLE;
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule
