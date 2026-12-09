#!/usr/bin/env bash
# Re-run the OpenStrike writer audit for the local stack (add-openstrike-privacy 2.1).
#
# Reads the audit table in audit.md and checks it against reality:
#   - the compose file (always, no containers needed)
#   - the running container, when there is one
#
# Exit 0 = every writer in the table is off, tmpfs, or absent.
# Exit 1 = at least one mismatch (a writer came back).
#
# Usage:
#   cs_server/privacy/us/audit.sh            # static + running if present
#   cs_server/privacy/us/audit.sh --static   # compose/config only
#
# It never writes anything and never starts or stops containers.

set -uo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/../../../" && pwd)"
STACK="$ROOT/cs_server/stack"
COMPOSE=(docker compose -f "$STACK/docker-compose.yml")

MODE="${1:---all}"
FAILS=0
CHECKS=0

ok()   { CHECKS=$((CHECKS + 1)); printf '  ok    %s\n' "$*"; }
bad()  { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf '  FAIL  %s\n' "$*"; }
info() { printf '%s\n' "$*"; }

# Every writable state path the stack must keep off the image layer and off
# the host. Keep in sync with docker-compose.yml and audit.md.
REQUIRED_TMPFS=(
    /opt/hlds/cstrike/logs
    /opt/hlds/cstrike/cfg
    /opt/hlds/cstrike/demos
    /opt/hlds/cstrike/addons/amxmodx/logs
    /opt/hlds/cstrike/addons/amxmodx/data
    /opt/hlds/cstrike/addons/yapb/data
    /tmp
)

# Paths that must never be writable: config the engine reads is read-only,
# and only tmpfs scratch is writable. A writable config mount would let a
# local write path persist (Valve case 3).
FORBIDDEN_WRITABLE_CONFIG=(
    /opt/hlds/cstrike/addons/amxmodx/configs
)

info "== static: compose and config =="

compose_json="$("${COMPOSE[@]}" config --format json 2>/dev/null)"
if [ -z "$compose_json" ]; then
    bad "docker compose config failed (cannot audit the rendered stack)"
else
    tmpjson="$(mktemp "${TMPDIR:-/tmp}/openstrike-audit.XXXXXX")"
    printf '%s' "$compose_json" > "$tmpjson"
    result="$(python3 - "$tmpjson" "${REQUIRED_TMPFS[@]}" <<'PY' 2>/dev/null
import json, sys

with open(sys.argv[1]) as fh:
    svc = json.load(fh)["services"]["rehlds"]
required = sys.argv[2:]
problems = []

paths = [t.split(":")[0] for t in (svc.get("tmpfs") or [])]
for want in required:
    if want not in paths:
        problems.append(f"missing tmpfs mount: {want}")

driver = (svc.get("logging") or {}).get("driver", "")
if driver != "none":
    problems.append(f"logging driver is {driver!r}, expected none")

for v in svc.get("volumes") or []:
    if isinstance(v, dict) and v.get("type") == "bind":
        problems.append(f"bind mount present: {v.get('source')}")

if not svc.get("read_only"):
    problems.append("read_only rootfs is not enabled")

print("\n".join(problems))
PY
)"
    rm -f "$tmpjson"
    if [ -z "$result" ]; then
        ok "rendered compose: tmpfs coverage, logging none, read-only, no binds"
    else
        while IFS= read -r line; do
            [ -n "$line" ] && bad "rendered compose: $line"
        done <<< "$result"
    fi

    for forbid in "${FORBIDDEN_WRITABLE_CONFIG[@]}"; do
        if printf '%s' "$compose_json" | grep -Fq "$forbid:"; then
            bad "writable config mount present: $forbid"
        else
            ok "no writable config mount at $forbid"
        fi
    done
fi

# server.cfg privacy lines. Each one turns off a named writer.
cfg="$STACK/configs/server.cfg"
if [ -f "$cfg" ]; then
    check_cfg() { # pattern label
        if grep -Eq -- "$1" "$cfg"; then ok "server.cfg: $2"; else bad "server.cfg missing: $2"; fi
    }
    check_cfg '^[[:space:]]*log[[:space:]]+off' 'engine log off'
    check_cfg '^[[:space:]]*mp_logmessages[[:space:]]+0' 'mp_logmessages 0'
    check_cfg '^[[:space:]]*sv_logbans[[:space:]]+0' 'sv_logbans 0'
    if grep -Eq '^[[:space:]]*logaddress_add' "$cfg"; then
        bad "server.cfg adds a logaddress sink"
    else
        ok "server.cfg has no logaddress_add"
    fi
    check_cfg '^[[:space:]]*sv_allowupload[[:space:]]+0' 'sv_allowupload 0'
    check_cfg '^[[:space:]]*sv_voiceenable[[:space:]]+1' 'sv_voiceenable 1'
    check_cfg '^[[:space:]]*sv_enableoldqueries[[:space:]]+0' 'sv_enableoldqueries 0'
    if grep -Eq '^[[:space:]]*rcon_password[[:space:]]+"?[^"[:space:]]' "$cfg"; then
        bad "server.cfg sets an rcon password; it must stay unset"
    else
        ok "server.cfg leaves rcon_password unset"
    fi
