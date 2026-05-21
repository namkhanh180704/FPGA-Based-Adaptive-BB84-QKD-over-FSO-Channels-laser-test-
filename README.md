# FPGA-Based Adaptive BB84 QKD over FSO Channels laser test

## Overview

This repository contains the complete hardware and software implementation of a three-phase BB84 Quantum Key Distribution (QKD) system over Free-Space Optical (FSO) channels, developed at the SPARC Lab, School of Electrical and Electronic Engineering, HUST.

The system demonstrates end-to-end quantum-secured communication: FPGA-generated QKD keys are used to encrypt data via AES-128, transmitted over TCP, and decrypted at the receiver — with the quantum channel implemented using a real laser link (KY-008 transmitter, LZ-03 photodetector).

**Key results:**
- Adaptive controller reduces QBER from **11.7% → 8.7%** at strong turbulence (σ²_R = 3.0), restoring positive SKR where fixed system yields zero
- SKR improved **2.04×** at moderate turbulence through Z-basis bias (η_sift: 50% → 68%)
- Dual-FPGA laser link achieves **QBER = 0.00%** over FSO channel
- FPGA processing achieves **~25× speedup** over equivalent MATLAB simulation

---

## Repository Structure

```
fpga_qkd_fso/
│
├── README.md
├── .gitignore
├── requirements.txt                    # Python dependencies
│
├── docs/
│   ├── paper/
│   │   └── T2025-PC-068_paper.pdf      # IEEE conference paper
│   └── slides/
│       └── HUST_SRC_2025-2026.pdf      # Presentation slides
│
├── phase1_adaptive_loopback/           # Altera DE1 (Cyclone II, 50 MHz)
│   ├── README.md
│   ├── rtl/
│   │   ├── qkd_top.v                   # Top-level module
│   │   ├── alice.v                     # BB84 encoder
│   │   ├── bob.v                       # BB84 decoder
│   │   ├── channel/
│   │   │   ├── gamma_gamma_emulator.v  # G-G turbulence emulator (ROM-based iCDF)
│   │   │   └── ook_channel_mux.v       # OOK channel multiplexer
│   │   ├── trng/
│   │   │   ├── trng.v                  # Ring-oscillator TRNG (LCELL primitives)
│   │   │   └── trng_random.v           # TRNG wrapper + Von Neumann debiaser
│   │   ├── modulation/
│   │   │   ├── ook_tx_serializer.v     # OOK TX: 4-slot frame [SYNC|BASIS|DATA|IDLE]
│   │   │   └── ook_rx_deserializer.v   # OOK RX: edge-triggered sync
│   │   ├── monitor/
│   │   │   ├── channel_monitor.v       # Sliding-window QBER/SNR statistics (Nw=256)
│   │   │   └── adaptive_controller.v  # 4-mode FSM: AGG/MOD/CON/PAU + hysteresis
│   │   ├── uart/
│   │   │   ├── uart_tx.v
│   │   │   └── uart_rx.v
│   │   └── pwm/
│   │       └── pwm_and_basis.v         # 10-bit PWM (16 levels) + basis threshold
│   ├── constraints/
│   │   └── de1.qsf                     # Quartus II pin assignments (DE1 board)
│   └── host/
│       └── monitor_logger.py           # Real-time UART logging + CSV export
│
├── phase2_wire_test/                   # Dual Digilent Nexys 3 (Spartan-6, 100 MHz)
│   ├── README.md                       # Wire-test debug guide + bug fix notes
│   ├── rtl/
│   │   ├── alice_tx/                   # Alice board (transmitter)
│   │   │   ├── alice_top_nexys3.v      # Top module (100 MHz, BTNR reset)
│   │   │   ├── alice.v                 # BB84 encoder
│   │   │   ├── ook_tx_serializer.v
│   │   │   ├── pwm_and_basis.v         # Fixed: power=15 bypass (no PWM glitch)
│   │   │   ├── trng.v                  # LUT1 primitive TRNG for Xilinx
│   │   │   ├── trng_random.v
│   │   │   ├── uart_rx.v
│   │   │   └── uart_tx.v
│   │   └── bob_rx/                     # Bob board (receiver)
│   │       ├── bob_top_v3.v            # Top module FIXED: uart_wait guard added
│   │       ├── bob.v                   # BB84 decoder
│   │       ├── ook_rx_deserializer.v
│   │       ├── trng.v
│   │       ├── trng_random.v
│   │       └── uart_tx.v
│   ├── constraints/
│   │   ├── alice_nexys3.ucf            # Alice Nexys 3 pin constraints
│   │   └── bob_nexys3.ucf              # Bob Nexys 3 pin constraints
│   └── host/
│       └── wire_test_v2.py             # Full QBER wire test (Alice + Bob simultaneous)
│
├── phase3_fso_laser/                   # Dual Nexys 3 + KY-008 laser → LZ-03 detector
│   ├── README.md
│   ├── rtl/                            # Same RTL as phase2 (shared modules)
│   │   ├── alice_tx/
│   │   └── bob_rx/
│   ├── constraints/
│   │   ├── alice_nexys3.ucf
│   │   └── bob_nexys3.ucf
│   ├── hardware/
│   │   └── schematics/
│   │       ├── tx_ky008_circuit.png    # Alice: JA0 → 330Ω → H1061 NPN → KY-008
│   │       └── rx_lz03_circuit.png     # Bob: LZ-03 → 4k7 pull-up → JA0 (10kΩ divider)
│   └── host/
│       ├── alice_qkd_file.py           # Alice: QKD key gen + AES-128 file/text TX
│       └── bob_qkd_file.py             # Bob: AES-128 file/text RX + MD5 verify
│
└── tools/
    ├── requirements.txt
    └── check_ports.py                  # Helper: list available COM ports
```

