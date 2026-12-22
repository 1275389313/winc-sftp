#!/usr/bin/env python3
"""Minimal SSH handshake mock that returns a fixed host key blob. No auth."""
import base64
import os
import socket
import struct
import sys
import threading

HOST_BLOB = base64.b64decode(sys.argv[1])


def recvn(conn, count):
    buf = b""
    while len(buf) < count:
        chunk = conn.recv(count - len(buf))
        if not chunk:
            raise EOFError("closed")
        buf += chunk
    return buf


def namelist(text):
    data = text.encode("ascii")
    return struct.pack(">I", len(data)) + data


def ssh_string(data):
    return struct.pack(">I", len(data)) + data


def packet(payload):
    padding = 8 - ((len(payload) + 5) % 8)
    if padding < 4:
        padding += 8
    packet_length = len(payload) + padding + 1
    return struct.pack(">I", packet_length) + bytes([padding]) + payload + os.urandom(padding)


def read_packet(conn):
    header = recvn(conn, 4)
    packet_length = struct.unpack(">I", header)[0]
    rest = recvn(conn, packet_length)
    padding = rest[0]
    payload_length = packet_length - padding - 1
    return rest[1:1 + payload_length]


def read_banner(conn):
    buf = b""
    while not buf.endswith(b"\n"):
        chunk = conn.recv(1)
        if not chunk:
            raise EOFError("closed")
        buf += chunk
        if len(buf) > 255:
            raise ValueError("banner too long")
    return buf


def kexinit_payload():
    payload = bytes([20]) + os.urandom(16)
    payload += namelist("ecdh-sha2-nistp256,diffie-hellman-group14-sha256,diffie-hellman-group14-sha1")
    payload += namelist("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,rsa-sha2-256,ssh-rsa")
    payload += namelist("aes128-ctr,aes256-ctr")
    payload += namelist("aes128-ctr,aes256-ctr")
    payload += namelist("hmac-sha2-256,hmac-sha1")
    payload += namelist("hmac-sha2-256,hmac-sha1")
    payload += namelist("none")
    payload += namelist("none")
    payload += namelist("")
    payload += namelist("")
    payload += bytes([0]) + struct.pack(">I", 0)
    return payload


def handle(conn):
    try:
        conn.sendall(b"SSH-2.0-WincSftpMock_0.1\r\n")
        read_banner(conn)
        client_kex = read_packet(conn)
        conn.sendall(packet(kexinit_payload()))
        init = read_packet(conn)
        if not init or init[0] != 30:
            return
        dummy_point = bytes([4]) + os.urandom(64)
        dummy_sig = ssh_string(b"ssh-ed25519") + ssh_string(os.urandom(64))
        reply = bytes([31]) + ssh_string(HOST_BLOB) + ssh_string(dummy_point) + ssh_string(dummy_sig)
        conn.sendall(packet(reply))
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass


def main():
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(8)
    port = sock.getsockname()[1]
    sys.stdout.write("PORT=%d\n" % port)
    sys.stdout.flush()
    while True:
        conn, _addr = sock.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
