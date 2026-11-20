#!/usr/bin/env python3
"""Pretends to be the phone: sends packets that move the cursor in two small circles.

Use it to check the Mac receiver and its Accessibility permission without the phone.

  python3 mac/tools/fake_phone.py                  # receiver on this Mac, port 9876
  python3 mac/tools/fake_phone.py 192.168.1.20     # receiver on another Mac
  python3 mac/tools/fake_phone.py 127.0.0.1 9000   # custom port
"""
import math
import random
import socket
import struct
import sys
import time

# Same layout as ios/PhoneMouse/Packet.swift: magic, version, buttons, reserved, session, seq, x, y.
FORMAT = '<IBBHIIdd'
MAGIC = 0x504D5345
VERSION = 1


def packet(session, seq, x, y, buttons=0):
  return struct.pack(FORMAT, MAGIC, VERSION, buttons, 0, session, seq, x, y)


def main():
  host = sys.argv[1] if len(sys.argv) > 1 else '127.0.0.1'
  port = int(sys.argv[2]) if len(sys.argv) > 2 else 9876
  sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
  session = random.randint(1, 2**32 - 1)
  radius = 150
  rate = 120
  seconds = 4

  print(f'Moving the cursor in circles for {seconds} s via {host}:{port}')
  for seq in range(1, rate * seconds + 1):
    angle = 2 * math.pi * seq / (rate * 2)
    x = radius * (math.cos(angle) - 1)
    y = radius * math.sin(angle)
    sock.sendto(packet(session, seq, x, y), (host, port))
    time.sleep(1 / rate)
  print('Done. If the cursor did not move, check the receiver output and Accessibility access.')


if __name__ == '__main__':
  main()
