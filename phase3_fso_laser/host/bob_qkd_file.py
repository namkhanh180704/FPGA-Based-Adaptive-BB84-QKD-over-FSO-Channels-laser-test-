#!/usr/bin/env python3
"""
bob_qkd_file.py — Bob: QKD Key + AES-128 File Transfer
========================================================

Receives text messages AND files encrypted with QKD-generated AES key.

Usage:
  pip install pycryptodome pyserial
  python bob_qkd_file.py --port COM19 --alice-ip 192.168.56.1
"""

import serial
import socket
import struct
import time
import sys
import os
import argparse
import hashlib
from pathlib import Path

try:
    from Crypto.Cipher import AES
    from Crypto.Util.Padding import unpad
except ImportError:
    print("  Install pycryptodome: pip install pycryptodome")
    sys.exit(1)

# TCP Message Types
MSG_BASIS_EXCHANGE = 0x01
MSG_KEY_READY      = 0x02
MSG_TEXT           = 0x03
MSG_FILE_HEADER    = 0x04
MSG_FILE_DATA      = 0x05
MSG_ACK            = 0x06
MSG_QUIT           = 0xFF

AES_KEY_SIZE = 16


def send_msg(sock, msg_type, payload=b''):
    sock.sendall(struct.pack('>BH', msg_type, len(payload)) + payload)


def recv_msg(sock):
    header = _recv_exact(sock, 3)
    if not header:
        return None, None
    msg_type, length = struct.unpack('>BH', header)
    payload = _recv_exact(sock, length) if length > 0 else b''
    return msg_type, payload


def _recv_exact(sock, n):
    data = b''
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        if not chunk:
            return None
        data += chunk
    return data


def read_bob_packet(ser, timeout=10.0):
    ser.timeout = timeout
    start = time.time()
    while time.time() - start < timeout:
        b = ser.read(1)
        if not b:
            continue
        if b[0] == 0xBB:
            rest = ser.read(3)
            if len(rest) == 3 and rest[2] == 0x55:
                return rest[0], rest[1]
    return None, None


class QKDKeyManager:
    def __init__(self):
        self.key_bits = []
        self.total_qubits = 0
        self.total_sifted = 0

    def add_sifted_bits(self, bob_data, match_mask):
        for bit in range(8):
            if (match_mask >> bit) & 1:
                self.key_bits.append((bob_data >> bit) & 1)
                self.total_sifted += 1
        self.total_qubits += 8

    def get_key_bytes(self, n_bytes):
        n_bits = n_bytes * 8
        if len(self.key_bits) < n_bits:
            return None
        key = 0
        for i in range(n_bits):
            key = (key << 1) | self.key_bits[i]
        self.key_bits = self.key_bits[n_bits:]
        return key.to_bytes(n_bytes, 'big')

    @property
    def available_bytes(self):
        return len(self.key_bits) // 8


def aes_decrypt(encrypted_bytes, key):
    """AES-128 CBC decryption. First 16 bytes = IV."""
    iv = encrypted_bytes[:16]
    ciphertext = encrypted_bytes[16:]
    cipher = AES.new(key, AES.MODE_CBC, iv)
    return unpad(cipher.decrypt(ciphertext), AES.block_size)


def handle_key_generation(sock, ser, key_mgr):
    """Handle QKD key generation phase."""
    print(f"\n  {'─'*55}")
    print(f"  QUANTUM KEY GENERATION")
    print(f"  Waiting for qubits from Alice via laser...")
    print(f"  {'─'*55}")
    print(f"\n  {'Idx':>4} {'B_data':>8} {'A_basis':>8} {'B_basis':>8}"
          f" {'Sifted':>6} {'Key pool':>8}")

    while True:
        msg_type, payload = recv_msg(sock)

        if msg_type is None or msg_type == MSG_QUIT:
            return False

        if msg_type == MSG_KEY_READY:
            alice_pool = struct.unpack('>H', payload)[0]
            print(f"\n  Key ready! Pool: {key_mgr.available_bytes} bytes")
            print(f"  Qubits: {key_mgr.total_qubits}, "
                  f"Sifted: {key_mgr.total_sifted}")
            send_msg(sock, MSG_KEY_READY,
                     struct.pack('>H', key_mgr.available_bytes))
            return True

        if msg_type == MSG_BASIS_EXCHANGE:
            a_idx, a_data, a_basis = struct.unpack('>HBB', payload)

            b_data, b_basis = read_bob_packet(ser, timeout=10.0)
            if b_data is None:
                send_msg(sock, MSG_BASIS_EXCHANGE,
                         struct.pack('>HBB', a_idx, 0, 0xFF))
                continue

            send_msg(sock, MSG_BASIS_EXCHANGE,
                     struct.pack('>HBB', a_idx, b_data, b_basis))

            match_mask = ~(a_basis ^ b_basis) & 0xFF
            n_matched = bin(match_mask).count('1')
            key_mgr.add_sifted_bits(b_data, match_mask)

            print(f"  [{a_idx:3d}] {b_data:08b} {a_basis:08b} {b_basis:08b}"
                  f" {n_matched:>6} {key_mgr.available_bytes:>6}B")


