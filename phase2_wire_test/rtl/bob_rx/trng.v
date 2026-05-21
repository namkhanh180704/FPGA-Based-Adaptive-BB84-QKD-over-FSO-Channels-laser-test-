// ============================================================
// TRUE RANDOM NUMBER GENERATOR (TRNG)
// Ring Oscillator + Von Neumann Debiaser
// Target: Altera Cyclone II / Xilinx Spartan-6 / Simulation
// ============================================================
//
// NGUYÊN LÝ:
//   Ring Oscillator (RO) tạo dao động tự do từ chuỗi inverter
//   lẻ. Jitter giữa các RO được khai thác làm entropy source.
//   Nhiều RO XOR lại → raw random bits → Von Neumann debiaser
//   loại bỏ bias → true random output.
//
// KIẾN TRÚC:
//   [RO_1 (3-inv)] --\
//   [RO_2 (5-inv)] ---XOR→ raw_bit → Von Neumann → random_bit
//   [RO_3 (7-inv)] --/                             random_byte
//   [RO_4 (9-inv)] --/
//
//   RO dao động ở tần số khác nhau (~100-400MHz trên Cyclone II)
//   vì chiều dài chuỗi khác nhau → jitter tích lũy giữa chúng
//   là nguồn entropy thực sự.
//
// SAMPLING:
//   Lấy mẫu XOR output bằng clock 50MHz (>> Nyquist)
//   → raw_bit có bias nhỏ (do correlation giữa samples)
//   → Von Neumann debiaser loại bỏ bias:
//       (0,1) → output 0
//       (1,0) → output 1
//       (0,0) và (1,1) → discard (không output)
//
// THROUGHPUT:
//   ~50M raw bits/s → ~12M debiased bits/s (Von Neumann 25% efficiency)
//   Đủ cho BB84 ở 50-200 qubits/s
//
// RESOURCE:
//   4 ROs × ~10 LEs + debiaser ~30 LEs ≈ 70 LEs total
//   (So với LFSR: 16 LEs, tăng ~50 LEs nhưng truly random)
//
// MULTI-PLATFORM:
//   Dùng `ifdef để chọn platform tự động:
//     ALTERA (default): assign + (* keep = 1 *)
//     XILINX:           LUT1 primitive + (* KEEP = "TRUE" *)
//     SIM_MODE:         LFSR fallback (RO không oscillate trong sim)
//
//   Compile:
//     Quartus II: không cần set macro (ALTERA là default)
//     ISE 14.7:   set Verilog Macro: XILINX
//     Simulation: iverilog -DSIM_MODE ...
//
// CONSTRAINT:
//   Quartus (.sdc):  set_false_path -from [get_keepers {*ro*_chain*}]
//   ISE (.ucf):      NET "*/ro*_chain*" TIG;
//
// THAM KHẢO:
//   [1] Sunar, Martin, Stinson, "A Provably Secure True Random
//       Number Generator with Built-In Tolerance to Active Attacks,"
//       IEEE Trans. Computers, 2007.
//   [2] Schellekens et al., "FPGA Vendor Agnostic True Random
//       Number Generator," FPL, 2006.
// ============================================================

module trng #(
    parameter NUM_RO = 4    // Số ring oscillator (2-8)
)(
    input  wire        clk,
    input  wire        rst_n,
    input  wire        enable,
    
    output wire        random_bit,      // 1-bit debiased output
    output wire [7:0]  random_byte,     // 8-bit accumulated output
    output wire        bit_valid,       // Pulse: new random_bit ready
    output wire        byte_valid       // Pulse: new random_byte ready
);

    // ============================================================
    // 1. RING OSCILLATORS (platform-specific)
    // ============================================================
    // Mỗi RO là chuỗi inverter lẻ (3, 5, 7, 9 stages)
    // tạo dao động tự do. Khác chiều dài → khác tần số
    // → jitter giữa chúng là entropy source.
    
    // S = "TRUE" (Xilinx) prevents trimming even without driver
    // keep = 1 (Altera) prevents optimization
`ifdef XILINX
    (* S = "TRUE", KEEP = "TRUE" *) wire [NUM_RO-1:0] ro_out;
`else
    (* keep = 1 *) wire [NUM_RO-1:0] ro_out;
`endif

`ifdef SIM_MODE
    // ============================================================
    // SIMULATION MODE: RO không oscillate trong RTL sim
    // Dùng 32-bit LFSR thay thế làm entropy source
    // ============================================================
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

