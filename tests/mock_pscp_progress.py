#!/usr/bin/env python3
"""Emit pscp-style carriage-return progress, then a final newline."""
import sys
import time

secret = ""
if len(sys.argv) > 1:
    secret = sys.argv[1]

sys.stdout.buffer.write(
    b"\ra.txt               | 1 kB |   0.1 kB/s | ETA: 00:00:02 |  10%\r"
)
sys.stdout.buffer.flush()
time.sleep(0.6)
sys.stdout.buffer.write(
    b"\ra.txt               | 5 kB |   0.5 kB/s | ETA: 00:00:01 |  50%\r"
)
sys.stdout.buffer.flush()
time.sleep(0.2)
line = "a.txt               | 10 kB |   1.0 kB/s | ETA: 00:00:00 | 100%\n"
sys.stdout.buffer.write(line.encode("ascii"))
sys.stdout.buffer.flush()
if secret:
    sys.stderr.write("debug " + secret + "\n")
    sys.stderr.flush()
