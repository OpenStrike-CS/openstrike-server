#!/usr/bin/env python3
"""Container healthcheck: one A2S_INFO datagram, one reply.

A2S_INFO is the cheapest liveness probe a GoldSrc/ReHLDS server answers
without a session, so it also works while the map is still loading.
"""

import socket
import sys
import os

HOST = os.environ.get("CS16_HEALTH_HOST", "127.0.0.1")
PORT = int(os.environ.get("CS16_HEALTH_PORT", "27015"))
TIMEOUT = float(os.environ.get("CS16_HEALTH_TIMEOUT", "3"))

REQUEST = b"\xff\xff\xff\xffTSource Engine Query\x00"


def main() -> int:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(TIMEOUT)
    try:
        sock.sendto(REQUEST, (HOST, PORT))
        data, _ = sock.recvfrom(2048)
    except OSError:
        return 1
    finally:
        sock.close()
    # 0xFFFF FFFF + a reply byte; the legacy 'm' (0x6D) and the newer 'I'
    # (0x49) are both valid A2S_INFO answers.
    return 0 if len(data) > 8 and data[:4] == b"\xff\xff\xff\xff" else 1


if __name__ == "__main__":
    sys.exit(main())