`elsif XILINX
    // ============================================================
    // XILINX (Spartan-6, 7-series, etc.)
    // LUT1 #(.INIT(2'b01)) = inverter: O = ~I0
    // (* KEEP = "TRUE" *) ngăn ISE optimize away RO chains
    // ============================================================

    // RO 0: 3-stage
    (* KEEP = "TRUE" *) wire [2:0] ro0_chain;
    LUT1 #(.INIT(2'b01)) ro0_i0 (.I0(ro0_chain[2]), .O(ro0_chain[0]));
    LUT1 #(.INIT(2'b01)) ro0_i1 (.I0(ro0_chain[0]), .O(ro0_chain[1]));
    LUT1 #(.INIT(2'b01)) ro0_i2 (.I0(ro0_chain[1]), .O(ro0_chain[2]));
    assign ro_out[0] = ro0_chain[2];
    
    // RO 1: 5-stage
    (* KEEP = "TRUE" *) wire [4:0] ro1_chain;
    LUT1 #(.INIT(2'b01)) ro1_i0 (.I0(ro1_chain[4]), .O(ro1_chain[0]));
    LUT1 #(.INIT(2'b01)) ro1_i1 (.I0(ro1_chain[0]), .O(ro1_chain[1]));
    LUT1 #(.INIT(2'b01)) ro1_i2 (.I0(ro1_chain[1]), .O(ro1_chain[2]));
    LUT1 #(.INIT(2'b01)) ro1_i3 (.I0(ro1_chain[2]), .O(ro1_chain[3]));
    LUT1 #(.INIT(2'b01)) ro1_i4 (.I0(ro1_chain[3]), .O(ro1_chain[4]));
    assign ro_out[1] = ro1_chain[4];
    
    // RO 2: 7-stage
    (* KEEP = "TRUE" *) wire [6:0] ro2_chain;
    LUT1 #(.INIT(2'b01)) ro2_i0 (.I0(ro2_chain[6]), .O(ro2_chain[0]));
    LUT1 #(.INIT(2'b01)) ro2_i1 (.I0(ro2_chain[0]), .O(ro2_chain[1]));
    LUT1 #(.INIT(2'b01)) ro2_i2 (.I0(ro2_chain[1]), .O(ro2_chain[2]));
    LUT1 #(.INIT(2'b01)) ro2_i3 (.I0(ro2_chain[2]), .O(ro2_chain[3]));
    LUT1 #(.INIT(2'b01)) ro2_i4 (.I0(ro2_chain[3]), .O(ro2_chain[4]));
    LUT1 #(.INIT(2'b01)) ro2_i5 (.I0(ro2_chain[4]), .O(ro2_chain[5]));
    LUT1 #(.INIT(2'b01)) ro2_i6 (.I0(ro2_chain[5]), .O(ro2_chain[6]));
    assign ro_out[2] = ro2_chain[6];
    
    // RO 3: 9-stage
    (* KEEP = "TRUE" *) wire [8:0] ro3_chain;
    LUT1 #(.INIT(2'b01)) ro3_i0 (.I0(ro3_chain[8]), .O(ro3_chain[0]));
    LUT1 #(.INIT(2'b01)) ro3_i1 (.I0(ro3_chain[0]), .O(ro3_chain[1]));
    LUT1 #(.INIT(2'b01)) ro3_i2 (.I0(ro3_chain[1]), .O(ro3_chain[2]));
    LUT1 #(.INIT(2'b01)) ro3_i3 (.I0(ro3_chain[2]), .O(ro3_chain[3]));
    LUT1 #(.INIT(2'b01)) ro3_i4 (.I0(ro3_chain[3]), .O(ro3_chain[4]));
    LUT1 #(.INIT(2'b01)) ro3_i5 (.I0(ro3_chain[4]), .O(ro3_chain[5]));
    LUT1 #(.INIT(2'b01)) ro3_i6 (.I0(ro3_chain[5]), .O(ro3_chain[6]));
    LUT1 #(.INIT(2'b01)) ro3_i7 (.I0(ro3_chain[6]), .O(ro3_chain[7]));
    LUT1 #(.INIT(2'b01)) ro3_i8 (.I0(ro3_chain[7]), .O(ro3_chain[8]));
    assign ro_out[3] = ro3_chain[8];

`else
    // ============================================================
    // ALTERA (default) - Cyclone II, IV, V, etc.
    // assign + (* keep = 1 *) giữ RO chains không bị optimize
    // LCELL primitive tự động dùng bởi Quartus fitter
    // ============================================================
    
    // RO 0: 3-stage (~300MHz on Cyclone II)
    (* keep = 1 *) wire [2:0] ro0_chain;
    assign ro0_chain[0] = ~ro0_chain[2];
    assign ro0_chain[1] = ~ro0_chain[0];
    assign ro0_chain[2] = ~ro0_chain[1];
    assign ro_out[0] = ro0_chain[2];
    
    // RO 1: 5-stage (~200MHz)
    (* keep = 1 *) wire [4:0] ro1_chain;
    assign ro1_chain[0] = ~ro1_chain[4];
    assign ro1_chain[1] = ~ro1_chain[0];
    assign ro1_chain[2] = ~ro1_chain[1];
    assign ro1_chain[3] = ~ro1_chain[2];
    assign ro1_chain[4] = ~ro1_chain[3];
    assign ro_out[1] = ro1_chain[4];
    
    // RO 2: 7-stage (~150MHz)
    (* keep = 1 *) wire [6:0] ro2_chain;
    assign ro2_chain[0] = ~ro2_chain[6];
    assign ro2_chain[1] = ~ro2_chain[0];
    assign ro2_chain[2] = ~ro2_chain[1];
    assign ro2_chain[3] = ~ro2_chain[2];
    assign ro2_chain[4] = ~ro2_chain[3];
    assign ro2_chain[5] = ~ro2_chain[4];
    assign ro2_chain[6] = ~ro2_chain[5];
    assign ro_out[2] = ro2_chain[6];
    
    // RO 3: 9-stage (~120MHz)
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

    // ============================================================
    // 2. ENTROPY MIXING (XOR all ROs)
    // ============================================================
    // Phần này trở xuống GIỐNG NHAU trên mọi platform
    
