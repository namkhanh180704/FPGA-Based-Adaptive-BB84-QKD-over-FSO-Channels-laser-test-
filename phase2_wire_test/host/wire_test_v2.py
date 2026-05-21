#!/usr/bin/env python3
"""
wire_test_v2.py — Comprehensive Wire Test for Phase 2
=====================================================

Tests Alice TX → wire → Bob RX with full QBER analysis.
Runs BOTH ports simultaneously, no TCP needed.

Usage:
  python wire_test_v2.py --alice COM29 --bob COM19 --count 20

Checklist before running:
  1. Alice: SW[0]=ON (enable TX), nạp alice_top_v3 hoặc alice_top_nexys3
  2. Bob:   SW[0]=ON (enable RX), SW[1:0]=00 (CON mode, 20ms slot)
  3. Wire:  Alice GPIO_0[0]/JA0 → Bob JA0, GND connected
  4. Both boards powered, COM ports identified

Debug modes:
  --alice-only    Test Alice UART only (no Bob needed)
  --bob-only      Monitor Bob UART only (Alice sends separately)
  --trng-check    Extra verbose: show basis distribution stats
"""

import serial
import time
import sys
import csv
import argparse
import threading
from collections import Counter


def parse_alice_packet(ser, timeout=5.0):
    """Read Alice report: {0xAA, plaintext, basis, 0x55}"""
    start = time.time()
    while time.time() - start < timeout:
        b = ser.read(1)
        if not b:
            continue
        if b[0] == 0xAA:
            rest = ser.read(3)
            if len(rest) == 3 and rest[2] == 0x55:
                return rest[0], rest[1]  # (data, basis)
            # Bad packet — try to resync
    return None, None


def parse_bob_packet(ser, timeout=15.0):
    """Read Bob report: {0xBB, decoded, basis, 0x55}"""
    start = time.time()
    while time.time() - start < timeout:
        b = ser.read(1)
        if not b:
            continue
        if b[0] == 0xBB:
            rest = ser.read(3)
            if len(rest) == 3 and rest[2] == 0x55:
                return rest[0], rest[1]  # (decoded, basis)
    return None, None


def test_alice_only(port, baud, count):
    """Step 1: Test Alice UART loopback (no Bob needed)"""
    print(f"\n{'='*60}")
    print(f"  STEP 1: Alice UART Loopback Test")
    print(f"  Port: {port}, Count: {count}")
    print(f"{'='*60}\n")

    ser = serial.Serial(port, baud, timeout=5.0)
    ser.reset_input_buffer()
    time.sleep(0.5)
    ser.read(100)  # flush

    ok = 0
    fail = 0

    print(f"  {'Idx':>3} {'Sent':>6} {'Recv':>6} {'Basis':>10} {'Status':>6}")
    print(f"  {'---':>3} {'----':>6} {'----':>6} {'-----':>10} {'------':>6}")

    for i in range(count):
        test_byte = (0x41 + i) & 0xFF
        ser.reset_input_buffer()
        ser.write(bytes([test_byte]))
        ser.flush()
        time.sleep(6.0)  # 8 qubits × 20ms × 5 slots = 800ms + report

        data, basis = parse_alice_packet(ser)
        if data is not None:
            match = (data == test_byte)
            status = "PASS" if match else "FAIL"
            print(f"  [{i:2d}] 0x{test_byte:02X}   0x{data:02X}   "
                  f"{basis:08b}   {status}")
            if match: ok += 1
            else: fail += 1
        else:
            print(f"  [{i:2d}] 0x{test_byte:02X}   ---    ---        TIMEOUT")
            fail += 1

    ser.close()
    print(f"\n  Results: {ok}/{count} PASS, {fail}/{count} FAIL")
    if ok == count:
        print(f"  Alice UART: OK — proceed to Step 2")
    else:
        print(f"  Alice UART: FAIL — fix before continuing")
    return ok == count