---

## System Architecture

### Phase 1 — Single FPGA Adaptive Loopback (Altera DE1)

```
TRNG(×3) → Alice (BB84 enc) → OOK TX → [PWM]
                                           ↓
                               Gamma-Gamma Emulator
                                           ↓
                       Bob (BB84 dec) ← OOK RX
                              ↓
                       Error Estimation
                              ↓
                       Channel Monitor (Nw=256)
                              ↓
                       Adaptive Controller → feedback → Alice/TX params
                              ↓
                       UART Reporter → RS-232 → PC
```

**Adaptive modes** (joint optimization of power `w`, basis bias `p_z`, slot width `T_s`):

| Mode | Condition | `w` | `p_z` | `T_s` |
|------|-----------|-----|--------|--------|
| AGG (Aggressive) | ê < 4%, ŝ > 180 | 6 | 50% | 5 ms |
| MOD (Moderate) | ê < 8%, ŝ > 100 | 10 | 60% | 20 ms |
| CON (Conservative) | ê < 15%, ŝ > 40 | 15 | 80% | 50 ms |
| PAU (Pause) | otherwise | — | — | — |

### Phase 2 — Dual-FPGA Wire Test (Nexys 3 ↔ Nexys 3)

Two Nexys 3 boards connected via a direct wire on JA0. Alice transmits OOK-encoded BB84 qubits; Bob decodes, reports via UART. `wire_test_v2.py` runs both ports simultaneously and reports full QBER analysis.

```
Alice Nexys3 JA0 (pin 1) ────wire──── Bob Nexys3 JA0 (pin 1)
Alice Nexys3 GND (pin 5) ────wire──── Bob Nexys3 GND (pin 5)
```

### Phase 3 — FSO Laser Link (KY-008 → LZ-03)

Real optical channel. Alice FPGA drives a KY-008 laser diode via NPN transistor (H1061, 330 Ω base resistor). Bob FPGA reads a LZ-03 phototransistor through a voltage divider (R1 = 4.7 kΩ pull-up, R2 = 10 kΩ to GND).

```
Alice Nexys3 JA0 → 330Ω → H1061 base
                           H1061 collector → KY-008 (laser)
                           H1061 emitter  → GND

Bob:  +5V → 4k7 → LZ-03 collector ──→ Bob Nexys3 JA0
                   LZ-03 emitter → 10kΩ → GND
```

After QBER = 0.00% is confirmed over the laser link, the host scripts (`alice_qkd_file.py` / `bob_qkd_file.py`) perform the full QKD → AES-128 → TCP pipeline.

---

## Hardware Requirements

| Component | Phase 1 | Phase 2 | Phase 3 |
|-----------|---------|---------|---------|
| FPGA board | Terasic DE1 (Cyclone II) | 2× Digilent Nexys 3 (Spartan-6) | 2× Digilent Nexys 3 |
| Toolchain | Quartus II 13.x | Xilinx ISE 14.7 | Xilinx ISE 14.7 |
| Laser TX | — | — | KY-008 module |
| Photodetector | — | — | LZ-03 phototransistor |
| NPN transistor | — | — | H1061 |
| Resistors | — | — | 330 Ω, 4.7 kΩ, 10 kΩ |
| Connection | USB (RS-232) | JA0 wire + USB | JA0 + USB |

---

## Software Requirements

```bash
pip install pyserial pycryptodome
```

Or use the provided requirements file:

```bash
pip install -r requirements.txt
```

Python 3.8+ required.

---

## Quick Start

### Phase 2 — Wire Test

