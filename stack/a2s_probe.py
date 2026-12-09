#!/usr/bin/env python3
"""Minimal A2S client for the stack E2E and audit checks.

Two jobs, both read-only:

  info    A2S_INFO  -> hostname, map, folder, players, maxplayers
  player  A2S_PLAYER (challenge + query) -> the raw player names the server
                       is willing to hand out. MS1 says that list must be
                       empty or the query must be dropped.

Exit codes: 0 answer parsed, 1 timeout, 2 protocol error.

The GoldSrc variants are used, which is what ReHLDS speaks:
  A2S_INFO   b"\\xff\\xff\\xff\\xffTSource Engine Query\\x00"
  A2S_PLAYER b"\\xff\\xff\\xff\\xffU<challenge:int32>"
The challenge is requested with b"\\xff\\xff\\xff\\xffU\\xff\\xff\\xff\\xff".
"""

from __future__ import annotations

import argparse
import json
import socket
import struct
import sys

INFO_REQUEST = b"\xff\xff\xff\xffTSource Engine Query\x00"
PLAYER_CHALLENGE = b"\xff\xff\xff\xffU\xff\xff\xff\xff"


def _query(host: str, port: int, payload: bytes, timeout: float) -> bytes:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    try:
        sock.sendto(payload, (host, port))
        return sock.recvfrom(4096)[0]
    finally:
        sock.close()


def _reader(data: bytes):
    pos = 0

    def take(n: int) -> bytes:
        nonlocal pos
        if pos + n > len(data):
            raise ValueError("short packet")
        out = data[pos : pos + n]
        pos += n
        return out

    def byte() -> int:
        return take(1)[0]

    def short() -> int:
        return struct.unpack("<h", take(2))[0]

    def u16() -> int:
        return struct.unpack("<H", take(2))[0]

    def long() -> int:
        return struct.unpack("<i", take(4))[0]

    def string() -> str:
        nonlocal pos
        end = data.find(b"\x00", pos)
        if end < 0:
            raise ValueError("unterminated string")
        out = data[pos:end].decode("utf-8", "replace")
        pos = end + 1
        return out

    return take, byte, short, u16, long, string


def parse_info(data: bytes) -> dict:
    if not data.startswith(b"\xff\xff\xff\xff"):
        raise ValueError("not a GoldSrc reply")
    header = data[4]
    take, byte, _short, _u16, _long, string = _reader(data)

    if header == 0x49:  # 'I' modern A2S_INFO
        take(4)  # 0xFFFFFFFF prefix
        byte()   # header
        byte()   # protocol
        return {
            "hostname": string(),
            "map": string(),
            "folder": string(),
            "game": string(),
            "appid": _u16(),
            "players": byte(),
            "maxplayers": byte(),
            "bots": byte(),
        }
    if header == 0x6D:  # 'm' GoldSrc detailed info
        take(4)  # 0xFFFFFFFF prefix
        byte()   # header
        string()  # address
        return {
            "hostname": string(),
            "map": string(),
            "folder": string(),
            "game": string(),
            "players": byte(),
            "maxplayers": byte(),
            "bots": byte(),
        }
    raise ValueError(f"unexpected A2S_INFO header 0x{header:02x}")


def parse_players(data: bytes, challenge: int) -> dict:
    if not data.startswith(b"\xff\xff\xff\xff"):
        raise ValueError("not a GoldSrc reply")
    take, byte, _short, _u16, _long, string = _reader(data)
    take(4)          # 0xFFFFFFFF prefix
    header = byte()  # 0x41 'A' = challenge, 0x44 'D' = player list
    if header == 0x41:
        return {"challenge": _long(), "names": [], "players": 0}
    if header != 0x44:
        raise ValueError(f"unexpected A2S_PLAYER header 0x{header:02x}")
    count = byte()
    names = []
    for _ in range(count):
        byte()  # slot index
        names.append(string())
        _long()  # score
    return {"challenge": challenge, "players": count, "names": names}


def cmd_info(args) -> int:
    try:
        data = _query(args.host, args.port, INFO_REQUEST, args.timeout)
    except socket.timeout:
        print(json.dumps({"target": f"{args.host}:{args.port}", "error": "timeout"}))
        return 1
    try:
        info = parse_info(data)
    except ValueError as exc:
        print(json.dumps({"target": f"{args.host}:{args.port}", "error": str(exc)}))
        return 2
    info["target"] = f"{args.host}:{args.port}"
    print(json.dumps(info))
    return 0


def cmd_player(args) -> int:
    try:
        first = _query(args.host, args.port, PLAYER_CHALLENGE, args.timeout)
        challenge = parse_players(first, -1)["challenge"]
        payload = b"\xff\xff\xff\xffU" + struct.pack("<i", challenge)
        second = _query(args.host, args.port, payload, args.timeout)
        result = parse_players(second, challenge)
    except socket.timeout:
        print(json.dumps({"target": f"{args.host}:{args.port}", "error": "timeout"}))
        return 1
    except ValueError as exc:
        print(json.dumps({"target": f"{args.host}:{args.port}", "error": str(exc)}))
        return 2
    result["target"] = f"{args.host}:{args.port}"
    print(json.dumps(result))
    return 0


def cmd_rcon(args) -> int:
    """Send a GoldSrc rcon packet and report what came back.

    Format: ff ff ff ff "rcon <password> <command>". With no rcon_password
    set, ReHLDS' SV_Rcon_Validate returns NOSETPASSWORD before the challenge
    check and the redirect prints "Bad rcon_password." to the sender, so a
    refusal does produce a packet. Any packet that echoes the command output
    means rcon accepted the attempt.
    """
    payload = b"\xff\xff\xff\xffrcon " + args.password.encode() + b" " + args.command.encode()
    try:
        data = _query(args.host, args.port, payload, args.timeout)
    except socket.timeout:
        print(json.dumps({"target": f"{args.host}:{args.port}", "reply": None,
                          "error": "timeout", "refused": None}))
        return 1
    text = data[4:].decode("utf-8", "replace") if data.startswith(b"\xff\xff\xff\xff") else ""
    refused = "Bad rcon_password" in text or "No password set" in text
    print(json.dumps({"target": f"{args.host}:{args.port}", "reply": text[:400],
                      "refused": refused}))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["info", "player", "rcon"])
    parser.add_argument("host")
    parser.add_argument("port", type=int)
    parser.add_argument("--timeout", type=float, default=3.0)
    parser.add_argument("--password", default="x",
                        help="rcon password to attempt (default: a wrong one)")
    parser.add_argument("--command", default="echo rconprobe",
                        help="rcon command to attempt")
    args = parser.parse_args()
    if args.mode == "info":
        return cmd_info(args)
    if args.mode == "player":
        return cmd_player(args)
    return cmd_rcon(args)


if __name__ == "__main__":
    sys.exit(main())
