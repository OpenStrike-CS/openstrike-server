#!/usr/bin/env bash
# Create or update the Cloudflare A/AAAA record for the CS16 droplet.
#
# The record points at the droplet's reserved IP, so a droplet rebuild does
# not invalidate the hostname. Default is DNS-only (gray cloud): see README.md
# for why the game UDP port and Let's Encrypt both need that.
#
# Inputs (environment, never arguments):
#   CF_API_TOKEN  scoped API token with Zone:DNS:Edit
#   CF_ZONE       zone name, e.g. example.com
#   CF_RECORD     record name: "@", "play" or "play.example.com"
#   CF_CONTENT    IPv4 or IPv6 address (the reserved IP)
#   CF_PROXIED    optional, "false" by default
#   CF_TTL        optional, 300 by default
#
# Usage:
#   CF_API_TOKEN=... CF_ZONE=example.com CF_RECORD=play \
#     CF_CONTENT=203.0.113.10 ./dns.sh --dry-run
#   CF_API_TOKEN=... ... ./dns.sh
set -euo pipefail

API="https://api.cloudflare.com/client/v4"
DRY_RUN=0
CF_PROXIED="${CF_PROXIED:-false}"
CF_TTL="${CF_TTL:-300}"

usage() {
  sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  printf 'dns.sh: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'dns.sh: %s\n' "$*" >&2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (use --dry-run or --help)"
      ;;
  esac
  shift
done

# --- input validation (no network, no token echo) --------------------------

[ -n "${CF_API_TOKEN:-}" ] || die "CF_API_TOKEN is required (Zone:DNS:Edit scope)"
[ "${#CF_API_TOKEN}" -ge 20 ] || die "CF_API_TOKEN looks too short; check the token export"

[ -n "${CF_ZONE:-}" ] || die "CF_ZONE is required (e.g. example.com)"
[[ "$CF_ZONE" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] ||
  die "CF_ZONE must be a lowercase DNS zone such as example.com"

[ -n "${CF_RECORD:-}" ] || die "CF_RECORD is required (@, play, or play.example.com)"
[[ "$CF_RECORD" == "@" || "$CF_RECORD" =~ ^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?)*$ ]] ||
  die "CF_RECORD must be '@' or a DNS label (letters, digits, dash, underscore)"

[ -n "${CF_CONTENT:-}" ] || die "CF_CONTENT is required (the reserved IP)"
python3 - "$CF_CONTENT" <<'PY' || die "CF_CONTENT must be a valid IPv4 or IPv6 address"
import ipaddress
import sys
try:
    ipaddress.ip_address(sys.argv[1])
except ValueError:
    sys.exit(1)
PY

case "$CF_PROXIED" in
  true | false) ;;
  *) die "CF_PROXIED must be true or false" ;;
esac

[[ "$CF_TTL" =~ ^[0-9]+$ ]] || die "CF_TTL must be an integer"
[ "$CF_TTL" -ge 60 ] && [ "$CF_TTL" -le 86400 ] || die "CF_TTL must be between 60 and 86400"

if [[ "$CF_CONTENT" == *:* ]]; then
  RECORD_TYPE="AAAA"
else
  RECORD_TYPE="A"
fi

case "$CF_RECORD" in
  "@") FQDN="$CF_ZONE" ;;
  *".$CF_ZONE") FQDN="$CF_RECORD" ;;
  *) FQDN="$CF_RECORD.$CF_ZONE" ;;
esac

if [ "$CF_PROXIED" = "true" ]; then
  note "warning: proxied=true. Cloudflare does not proxy UDP and the"
  note "         HTTP-01 challenge may break. DNS-only is the supported path."
fi

BODY="$(python3 - "$RECORD_TYPE" "$FQDN" "$CF_CONTENT" "$CF_TTL" "$CF_PROXIED" <<'PY'
import json
import sys

rtype, name, content, ttl, proxied = sys.argv[1:]
print(json.dumps({
    "type": rtype,
    "name": name,
    "content": content,
    "ttl": int(ttl),
    "proxied": proxied == "true",
}, separators=(",", ":")))
PY
)"