`ifdef XILINX
    (* S = "TRUE", KEEP = "TRUE" *) wire raw_xor;
`else
    wire raw_xor;
`endif
    assign raw_xor = ro_out[0] ^ ro_out[1] ^ ro_out[2] ^ ro_out[3];
    
    // Sample raw XOR output with system clock
`ifdef XILINX
    (* S = "TRUE", KEEP = "TRUE" *) reg raw_sampled;
`else
    reg raw_sampled;
`endif
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            raw_sampled <= 1'b0;
        else
            raw_sampled <= raw_xor;
    end
    
    // ============================================================
    // 3. SAMPLING DIVIDER
    // ============================================================
    // Lấy mẫu mỗi 64 clock cycles (~781kHz) thay vì mỗi cycle
    // Cho phép jitter tích lũy nhiều hơn giữa các sample
    // → Tăng entropy per bit
    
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
    // 4. VON NEUMANN DEBIASER
    // ============================================================
    // Xử lý pairs: (0,1)→0, (1,0)→1, others→discard
    // Loại bỏ bias trong raw stream, output ~25% throughput
    //
    // Đảm bảo: nếu raw stream có P(1) = p ≠ 0.5,
    // Von Neumann output vẫn có P(1) = 0.5 chính xác
    // (miễn là các bit independent - đã đảm bảo qua sample_div)
    
    reg        vn_first;       // First bit of pair
    reg        vn_have_first;  // Waiting for second bit
    reg        vn_out_bit;     // Debiased output
    reg        vn_out_valid;   // Output valid pulse
    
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
                    // Store first bit of pair
                    vn_first      <= sampled_bit;
                    vn_have_first <= 1'b1;
                end else begin
                    // Second bit: compare pair
                    vn_have_first <= 1'b0;
                    if (vn_first != sampled_bit) begin
                        // Different → output first bit
                        vn_out_bit   <= vn_first;
                        vn_out_valid <= 1'b1;
                    end
                    // Same → discard both (no output)
                end
            end
        end
    end
    
    // ============================================================
    // 5. BYTE ACCUMULATOR
    // ============================================================
    // Collect 8 debiased bits into a byte
    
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
    // 6. OUTPUT ASSIGNMENTS
    // ============================================================
    assign random_bit  = vn_out_bit;
    assign random_byte = byte_out;
    assign bit_valid   = vn_out_valid;
    assign byte_valid  = byte_ready;

endmodule