def test_full_wire(alice_port, bob_port, baud, count, trng_check=False):
    """Step 2+3: Full wire test with QBER analysis"""
    print(f"\n{'='*60}")
    print(f"  FULL WIRE TEST: Alice → wire → Bob")
    print(f"  Alice: {alice_port}, Bob: {bob_port}")
    print(f"  Count: {count} bytes ({count*8} qubits)")
    print(f"{'='*60}\n")

    ser_a = serial.Serial(alice_port, baud, timeout=5.0)
    ser_b = serial.Serial(bob_port, baud, timeout=15.0)
    ser_a.reset_input_buffer()
    ser_b.reset_input_buffer()
    time.sleep(1.0)
    ser_a.read(100)
    ser_b.read(100)

    results = []
    total_sifted = 0
    total_errors = 0
    alice_basis_counts = Counter()
    bob_basis_counts = Counter()

    print(f"  {'Idx':>3} {'A_data':>8} {'A_basis':>8} {'B_data':>8} "
          f"{'B_basis':>8} {'Match':>5} {'Err':>3} {'QBER':>6}")
    print(f"  {'---':>3} {'------':>8} {'-------':>8} {'------':>8} "
          f"{'-------':>8} {'-----':>5} {'---':>3} {'----':>6}")

    for i in range(count):
        test_byte = (0x41 + i) & 0xFF

        # Send data to Alice
        ser_a.reset_input_buffer()
        ser_b.reset_input_buffer()
        ser_a.write(bytes([test_byte]))
        ser_a.flush()

        # Wait for both reports
        time.sleep(3.0)  # 8 qubits × 20ms × 5 slots = 800ms + margin

        # Read Alice report
        a_data, a_basis = parse_alice_packet(ser_a, timeout=2.0)
        # Read Bob report
        b_data, b_basis = parse_bob_packet(ser_b, timeout=2.0)

        if a_data is None:
            print(f"  [{i:2d}] Alice TIMEOUT")
            continue
        if b_data is None:
            print(f"  [{i:2d}] Bob TIMEOUT (Alice sent 0x{a_data:02X})")
            continue

        # Verify Alice echoed correctly
        if a_data != test_byte:
            print(f"  [{i:2d}] WARNING: Alice echo mismatch "
                  f"(sent 0x{test_byte:02X}, got 0x{a_data:02X})")

        # Compute sifting and QBER
        match_mask = ~(a_basis ^ b_basis) & 0xFF
        n_matched = bin(match_mask).count('1')
        sifted_a = a_data & match_mask
        sifted_b = b_data & match_mask
        errors = bin((sifted_a ^ sifted_b) & match_mask).count('1')

        total_sifted += n_matched
        total_errors += errors
        qber = f"{errors/n_matched*100:.0f}%" if n_matched > 0 else "N/A"

        print(f"  [{i:2d}] {a_data:08b} {a_basis:08b} {b_data:08b} "
              f"{b_basis:08b} {n_matched:>5} {errors:>3} {qber:>6}")

        # TRNG statistics
        if trng_check:
            for bit in range(8):
                alice_basis_counts[(a_basis >> bit) & 1] += 1
                bob_basis_counts[(b_basis >> bit) & 1] += 1

        results.append({
            'idx': i, 'sent': test_byte,
            'a_data': a_data, 'a_basis': a_basis,
            'b_data': b_data, 'b_basis': b_basis,
            'matched': n_matched, 'errors': errors
        })

    ser_a.close()
    ser_b.close()

    # Summary
    overall_qber = total_errors / total_sifted if total_sifted > 0 else 0
    print(f"\n{'='*60}")
    print(f"  RESULTS SUMMARY")
    print(f"{'='*60}")
    print(f"  Bytes tested:      {len(results)}/{count}")
    print(f"  Total qubits:      {len(results)*8}")
    print(f"  Sifted bits:       {total_sifted}")
    print(f"  Bit errors:        {total_errors}")
    print(f"  QBER:              {overall_qber*100:.2f}%")
    print()

    if overall_qber == 0:
        print(f"  QBER = 0.00% — PERFECT (wire test PASS)")
    elif overall_qber < 0.0981:
        print(f"  QBER < 9.81% — SECURE (but should be 0% on wire!)")
        print(f"  → Likely cause: OOK timing drift or signal integrity")
    elif overall_qber < 0.11:
        print(f"  QBER ~10% — MARGINAL")
        print(f"  → Check: slot width match, PWM glitch, debounce timing")
    elif overall_qber < 0.25:
        print(f"  QBER ~{overall_qber*100:.0f}% — HIGH ERROR")
        print(f"  → Likely: UART report bug (missing uart_wait)")
        print(f"  → Action: Use bob_top_v3.v with uart_wait fix")
    else:
        print(f"  QBER ~{overall_qber*100:.0f}% — VERY HIGH")
        print(f"  → Multiple issues: UART bug + timing mismatch")

    if trng_check and len(results) > 0:
        print(f"\n  TRNG Statistics ({len(results)*8} bits):")
        a_z = alice_basis_counts[0]
        a_total = a_z + alice_basis_counts[1]
        b_z = bob_basis_counts[0]
        b_total = b_z + bob_basis_counts[1]
        if a_total > 0:
            print(f"    Alice Z-basis: {a_z}/{a_total} "
                  f"({a_z/a_total*100:.1f}%)")
        if b_total > 0:
            print(f"    Bob   Z-basis: {b_z}/{b_total} "
                  f"({b_z/b_total*100:.1f}%)")
            if b_z/b_total > 0.9 or b_z/b_total < 0.1:
                print(f"    WARNING: Bob basis very biased!")
                print(f"    → TRNG may not be working on Xilinx")
                print(f"    → Try SW[7]=ON (force LFSR) to verify")

    # Detailed error analysis
    if total_errors > 0:
        print(f"\n  Detailed Error Analysis:")
        bit_errors = [0] * 8
        for r in results:
            if r['errors'] > 0:
                match_mask = ~(r['a_basis'] ^ r['b_basis']) & 0xFF
                err_bits = (r['a_data'] ^ r['b_data']) & match_mask
                for bit in range(8):
                    if (err_bits >> bit) & 1:
                        bit_errors[bit] += 1
        print(f"    Per-bit errors: {bit_errors}")
        print(f"    (Uniform = random errors, concentrated = timing issue)")

    print(f"{'='*60}\n")

    # Save CSV
    csv_file = 'wire_test_results.csv'
    with open(csv_file, 'w', newline='') as f:
        writer = csv.writer(f)
        writer.writerow(['idx', 'sent', 'alice_data', 'alice_basis',
                         'bob_data', 'bob_basis', 'matched', 'errors'])
        for r in results:
            writer.writerow([r['idx'], f"0x{r['sent']:02X}",
                             f"{r['a_data']:08b}", f"{r['a_basis']:08b}",
                             f"{r['b_data']:08b}", f"{r['b_basis']:08b}",
                             r['matched'], r['errors']])
    print(f"  Results saved to {csv_file}")

    return overall_qber == 0


def main():
    parser = argparse.ArgumentParser(
        description='BB84 Wire Test — Phase 2 Debug Tool')
    parser.add_argument('--alice', default='COM29',
                        help='Alice serial port')
    parser.add_argument('--bob', default='COM19',
                        help='Bob serial port')
    parser.add_argument('--baud', type=int, default=115200)
    parser.add_argument('--count', type=int, default=10,
                        help='Number of test bytes')
    parser.add_argument('--alice-only', action='store_true',
                        help='Test Alice UART only')
    parser.add_argument('--trng-check', action='store_true',
                        help='Show TRNG statistics')
    args = parser.parse_args()

    print(f"\n{'#'*60}")
    print(f"  BB84 Phase 2 Wire Test")
    print(f"  {time.strftime('%Y-%m-%d %H:%M:%S')}")
    print(f"{'#'*60}")

    if args.alice_only:
        test_alice_only(args.alice, args.baud, args.count)
    else:
        test_full_wire(args.alice, args.bob, args.baud, args.count,
                       args.trng_check)


if __name__ == '__main__':
    main()
