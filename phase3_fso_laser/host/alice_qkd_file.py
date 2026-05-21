#!/usr/bin/env python3
"""
alice_qkd_file.py — Alice: QKD Key + AES-128 File Transfer
============================================================

Supports sending text messages AND files (images, documents, etc.)
using QKD-generated AES-128 key.

Usage:
  pip install pycryptodome pyserial
  python alice_qkd_file.py --port COM13 --listen-port 9000
"""

import serial
import socket
import struct
import time
import sys
import os
import argparse
import random
import hashlib
from pathlib import Path

try:
    from Crypto.Cipher import AES
    from Crypto.Util.Padding import pad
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

AES_KEY_SIZE = 16  # 16 bytes = AES-128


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


def read_alice_packet(ser, timeout=10.0):
    ser.timeout = timeout
    start = time.time()
    while time.time() - start < timeout:
        b = ser.read(1)
        if not b:
            continue
        if b[0] == 0xAA:
            rest = ser.read(3)
            if len(rest) == 3 and rest[2] == 0x55:
                return rest[0], rest[1]
    return None, None


class QKDKeyManager:
    def __init__(self):
        self.key_bits = []
        self.total_qubits = 0
        self.total_sifted = 0
        self.total_errors = 0

    def add_sifted_bits(self, alice_data, bob_data, match_mask):
        for bit in range(8):
            if (match_mask >> bit) & 1:
                a_bit = (alice_data >> bit) & 1
                self.key_bits.append(a_bit)
                self.total_sifted += 1
                if a_bit != ((bob_data >> bit) & 1):
                    self.total_errors += 1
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

    @property
    def qber(self):
        return self.total_errors / self.total_sifted if self.total_sifted > 0 else 0


def generate_qkd_key(ser, conn, key_mgr, target_bytes):
    """Generate QKD key via quantum channel."""
    print(f"\n  Generating {target_bytes} bytes QKD key ({target_bytes*8} bits)...")
    print(f"  {'Idx':>4} {'Sent':>6} {'A_basis':>8} {'B_basis':>8}"
          f" {'Sifted':>6} {'Key pool':>8}")

    idx = 0
    while key_mgr.available_bytes < target_bytes:
        test_byte = random.randint(0, 255)
        ser.reset_input_buffer()
        ser.write(bytes([test_byte]))
        ser.flush()
        time.sleep(1.0)

        a_data, a_basis = read_alice_packet(ser, timeout=8.0)
        if a_data is None:
            print(f"  [{idx:3d}] FPGA timeout, retrying...")
            continue

        send_msg(conn, MSG_BASIS_EXCHANGE,
                 struct.pack('>HBB', idx, a_data, a_basis))

        msg_type, payload = recv_msg(conn)
        if msg_type != MSG_BASIS_EXCHANGE or payload is None:
            continue

        b_idx, b_data, b_basis = struct.unpack('>HBB', payload)
        match_mask = ~(a_basis ^ b_basis) & 0xFF
        n_matched = bin(match_mask).count('1')
        key_mgr.add_sifted_bits(a_data, b_data, match_mask)

        print(f"  [{idx:3d}] 0x{a_data:02X}   {a_basis:08b} {b_basis:08b}"
              f" {n_matched:>6} {key_mgr.available_bytes:>6}B")
        idx += 1

    print(f"\n  Key generation complete!")
    print(f"    Qubits: {key_mgr.total_qubits}, "
          f"Sifted: {key_mgr.total_sifted}, "
          f"QBER: {key_mgr.qber*100:.2f}%")

    if key_mgr.qber > 0.11:
        print(f"  WARNING: QBER > 11%!")

    send_msg(conn, MSG_KEY_READY, struct.pack('>H', key_mgr.available_bytes))
    recv_msg(conn)  # Wait for Bob's KEY_READY


def aes_encrypt(plaintext_bytes, key):
    """AES-128 CBC encryption with random IV."""
    iv = os.urandom(16)
    cipher = AES.new(key, AES.MODE_CBC, iv)
    ciphertext = cipher.encrypt(pad(plaintext_bytes, AES.block_size))
    return iv + ciphertext  # Prepend IV


def send_text(conn, key, message):
    """Encrypt and send text message."""
    plaintext = message.encode('utf-8')
    encrypted = aes_encrypt(plaintext, key)
    md5 = hashlib.md5(plaintext).hexdigest()

    print(f"\n  Plaintext:    \"{message}\"")
    print(f"  AES key:      {key.hex()}")
    print(f"  Encrypted:    {len(encrypted)} bytes")
    print(f"  MD5:          {md5}")

    send_msg(conn, MSG_TEXT, encrypted)

    msg_type, payload = recv_msg(conn)
    if msg_type == MSG_ACK and payload and payload[0]:
        print(f"  Bob successfully decrypted the message!")
    else:
        print(f"  Bob reported decryption error.")


