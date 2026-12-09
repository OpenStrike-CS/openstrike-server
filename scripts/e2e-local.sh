#!/usr/bin/env bash
#
# Bring OpenStrike up locally, end to end, from the repos.
#
#   scripts/e2e-local.sh [--port 8090] [--modules DIR] [--no-game]
#
# What it wires together:
#
#   openstrike-web      the landing, the themes, the module graph
#   openstrike-server   this repo: the API, the A2S probe, the relay
#   a game server       the local lab, over UDP
#   client modules      built in openstrike-clients, staged into a
#                       runtime directory. Never committed anywhere
#
# What it is NOT: a deployment. It binds to localhost, it serves over
# plain HTTP, and it trusts the directories it is pointed at.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

PORT=8090
MODULES=""
GAME=1
GAME_ADDR="${OPENSTRIKE_GAME_ADDR:-127.0.0.1:27815}"

while [ $# -gt 0 ]; do
  case "$1" in
    --port)    PORT="$2"; shift 2 ;;
    --modules) MODULES="$2"; shift 2 ;;
    --no-game) GAME=0; shift ;;
    -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

die()  { printf '\n\033[31m%s\033[0m\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }

WEB="$(cd "$ROOT/../openstrike-web" 2>/dev/null && pwd)"
[ -n "$WEB" ] || die "openstrike-web is not beside this repo.

Clone them side by side:

  parent/
    openstrike-web/
    openstrike-server/"

step "1. Checking the pieces"
[ -f "$WEB/public/index.html" ] || die "no landing at $WEB/public"
[ -d "$WEB/src/core" ]          || die "no module graph at $WEB/src"
note "web:     $WEB"
note "server:  $ROOT"

if [ -n "$MODULES" ]; then
  [ -d "$MODULES" ] || die "no modules directory at $MODULES"
  MODULES="$(cd "$MODULES" && pwd)"
  note "modules: $MODULES"
  missing=""
  for f in xash.js xash.wasm client_emscripten_wasm32.so fflate.js; do
    [ -f "$MODULES/$f" ] || missing="$missing $f"
  done
  [ -n "$missing" ] && note "missing from modules:$missing (the browser client will not boot)"
else
  note "modules: none. The site and the API come up; the in-browser client does not."
fi

step "2. Game server"
if [ "$GAME" -eq 1 ]; then
  host="${GAME_ADDR%:*}"; port="${GAME_ADDR##*:}"
  if nc -z -u -w1 "$host" "$port" 2>/dev/null || true; then
    note "expecting a server at $GAME_ADDR"
  fi
  SERVERS="OpenStrike-1=$GAME_ADDR"
else
  note "skipped (--no-game). /api/servers will report nothing up."
  SERVERS=""
fi

step "3. Assembling the play directory"
# The split put the in-browser client's PAGE in openstrike-web and its
# MODULES in openstrike-clients releases. /play has to serve both, so
# something has to put them in one directory. In a deployment that is
# a step in the pipeline; here it is this.
#
# Overlay, not copy-on-top-of-a-repo: the staging directory is under
# .run/ and neither source is written to.
PLAY="$ROOT/.run/play"
rm -rf "$PLAY"; mkdir -p "$PLAY"
if [ -d "$WEB/public/play" ]; then
  cp -R "$WEB/public/play/." "$PLAY/"
  note "page from openstrike-web: $(find "$WEB/public/play" -type f | wc -l | tr -d ' ') files"
fi
if [ -n "$MODULES" ]; then
  # Hard-link where we can: gamedata.zip is 282 MB and copying it on
  # every run is a minute nobody needs to spend.
  cp -Rl "$MODULES/." "$PLAY/" 2>/dev/null || cp -R "$MODULES/." "$PLAY/"
  note "modules: $(find "$MODULES" -type f | wc -l | tr -d ' ') files, linked"
fi
[ -f "$PLAY/index.html" ] || note "no index.html in the play directory; /play will report the client is not installed"

step "4. Building the API"
cd api
go build -o "$ROOT/.run/openstrike-api" ./cmd/* 2>/dev/null \
  || go build -o "$ROOT/.run/openstrike-api" ./cmd/openstrike-web \
  || die "go build failed"
cd "$ROOT"
note "built .run/openstrike-api"

step "5. Serving"
echo
echo "    http://localhost:$PORT"
echo
echo "    /            the landing, themed"
echo "    /api/servers the probe, live"
echo "    /ws/game/ID  the relay"
[ -n "$MODULES" ] && echo "    /play/*      the client modules"
echo
echo "    Ctrl-C to stop."
echo

exec env \
  OPENSTRIKE_PRODUCT_NAME="OpenStrike CS" \
  OPENSTRIKE_STATIC_DIR="$WEB/public" \
  OPENSTRIKE_SRC_DIR="$WEB/src" \
  OPENSTRIKE_PLAY_DIR="$PLAY" \
  OPENSTRIKE_SERVERS="$SERVERS" \
  OPENSTRIKE_BIND="127.0.0.1" \
  OPENSTRIKE_WEB_PORT="$PORT" \
  OPENSTRIKE_PUBLIC_HOST="localhost" \
  "$ROOT/.run/openstrike-api"