def handle_text(payload, key):
    """Decrypt and display text message."""
    try:
        plaintext_bytes = aes_decrypt(payload, key)
        plaintext = plaintext_bytes.decode('utf-8')
        print(f"\n  ┌─────────────────────────────────────────┐")
        print(f"  │                                         │")
        padding = 39 - len(plaintext)
        if padding > 0:
            left = padding // 2
            right = padding - left
            print(f"  │ {' '*left}{plaintext}{' '*right} │")
        else:
            print(f"  │ {plaintext[:39]} │")
        print(f"  │                                         │")
        print(f"  └─────────────────────────────────────────┘")
        print(f"\n  Decrypted: \"{plaintext}\"")
        return True
    except Exception as e:
        print(f"\n  Decryption error: {e}")
        return False


def handle_file(sock, first_payload, key, output_dir):
    """Receive and decrypt file."""
    # Parse header
    name_len = struct.unpack('>H', first_payload[:2])[0]
    filename = first_payload[2:2+name_len].decode('utf-8')
    offset = 2 + name_len
    original_size = struct.unpack('>I', first_payload[offset:offset+4])[0]
    md5_expected = first_payload[offset+4:offset+36].decode('ascii')

    print(f"\n  Receiving file: {filename}")
    print(f"  Original size:  {original_size:,} bytes")
    print(f"  Expected MD5:   {md5_expected}")

    # Receive encrypted chunks
    encrypted = b''
    while True:
        msg_type, payload = recv_msg(sock)
        if msg_type != MSG_FILE_DATA:
            break
        if len(payload) == 0:  # End marker
            break
        encrypted += payload
        print(f"\r  Receiving: {len(encrypted):,} bytes", end='', flush=True)

    print()
    print(f"  Encrypted size: {len(encrypted):,} bytes")

    # Decrypt
    try:
        file_data = aes_decrypt(encrypted, key)
        md5_actual = hashlib.md5(file_data).hexdigest()

        print(f"  Decrypted size: {len(file_data):,} bytes")
        print(f"  Actual MD5:     {md5_actual}")

        if md5_actual == md5_expected:
            print(f"  MD5 MATCH!")
        else:
            print(f"  MD5 MISMATCH! File may be corrupted.")

        # Save file
        os.makedirs(output_dir, exist_ok=True)
        output_path = os.path.join(output_dir, filename)

        # Avoid overwriting
        base, ext = os.path.splitext(filename)
        counter = 1
        while os.path.exists(output_path):
            output_path = os.path.join(output_dir, f"{base}_{counter}{ext}")
            counter += 1

        with open(output_path, 'wb') as f:
            f.write(file_data)

        print(f"\n  File saved: {output_path}")
        print(f"  ┌─────────────────────────────────────────┐")
        print(f"  │                                         │")
        print(f"  │   {filename:^37s}   │")
        print(f"  │   {f'{original_size:,} bytes':^37s}   │")
        print(f"  │                                         │")
        print(f"  └─────────────────────────────────────────┘")
        return True

    except Exception as e:
        print(f"\n  Decryption error: {e}")
        return False


def main():
    parser = argparse.ArgumentParser(
        description='Bob QKD + AES File Transfer')
    parser.add_argument('--port', default='COM19')
    parser.add_argument('--baud', type=int, default=115200)
    parser.add_argument('--alice-ip', default='127.0.0.1')
    parser.add_argument('--alice-port', type=int, default=9000)
    parser.add_argument('--output-dir', default='received_files')
    args = parser.parse_args()

    print()
    print("=" * 65)
    print("  BB84 QKD + AES-128 — Bob (File Receiver)")
    print("  Quantum channel: Laser via FPGA")
    print("  Classical channel: TCP")
    print("=" * 65)

    ser = serial.Serial(args.port, args.baud, timeout=10.0)
    ser.reset_input_buffer()
    time.sleep(0.5)
    ser.read(100)
    print(f"\n  [UART] Connected to Bob FPGA on {args.port}")

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    print(f"  [TCP] Connecting to Alice at {args.alice_ip}:{args.alice_port}...")
    sock.connect((args.alice_ip, args.alice_port))
    print(f"  [TCP] Connected!")

    key_mgr = QKDKeyManager()

    try:
        while True:
            # Key generation
            if not handle_key_generation(sock, ser, key_mgr):
                break

            key = key_mgr.get_key_bytes(AES_KEY_SIZE)
            if key is None:
                print("  Error: not enough key material")
                continue

            print(f"\n  {'─'*55}")
            print(f"  WAITING FOR ENCRYPTED DATA")
            print(f"  AES-128 key: {key.hex()}")
            print(f"  {'─'*55}")

            # Wait for data
            msg_type, payload = recv_msg(sock)

            if msg_type is None or msg_type == MSG_QUIT:
                print("\n  Session ended by Alice.")
                break

            success = False
            if msg_type == MSG_TEXT:
                success = handle_text(payload, key)
            elif msg_type == MSG_FILE_HEADER:
                success = handle_file(sock, payload, key, args.output_dir)

            send_msg(sock, MSG_ACK, bytes([1 if success else 0]))
            print(f"\n  Key used. New key will be generated for next transfer.")

    except KeyboardInterrupt:
        print("\n\n  Stopped.")
    except (ConnectionResetError, BrokenPipeError):
        print("\n  Connection lost.")
    finally:
        sock.close()
        ser.close()
        print("  Session ended.")
        print("=" * 65)


if __name__ == '__main__':
    main()