else
    bad "missing configs/server.cfg"
fi

# Entrypoint must not create writers either.
ep="$STACK/rehlds/entrypoint.sh"
if [ -f "$ep" ]; then
    if grep -Fq 'yb_graph_url \"\"' "$ep"; then
        ok "entrypoint disables YaPB runtime graph download"
    else
        bad "entrypoint does not disable yb_graph_url"
    fi
fi

# Entrypoint must refuse path traversal, absolute paths and symlinked
# config files. This runs the real script against a throwaway tree, so the
# guard is tested, not grepped.
ep="$STACK/rehlds/entrypoint.sh"
if [ -f "$ep" ]; then
    guard_root="$(mktemp -d "${TMPDIR:-/tmp}/openstrike-guard.XXXXXX")"
    mkdir -p "$guard_root/cstrike"
    : > "$guard_root/cstrike/mapcycle.txt"

    expect_reject() { # label env-assignment...
        local label="$1"; shift
        if env CS16_HLDIR="$guard_root" CS16_ENGINE_BIN=/bin/true "$@" sh "$ep" >/dev/null 2>&1; then
            bad "entrypoint accepted $label"
        else
            ok "entrypoint rejects $label"
        fi
    }
    expect_reject 'mapcycle traversal'      CS16_MAPCYCLE='../etc'
    expect_reject 'start map traversal'     CS16_STARTMAP='../passwd'
    expect_reject 'absolute mapcycle'       CS16_MAPCYCLE='/etc/passwd'
    expect_reject 'non-http download URL'   CS16_DOWNLOADURL='file:///etc/passwd'
    expect_reject 'fastdl traversal'        CS16_DOWNLOADURL='https://x/../y'

    ln -sf /etc/passwd "$guard_root/cstrike/mapcycle_symlink.txt"
    expect_reject 'symlinked mapcycle' CS16_MAPCYCLE='symlink'

    rm -rf "$guard_root"
fi

if [ "$MODE" = "--static" ]; then
    info ""
    info "checks=$CHECKS fails=$FAILS"
    [ "$FAILS" -eq 0 ] || exit 1
    exit 0
fi

info ""
info "== running: container mounts =="
cid="$("${COMPOSE[@]}" ps -q rehlds 2>/dev/null | head -1)"
if [ -z "$cid" ]; then
    info "  (no running rehlds container; running checks skipped)"
else
    read_only="$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$cid")"
    driver="$(docker inspect -f '{{.HostConfig.LogConfig.Type}}' "$cid")"
    [ "$read_only" = "true" ] && ok "rootfs is read-only" || bad "rootfs is writable"
    [ "$driver" = "none" ] && ok "log driver is none" || bad "log driver is $driver"

    binds="$(docker inspect -f '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}} {{end}}{{end}}' "$cid")"
    if [ -z "$binds" ]; then ok "no host bind mounts"; else bad "host binds: $binds"; fi

    # findmnt inside the container: each state path must be a tmpfs.
    mounts="$(docker exec "$cid" findmnt -n -o TARGET,FSTYPE 2>/dev/null)"
    if [ -z "$mounts" ]; then
        info "  (findmnt unavailable in the image; skipped the in-container mount check)"
    else
        for want in "${REQUIRED_TMPFS[@]}"; do
            if printf '%s\n' "$mounts" | grep -Eq "^${want}[[:space:]]+tmpfs$"; then
                ok "tmpfs mounted at $want"
            else
                bad "no tmpfs at $want"
            fi
        done
    fi

    # The engine log writer must be off: no file may exist in logs/.
    if docker exec "$cid" sh -c 'test -d /opt/hlds/cstrike/logs && [ -z "$(ls -A /opt/hlds/cstrike/logs)" ]' 2>/dev/null; then
        ok "cstrike/logs is empty while the server runs"
    else
        bad "cstrike/logs contains files while the server runs (engine log writer is on)"
    fi
fi

info ""
info "checks=$CHECKS fails=$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
exit 0