if [ "$DRY_RUN" -eq 1 ]; then
  cat <<EOF
[dry-run] no network calls, no token sent, nothing changed.

  record   $RECORD_TYPE $FQDN -> $CF_CONTENT (ttl=$CF_TTL proxied=$CF_PROXIED)

  step 1   GET  $API/zones?name=$CF_ZONE
  step 2   GET  $API/zones/<zone-id>/dns_records?type=$RECORD_TYPE&name=$FQDN
  step 3a  PATCH $API/zones/<zone-id>/dns_records/<record-id>   # if it exists
  step 3b  POST  $API/zones/<zone-id>/dns_records                # if it is new
  body     $BODY

  auth header is read from CF_API_TOKEN and never printed.
EOF
  exit 0
fi

# --- Cloudflare API v4 -----------------------------------------------------

CF_CODE=""
CF_BODY=""

cf_error() {
  python3 - <<'PY' 2>/dev/null || true
import json
import os
import sys

try:
    errors = json.loads(os.environ.get("CF_BODY", "{}")).get("errors") or []
except Exception:
    errors = []
print("; ".join(str(e.get("message", e)) for e in errors) or "no error body")
PY
}

cf_request() {
  local method="$1" path="$2" data="${3:-}" out
  if [ -n "$data" ]; then
    out="$(curl -sS --max-time 20 -X "$method" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -H "Content-Type: application/json" \
      --data "$data" \
      -w $'\n%{http_code}' \
      "$API$path")" || die "network error on $method $path"
  else
    out="$(curl -sS --max-time 20 -X "$method" \
      -H "Authorization: Bearer $CF_API_TOKEN" \
      -w $'\n%{http_code}' \
      "$API$path")" || die "network error on $method $path"
  fi

  CF_CODE="${out##*$'\n'}"
  CF_BODY="${out%$'\n'*}"

  [[ "$CF_CODE" =~ ^2[0-9][0-9]$ ]] || die "$method $path -> HTTP $CF_CODE: $(CF_BODY="$CF_BODY" cf_error)"
}

json_field() {
  python3 - "$1" "$2" <<'PY'
import json
import sys

path = sys.argv[1].split(".")
try:
    value = json.loads(sys.argv[2])
    for key in path:
        if isinstance(value, list):
            value = value[int(key)]
        else:
            value = value[key]
except Exception:
    value = None
if value is None:
    print("")
elif isinstance(value, bool):
    print("true" if value else "false")
else:
    print(value)
PY
}

cf_request GET "/zones?name=$CF_ZONE&per_page=1"
ZONE_ID="$(json_field 'result.0.id' "$CF_BODY")"
[ -n "$ZONE_ID" ] || die "zone '$CF_ZONE' not found or token lacks access"

cf_request GET "/zones/$ZONE_ID/dns_records?type=$RECORD_TYPE&name=$FQDN&per_page=1"
RECORD_ID="$(json_field 'result.0.id' "$CF_BODY")"
CURRENT="$(json_field 'result.0.content' "$CF_BODY")"
CURRENT_PROXIED="$(json_field 'result.0.proxied' "$CF_BODY")"
CURRENT_TTL="$(json_field 'result.0.ttl' "$CF_BODY")"

if [ -n "$RECORD_ID" ]; then
  if [ "$CURRENT" = "$CF_CONTENT" ] && [ "$CURRENT_PROXIED" = "$CF_PROXIED" ] && [ "$CURRENT_TTL" = "$CF_TTL" ]; then
    echo "dns.sh: unchanged $RECORD_TYPE $FQDN -> $CF_CONTENT (ttl=$CF_TTL proxied=$CF_PROXIED)"
    exit 0
  fi
  cf_request PATCH "/zones/$ZONE_ID/dns_records/$RECORD_ID" "$BODY"
  echo "dns.sh: updated $RECORD_TYPE $FQDN -> $CF_CONTENT (was $CURRENT, proxied=$CF_PROXIED)"
else
  cf_request POST "/zones/$ZONE_ID/dns_records" "$BODY"
  echo "dns.sh: created $RECORD_TYPE $FQDN -> $CF_CONTENT (proxied=$CF_PROXIED)"
fi
