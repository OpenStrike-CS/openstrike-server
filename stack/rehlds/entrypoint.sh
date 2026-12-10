#!/bin/sh
# OpenStrike game-server entrypoint.
#
# Renders a boot config from the environment into the tmpfs-mounted cfg dir,
# copies the baked bot graphs into the tmpfs data dir, then execs the server.
# Nothing here writes outside the tmpfs mounts described in
# cs_server/stack/docker-compose.yml.
#
# Every string that identifies the space comes from env (CS16_HOSTNAME,
# CS16_MOTD) and every tunable that the fleet overrides comes from env too
# (start map, mapcycle file, maxplayers, bot quota, port, download URL).

set -eu

# The same script drives both engines: rehlds by default, xashds when the
# alternative profile sets CS16_HLDIR/CS16_ENGINE_BIN/CS16_ENGINE_ARGS.
: "${CS16_HLDIR:=/opt/hlds}"
: "${CS16_ENGINE_BIN:=./hlds_linux}"
: "${CS16_ENGINE_ARGS:=}"

CFG_DIR="$CS16_HLDIR/cstrike/cfg"
YAPB_DATA="$CS16_HLDIR/cstrike/addons/yapb/data"

: "${CS16_HOSTNAME:=Counter-Strike 1.6 Server}"
: "${CS16_MOTD:=Welcome.}"
: "${CS16_STARTMAP:=de_dust2}"
: "${CS16_MAPCYCLE:=classic}"
: "${CS16_MAXPLAYERS:=16}"
: "${CS16_BOT_QUOTA:=0}"
# sv_lan 0 makes ReHLDS demand a Steam ticket and reject the wasm browser
# client with "STEAM validation rejected", so the product's own client can
# never join. The game port binds 127.0.0.1 on the host and only the relay
# reaches it, so LAN mode adds no exposure. An operator can still set
# CS16_LAN=0 explicitly.
: "${CS16_LAN:=1}"
# Site code the stats plugin stamps on records and on the map-end marker.
# Defaults to the production room code; the fleet overrides it per league.
: "${CS16_SITE_CODE:=OpenStrike-01}"
: "${CS16_DOWNLOADURL:=}"
: "${CS16_RCON_PASSWORD:=}"
: "${CS16_PORT:=27015}"
: "${CS16_TIMELIMIT:=30}"
# The tag YaPB puts in front of every bot name, so a human can tell a
# bot from a player at a glance. Default "[BOT] "; set empty to hide it.
: "${CS16_BOT_PREFIX:=[BOT] }"

die() { echo "cs16-entrypoint: $*" >&2; exit 1; }

# ---- input validation -----------------------------------------------------
# Env is operator input, not player input, but a stray quote or newline
# would corrupt the generated cfg. Refuse instead of emitting garbage.
clean() { printf '%s' "$1" | tr -d '\r\n' | tr -d '"\\'; }

case "$CS16_STARTMAP" in
    *[!a-z0-9_]*) die "CS16_STARTMAP must match [a-z0-9_]+, got '$CS16_STARTMAP'" ;;
esac
case "$CS16_MAPCYCLE" in
    *[!a-zA-Z0-9_-]*) die "CS16_MAPCYCLE must match [a-zA-Z0-9_-]+, got '$CS16_MAPCYCLE'" ;;
esac
case "$CS16_MAXPLAYERS" in
    ''|*[!0-9]*) die "CS16_MAXPLAYERS must be numeric, got '$CS16_MAXPLAYERS'" ;;
esac
case "$CS16_BOT_QUOTA" in
    ''|*[!0-9]*) die "CS16_BOT_QUOTA must be numeric, got '$CS16_BOT_QUOTA'" ;;
esac
# Fill keeps total players at quota; autovacate kicks a bot when a human
# joins, so a human always gets a free slot (10v10 product rule).
CS16_BOT_MODE="normal"
CS16_BOT_AUTOVACATE="0"
if [ "$CS16_BOT_QUOTA" -gt 0 ]; then
    CS16_BOT_MODE="fill"
    CS16_BOT_AUTOVACATE="1"