def send_file(conn, key, filepath):
    """Encrypt and send file."""
    path = Path(filepath)
    if not path.exists():
        print(f"  File not found: {filepath}")
        return

    file_data = path.read_bytes()
    filename = path.name
    filesize = len(file_data)
    md5 = hashlib.md5(file_data).hexdigest()

    print(f"\n  File:         {filename}")
    print(f"  Size:         {filesize:,} bytes")
    print(f"  AES key:      {key.hex()}")
    print(f"  MD5:          {md5}")

    encrypted = aes_encrypt(file_data, key)

    print(f"  Encrypted:    {len(encrypted):,} bytes")
    print(f"  Sending header...")

    # Send file header: filename + original size + md5
    header = struct.pack('>H', len(filename)) + filename.encode('utf-8')
    header += struct.pack('>I', filesize)
    header += md5.encode('ascii')
    send_msg(conn, MSG_FILE_HEADER, header)

    # Send encrypted data in chunks (max 60000 bytes per message)
    chunk_size = 60000
    total_sent = 0
    for i in range(0, len(encrypted), chunk_size):
        chunk = encrypted[i:i+chunk_size]
        send_msg(conn, MSG_FILE_DATA, chunk)
        total_sent += len(chunk)
        pct = total_sent / len(encrypted) * 100
        print(f"\r  Sending: {pct:.0f}% ({total_sent:,}/{len(encrypted):,})",
              end='', flush=True)

    print()

    # Send empty FILE_DATA as end marker
    send_msg(conn, MSG_FILE_DATA, b'')

    msg_type, payload = recv_msg(conn)
    if msg_type == MSG_ACK and payload and payload[0]:
        print(f"  Bob successfully received and decrypted the file!")
    else:
        print(f"  Bob reported error.")


def main():
    parser = argparse.ArgumentParser(
        description='Alice QKD + AES File Transfer')
    parser.add_argument('--port', default='COM13')
    parser.add_argument('--baud', type=int, default=115200)
    parser.add_argument('--listen-port', type=int, default=9000)
    args = parser.parse_args()

    print()
    print("=" * 65)
    print("  BB84 QKD + AES-128 — Alice (File Transfer)")
    print("  Quantum channel: Laser via FPGA")
    print("  Classical channel: TCP")
    print("=" * 65)

    ser = serial.Serial(args.port, args.baud, timeout=5.0)
    ser.reset_input_buffer()
    time.sleep(0.5)
    ser.read(100)
    print(f"\n  [UART] Connected to Alice FPGA on {args.port}")

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('0.0.0.0', args.listen_port))
    srv.listen(1)

    hostname = socket.gethostname()
    try:
        local_ip = socket.gethostbyname(hostname)
    except Exception:
        local_ip = '127.0.0.1'

    print(f"  [TCP] Listening on port {args.listen_port}")
    print(f"  [TCP] Bob should run:")
    print(f"        python bob_qkd_file.py --alice-ip {local_ip}")
    print(f"\n  Waiting for Bob...")

    conn, addr = srv.accept()
    print(f"  [TCP] Bob connected from {addr[0]}")

    key_mgr = QKDKeyManager()

    try:
        while True:
            # Generate AES key via QKD if needed
            if key_mgr.available_bytes < AES_KEY_SIZE:
                print(f"\n  {'─'*55}")
                print(f"  QUANTUM KEY GENERATION (AES-128 = 16 bytes)")
                print(f"  {'─'*55}")
                generate_qkd_key(ser, conn, key_mgr, AES_KEY_SIZE)

            # Get key
            key = key_mgr.get_key_bytes(AES_KEY_SIZE)
            if key is None:
                print("  Error: not enough key material")
                continue

            print(f"\n  {'─'*55}")
            print(f"  ENCRYPTED COMMUNICATION")
            print(f"  AES-128 key: {key.hex()}")
            print(f"  {'─'*55}")
            print(f"\n  Commands:")
            print(f"    text          — Send text message")
            print(f"    file <path>   — Send file (image, doc, etc.)")
            print(f"    newkey        — Generate new QKD key")
            print(f"    quit          — Exit")

            try:
                cmd = input("\n  > ").strip()
            except EOFError:
                break

            if cmd.lower() == 'quit':
                send_msg(conn, MSG_QUIT)
                break
            elif cmd.lower() == 'newkey':
                generate_qkd_key(ser, conn, key_mgr, AES_KEY_SIZE)
                continue
            elif cmd.lower() == 'text':
                msg = input("  Message: ").strip()
                if msg:
                    send_text(conn, key, msg)
            elif cmd.lower().startswith('file'):
                parts = cmd.split(maxsplit=1)
                if len(parts) < 2:
                    filepath = input("  File path: ").strip().strip('"')
                else:
                    filepath = parts[1].strip().strip('"')
                if filepath:
                    send_file(conn, key, filepath)
            else:
                # Treat as text message
                if cmd:
                    send_text(conn, key, cmd)

    except KeyboardInterrupt:
        print("\n\n  Stopped.")
    except (ConnectionResetError, BrokenPipeError):
        print("\n  Bob disconnected.")
    finally:
        conn.close()
        srv.close()
        ser.close()
        print("  Session ended.")
        print("=" * 65)


if __name__ == '__main__':
    main()