**Step 1:** Flash Alice bitfile onto Nexys 3 #1, Bob bitfile onto Nexys 3 #2.  
**Step 2:** Connect `JA0 ↔ JA0` and `GND ↔ GND` between the two boards.  
**Step 3:** Set `SW[0] = ON` on both boards.

```bash
# Test Alice UART only (no Bob needed)
python wire_test_v2.py --alice COM29 --alice-only --count 10

# Full wire test with QBER analysis
python wire_test_v2.py --alice COM29 --bob COM19 --count 20 --trng-check
```

Expected result: **QBER = 0.00%**

### Phase 3 — FSO Laser Demo

**Step 1:** Wire the KY-008 and LZ-03 circuits as shown in `hardware/schematics/`.  
**Step 2:** Run wire test first to confirm QBER = 0.00%.  
**Step 3:** Start Bob, then Alice:

```bash
# Terminal 1 (Bob)
python bob_qkd_file.py --port COM19 --alice-ip 192.168.x.x

# Terminal 2 (Alice)
python alice_qkd_file.py --port COM29 --listen-port 9000
```

Alice prompt:
```
> text
Message: Hello HUST!
```

Bob output:
```
┌─────────────────────────────────────────┐
│              Hello HUST!                │
└─────────────────────────────────────────┘
```

---

## Known Bugs & Fixes (Phase 2)

### Bug #1 — CRITICAL: Bob UART FSM missing `uart_wait` (fixed in `bob_top_v3.v`)

`uart_tx` uses non-blocking assignment `tx_busy <= 1'b1`, so `tx_busy` goes HIGH only **one clock cycle after** `tx_start` is pulsed. In the interim cycle, the FSM sees `!pc_tx_busy = TRUE` and fires `tx_start` a second time, dropping the data byte.

**Fix:** Added a `uart_wait` guard flag that forces the FSM to confirm `tx_busy` is HIGH before advancing — same pattern used on the Alice side.

### Bug #2 — PWM glitch at `power_level = 15` (fixed in `pwm_and_basis.v`)

At full power (`power_level = 4'b1111`), the threshold `{4'b1111, 6'b111111} = 1023` equals the maximum counter value, producing a 1-cycle LOW glitch every 1024 cycles (~20 ns / 20 µs). Fixed by bypassing PWM logic for `power = 0` (always OFF) and `power = 15` (always ON).

### Bug #3 — TRNG on Xilinx (verify with `--trng-check`)

If ISE optimizes away ring oscillator chains, TRNG output will be stuck. Ensure the `XILINX` macro is defined in ISE project settings and use `SW[7] = ON` to force LFSR fallback mode during debugging.

---

## Experimental Results (Phase 1)

| Level | σ²_R | QBER Fixed | QBER Adaptive | SKR Fixed | SKR Adaptive | Mode |
|-------|------|-----------|--------------|-----------|-------------|------|
| L0 (OFF) | 0 | 0.4% | 0.4% | 0.500 | 0.500 | AGG |
| L1 (Weak) | 0.2 | 0.5% | 0.5% | 0.480 | 0.480 | AGG |
| L2 (Mild) | 0.5 | 3.4% | 3.3% | 0.268 | 0.285 | MOD |
| L3 (Moderate) | 1.2 | 7.0% | 5.7% | 0.106 | **0.216** | CON |
| L4 (Strong) | 3.0 | 11.7% ✗ | **8.7% ✓** | 0 | **0.053** | CON |
| L5 (Severe) | 8.0 | 13.7% | 10.7% | 0 | 0 | PAU |

> At L4, fixed system exceeds the Shor–Preskill bound (11%) → zero SKR.  
> Adaptive controller maintains QBER below the 9.81% practical threshold → positive SKR.

---

## Authors

| Name | Role | Email |
|------|------|-------|
| Duong Nam Khanh | Lead FPGA & QKD implementation | khanh.dn224371@sis.hust.edu.vn |
| Dao Dang Minh Hoang | Experimental validation | hoang.ddm233902@sis.hust.edu.vn |
| Nguyen Anh Quan | Hardware testing | quan.na233930@sis.hust.edu.vn |
| Nguyen Thi Ngoc Linh | Analysis | linh.ntn233496@sis.hust.edu.vn |
| Huy-Dung Han | Advisor | dung.hanhuy@hust.edu.vn |
| Phuong Xuan Quang | Advisor | quang.phuongxuan@hust.edu.vn |
| Ha Duyen Trung | Corresponding author | trung.haduyen@hust.edu.vn |

---

## License

This project is released under the MIT License. See [LICENSE](LICENSE) for details.

---

## Acknowledgments

This research is funded by Hanoi University of Science and Technology (HUST) under project number **T2025-PC-068**.