fi
case "$CS16_PORT" in
    ''|*[!0-9]*) die "CS16_PORT must be numeric, got '$CS16_PORT'" ;;
esac

# ---- config-path immutability (Valve case 3, HackerOne #590279) ----------
# mapcyclefile is a cvar whose value reaches FS_Open(..., "wt") in
# CServerRemoteAccess::SetValue, with no canonicalization upstream. The
# only thing that keeps that primitive out of reach is that the path is
# chosen here, from a closed set, and never accepted from the network.
# Refuse anything that could leave the game dir, plus symlinks.
guard_relpath() { # name value
    case "$2" in
        /*)              die "$1 must be relative, got '$2'" ;;
        *..*)            die "$1 must not contain '..', got '$2'" ;;
        *//*|*:*)        die "$1 has an illegal path element, got '$2'" ;;
    esac
}

case "$CS16_MAPCYCLE" in
    classic|default) MAPCYCLE_FILE=mapcycle.txt ;;
    *)               MAPCYCLE_FILE="mapcycle_${CS16_MAPCYCLE}.txt" ;;
esac
guard_relpath CS16_MAPCYCLE "$MAPCYCLE_FILE"
MAPCYCLE_PATH="$CS16_HLDIR/cstrike/$MAPCYCLE_FILE"
[ -L "$MAPCYCLE_PATH" ] && die "mapcycle file must not be a symlink: $MAPCYCLE_PATH"
[ -f "$MAPCYCLE_PATH" ] \
    || die "unknown mapcycle '$CS16_MAPCYCLE' (no cstrike/$MAPCYCLE_FILE)"
[ "$(cd "$(dirname "$MAPCYCLE_PATH")" && pwd -P)" = "$(cd "$CS16_HLDIR/cstrike" && pwd -P)" ] \
    || die "mapcycle file resolved outside cstrike/: $MAPCYCLE_PATH"

# Every map in the cycle must have a .bsp before we start.
#
# The engine does not check. It changes level into a map that is not
# there, and what players see is the server dropping everyone at the
# end of a round, over and over. The cause is a one-line typo in a
# cycle file and it is miserable to diagnose from the inside, so the
# server refuses to come up instead.
#
# CS16_SKIP_MAP_CHECK=1 is for a deployment that mounts its maps after
# start. It is a promise that they will be there, and it is the
# operator's to make.
if [ "${CS16_SKIP_MAP_CHECK:-0}" != "1" ]; then
    missing=""
    found=0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%//*}"
        line="$(printf '%s' "$line" | tr -d '[:space:]')"
        [ -z "$line" ] && continue
        case "$line" in
            *[!a-z0-9_-]*) die "mapcycle $MAPCYCLE_FILE has an illegal map name: '$line'" ;;
        esac
        found=$((found + 1))
        [ -f "$CS16_HLDIR/cstrike/maps/$line.bsp" ] || missing="$missing $line"
    done < "$MAPCYCLE_PATH"

    [ "$found" -gt 0 ] \
        || die "mapcycle $MAPCYCLE_FILE names no maps (only comments or blank lines)"

    if [ -n "$missing" ]; then
        printf 'FATAL: %s names maps with no .bsp in cstrike/maps:\n' "$MAPCYCLE_FILE" >&2
        for m in $missing; do printf '  %s\n' "$m" >&2; done
        printf '\nFetch them, or rebuild the cycle from what you have:\n' >&2
        printf '  scripts/make-mapcycle.sh --maps all --maps-dir <your maps dir>\n' >&2
        printf '\nTo start anyway (maps mounted later): CS16_SKIP_MAP_CHECK=1\n' >&2
        exit 1
    fi
    printf 'mapcycle %s: %s maps, all present\n' "$MAPCYCLE_FILE" "$found"
fi

# MOTD is written to a fixed path, never from env-supplied directories.
MOTD_REL="cfg/motd.txt"

# The fastdl URL is the only other config-driven network value. Accept a
# plain http(s) URL and nothing else: no quotes (already stripped), no
# traversal, no scheme abuse, no file://.
if [ -n "$CS16_DOWNLOADURL" ]; then
    case "$CS16_DOWNLOADURL" in
        http://*|https://*) : ;;
        *) die "CS16_DOWNLOADURL must be http(s)://, got '$CS16_DOWNLOADURL'" ;;
    esac
    case "$CS16_DOWNLOADURL" in
        *..*) die "CS16_DOWNLOADURL must not contain '..'" ;;
    esac
    case "$CS16_DOWNLOADURL" in
        *[!A-Za-z0-9._~:/%+\&=-]*) die "CS16_DOWNLOADURL has characters outside the URL set" ;;
    esac
fi

# ---- tmpfs state ----------------------------------------------------------
mkdir -p "$CFG_DIR" "$YAPB_DATA/graph"

# YaPB creates its cvars when the plugin loads, reading conf/yapb.cfg. It
# rejects partial files and regenerates its defaults (quota 9, normal), so
# the env values go into the COMPLETE baked template, not a short file.
# The plugin also saves the whole config at load; with quota present it
# keeps our values (yb_ignore_cvars_on_changelevel covers quota).
YAPB_CONF="${YAPB_DATA%/data}/conf"
mkdir -p "$YAPB_CONF"
# clean() drops quotes/backslashes/newlines; also escape sed's & and the
# | delimiter so an operator prefix cannot corrupt the generated cvar.
YB_PREFIX=$(clean "$CS16_BOT_PREFIX" | sed -e 's/[&|]/\\&/g')
{
    sed -e "s/^yb_quota \"[0-9]*\"/yb_quota \"$CS16_BOT_QUOTA\"/" \
        -e "s|^yb_name_prefix \"[^\"]*\"|yb_name_prefix \"$YB_PREFIX\"|" \
        -e "s/^yb_quota_mode \"[a-z]*\"/yb_quota_mode \"$CS16_BOT_MODE\"/" \
        -e "s/^yb_autovacate \"[0-9]*\"/yb_autovacate \"$CS16_BOT_AUTOVACATE\"/" \
        -e "s/^yb_join_after_player \"[0-9]*\"/yb_join_after_player \"0\"/" \
        -e "s|^yb_graph_url \"[^\"]*\"|yb_graph_url \"\"|" \
        -e "s|^yb_graph_url_upload \"[^\"]*\"|yb_graph_url_upload \"\"|" \
        -e "s/^yb_graph_auto_collect_db \"[0-9]*\"/yb_graph_auto_collect_db \"0\"/" \
        /opt/cs16/yapb.cfg.template
} > "$YAPB_CONF/yapb.cfg"

# Graphs ship read-only at /opt/cs16/yapb-graph; the copy lives and dies with
# the tmpfs, so a bot that rewrites a graph cannot leave anything behind.
if [ -d /opt/cs16/yapb-graph ]; then
    cp -f /opt/cs16/yapb-graph/*.graph "$YAPB_DATA/graph/" 2>/dev/null || true
fi

# MOTD is a file the engine reads. Write it to the tmpfs cfg dir and point
# motdfile at it; the image also carries a neutral cstrike/motd.txt fallback.
printf '%s\n' "$CS16_MOTD" > "$CFG_DIR/motd.txt"

# ---- generated env config -------------------------------------------------
# The content tree ships cstrike/server.cfg with hostname "Counter-Strike 1.6
# Server", and ReHLDS executes it after the boot config, so its hostname and
# sv_lan win and A2S keeps advertising the stock name. The game dir sits on a
# read-only rootfs, so that baked file cannot be rewritten; point
# servercfgfile (execd once at startup) and mapchangecfgfile (execd after
# every map load) at this tmpfs copy instead, which carries the env values.
ENV_CFG="$CFG_DIR/cs16_env.cfg"
ENV_CFG_REL="cfg/cs16_env.cfg"
{
    echo "// ---- generated at boot by cs16-entrypoint; lives on tmpfs ----"
    echo "hostname \"$(clean "$CS16_HOSTNAME")\""
    echo "sv_lan $CS16_LAN"
    echo "mapcyclefile \"$MAPCYCLE_FILE\""
    echo "motdfile \"$MOTD_REL\""
    echo "mp_timelimit $CS16_TIMELIMIT"

    if [ -n "$CS16_DOWNLOADURL" ]; then
        echo "sv_downloadurl \"$(clean "$CS16_DOWNLOADURL")\""
    else
        # Empty means no fastdl. No URL, no outbound asset fetch by clients.
        echo "sv_downloadurl \"\""
    fi

    if [ -n "$CS16_RCON_PASSWORD" ]; then
        echo "rcon_password \"$(clean "$CS16_RCON_PASSWORD")\""
    fi
    # Unset rcon stays unset: no rcon_password line at all.

    if [ "$CS16_BOT_QUOTA" -gt 0 ]; then
        # fill: keep the server full up to maxplayers; autovacate: a bot
        # leaves the slot when a human joins, so players always get in.
        echo "yb_quota $CS16_BOT_QUOTA"
        echo "yb_quota_mode \"fill\""
        echo "yb_autovacate 1"
        echo "yb_join_after_player 0"
    else
        echo "yb_quota 0"
    fi
    # Bots never download graphs at runtime: the image carries them and the
    # stack has no runtime dependency on a third-party endpoint.
    echo "yb_graph_url \"\""

    # openstrike_stats: where to POST and which site this server is. The API
    # host is a compose name on the private network; the API refuses public
    # sources. Both are build-time cvar names, values from env only.
    echo "openstrike_stats_api \"web:8080\""
    echo "openstrike_stats_site \"$(clean "$CS16_SITE_CODE")\""
} > "$ENV_CFG"

# ---- generated boot config ------------------------------------------------
# server.cfg is the privacy baseline (baked, read-only). The env block lives
# in its own file so the per-map re-exec never repeats the baseline.
# maxplayers stays here: the engine rejects it once the server is running.
BOOT="$CFG_DIR/cs16_boot.cfg"
cp -f /opt/cs16/server.cfg "$BOOT"
{
    echo ""
    echo "// ---- generated at boot by cs16-entrypoint; lives on tmpfs ----"
    echo "maxplayers $CS16_MAXPLAYERS"
    echo "exec $ENV_CFG_REL"
    echo "servercfgfile \"$ENV_CFG_REL\""
    echo "mapchangecfgfile \"$ENV_CFG_REL\""
} >> "$BOOT"

echo "cs16-entrypoint: booting map=$CS16_STARTMAP cycle=$CS16_MAPCYCLE port=$CS16_PORT maxplayers=$CS16_MAXPLAYERS bots=$CS16_BOT_QUOTA"
echo "cs16-entrypoint: rcon ${CS16_RCON_PASSWORD:+ENABLED (tmpfs only)}${CS16_RCON_PASSWORD:-disabled}; config paths are build-time, not network input"

# The ReHLDS hlds_linux loader dlopen()s libsteam_api.so; with the local
# content fallback that file sits next to the engine, so put the game dir
# on the loader path. On a SteamCMD content tree the loader finds it in
# the same directory anyway.
export LD_LIBRARY_PATH="$CS16_HLDIR:${LD_LIBRARY_PATH:-}"

# -maxplayers is applied before map load; +exec reads the tmpfs config.
# CS16_ENGINE_ARGS is unquoted on purpose: it carries engine flags such as
# the YaPB dll selector on Xash.
# shellcheck disable=SC2086
exec "$CS16_ENGINE_BIN" \
    -game cstrike \
    -console \
    -port "$CS16_PORT" \
    +ip 0.0.0.0 \
    +maxplayers "$CS16_MAXPLAYERS" \
    $CS16_ENGINE_ARGS \
    +exec "cfg/cs16_boot.cfg" \
    +map "$CS16_STARTMAP"
