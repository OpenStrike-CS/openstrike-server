#!/usr/bin/env bash
# H5 artifact gate + A2S smoke for the deployed droplet.
#
# The gate exists because v1 deploys a tarball: "apply succeeded" does not
# prove the server now running is the artifact we tested locally. This script
# therefore REFUSES to certify a deploy unless a local transcript under tmp/
# records the tested artifact and the droplet's running container matches it.
#
# Transcript format (one key=value per line, '#' comments ok):
#   image_id=sha256:abc...            # docker image inspect --format '{{.Id}}'
#   image_digest=sha256:abc...        # same field, spec wording
#   xashds_version=Xash3D FWGS ...    # first line of `xashds -version`
#
# Usage:
#   make probe
#   TRANSCRIPT=/path/transcript.txt TARGET=1.2.3.4 PORT=27015 ./probe.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/../../.." && pwd)"

tf_out() { terraform -chdir="$here" output -raw "$1" 2>/dev/null || true; }

ADDR="${ADDR:-$(tf_out connect_address)}"
TARGET="${TARGET:-${ADDR%:*}}"
PORT="${PORT:-${ADDR##*:}}"
PORT="${PORT:-27015}"
SSH_HOST="${SSH_HOST:-$(tf_out droplet_ipv4)}"
SSH_HOST="${SSH_HOST:-$TARGET}"
TRANSCRIPT="${TRANSCRIPT:-$repo_root/tmp/do-artifact-transcript.txt}"
LOG="$repo_root/tmp/do-probe-$(date +%Y%m%d-%H%M%S).log"

mkdir -p "$repo_root/tmp"
exec > >(tee -a "$LOG") 2>&1

fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS  $*"; }
no() { say "FAIL  $*"; fail=1; }

say "probe target : $TARGET:$PORT (ssh via $SSH_HOST)"
say "transcript   : $TRANSCRIPT"
say "log          : $LOG"
say

if [ -z "$TARGET" ]; then
  no "no target: terraform output unavailable and TARGET not set"
  exit 1
fi

# --- 1. A2S_INFO -----------------------------------------------------------
say "== A2S_INFO =="
if python3 - "$TARGET" "$PORT" <<'PY'
import socket, sys, time

host, port = sys.argv[1], int(sys.argv[2])
req = b"\xff\xff\xff\xffTSource Engine Query\x00"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(5.0)
t0 = time.monotonic()
try:
    s.sendto(req, (host, port))
    data, _ = s.recvfrom(4096)
except socket.timeout:
    print(f"FAIL  A2S_INFO timeout after 5s to {host}:{port}/udp")
    sys.exit(1)
except OSError as e:
    print(f"FAIL  A2S_INFO unreachable to {host}:{port}/udp ({e})")
    sys.exit(1)
rtt_ms = (time.monotonic() - t0) * 1000
print(f"RTT   {rtt_ms:.1f} ms")

if len(data) < 6 or data[:4] != b"\xff\xff\xff\xff":
    print(f"FAIL  bad response header: {data[:16]!r}")
    sys.exit(1)
kind = data[4]
if kind == 0x49:  # modern A2S_INFO reply
    parts = data[6:].split(b"\x00")
    name = parts[0].decode("utf-8", "replace")
    mapname = parts[1].decode("utf-8", "replace") if len(parts) > 1 else "?"
    # protocol(1) name(0) map(0) folder(0) game(0) appid(2) players(1) max(1)
    tail = data[6 + len(parts[0]) + 1 + len(parts[1]) + 1:]
    players = maxp = None
    if len(tail) >= 22:
        # skip folder and game strings
        idx = 0
        for _ in range(2):
            idx = tail.index(b"\x00", idx) + 1
        players = tail[idx + 2]
        maxp = tail[idx + 3]
    print(f"OK    {name} | map {mapname} | {players}/{maxp} | reply 0x49")
elif kind == 0x6D:  # legacy GoldSrc reply (pre-2008 wire format)
    fields = data[5:].split(b"\x00", 2)
    addr = fields[0].decode("utf-8", "replace")
    name = fields[1].decode("utf-8", "replace") if len(fields) > 1 else "?"
    mapname = fields[2].split(b"\x00")[0].decode("utf-8", "replace") if len(fields) > 2 else "?"
    print(f"OK    {name} | map {mapname} | legacy 0x6D reply @ {addr}")
else:
    print(f"FAIL  unexpected reply type 0x{kind:02x}")
    sys.exit(1)
PY
then
  ok "A2S_INFO answered"
else
  no "A2S_INFO did not answer"
fi

# --- 2. Port surface -------------------------------------------------------
say
say "== port surface =="
python3 - "$TARGET" "$PORT" <<'PY' || fail=1
import socket, sys

host, game_port = sys.argv[1], int(sys.argv[2])

def tcp(port):
    s = socket.socket()
    s.settimeout(5)
    try:
        s.connect((host, port))
        return True
    except OSError:
        return False
    finally:
        s.close()

good = True
if tcp(22):
    print("PASS  tcp/22 reachable from here (operator IP)")
else:
    print("FAIL  tcp/22 refused (cloud firewall source drift? operator IP changed?)")
    good = False
if tcp(game_port):
    print(f"FAIL  tcp/{game_port} is open; only udp/{game_port} may be published")
    good = False
else:
    print(f"PASS  tcp/{game_port} closed (game is udp only)")
sys.exit(0 if good else 1)
PY

# --- 3. H5 artifact gate ---------------------------------------------------
say
say "== H5 artifact gate =="
if [ ! -f "$TRANSCRIPT" ]; then
  no "transcript missing: $TRANSCRIPT"
  say "      capture it from the locally tested stack first, e.g."
  say "        docker compose ps -q | xargs docker inspect --format 'image_id={{.Image}}'"
  say "      (see docs/learnings/013-do-infra.md for the full recipe)"
  exit 1
fi

expected_id="$(awk -F= '/^image_(id|digest)=/{print $2; exit}' "$TRANSCRIPT")"
expected_ver="$(awk -F= '/^xashds_version=/{sub(/^xashds_version=/, ""); print; exit}' "$TRANSCRIPT")"

if [ -z "$expected_id" ] && [ -z "$expected_ver" ]; then
  no "transcript has neither image_id= nor xashds_version="
  exit 1
fi

if [ -n "$expected_id" ]; then
  remote_id="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
    "root@$SSH_HOST" \
    "cd /opt/cs16 && cid=\$(docker compose ps -q | head -n1); [ -n \"\$cid\" ] || { echo NO_CONTAINER; exit 0; }; docker inspect --format '{{.Image}}' \"\$cid\"" \
    2>/dev/null || echo SSH_FAILED)"
  if [ "$remote_id" = "$expected_id" ]; then
    ok "deployed image id matches transcript ($expected_id)"
  else
    no "image mismatch: transcript=$expected_id deployed=${remote_id:-<none>}"
  fi
fi

if [ -n "$expected_ver" ]; then
  remote_ver="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
    "root@$SSH_HOST" \
    "cd /opt/cs16 && docker compose exec -T xashds xashds -version 2>/dev/null | head -n1" \
    2>/dev/null || true)"
  if [ -n "$remote_ver" ] && [ "$remote_ver" = "$expected_ver" ]; then
    ok "deployed xashds version matches transcript ($expected_ver)"
  else
    no "version mismatch: transcript=${expected_ver} deployed=${remote_ver:-<none>}"
  fi
fi

say
if [ "$fail" -ne 0 ]; then
  say "PROBE: RED (log: $LOG)"
  exit 1
fi
say "PROBE: GREEN (log: $LOG)"
