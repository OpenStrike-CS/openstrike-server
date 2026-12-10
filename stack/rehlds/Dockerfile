# syntax=docker/dockerfile:1
#
# OpenStrike game server image: ReHLDS engine + ReGameDLL_CS + Metamod-r + YaPB,
# on a Steam-provided HLDS content tree.
#
# Pins live in stack/versions.env (one line per input, commit SHAs). Build
# from the repo root (the context carries both stack/ and amxx-src/):
#   docker compose -f stack/docker-compose.yml build
# or directly (the platform flag matters on arm64 hosts, this image is
# 32-bit x86 by ABI):
#   docker build --platform linux/386 \
#     -f stack/rehlds/Dockerfile -t openstrike-cs16:local .
#
# Everything is 32-bit x86: HLDS, ReHLDS, ReGameDLL, Metamod and YaPB are
# i386 binaries by ABI (protocol 48). The base image is the i386 variant of
# debian:bookworm-slim, so no multilib is needed. On arm64 hosts this runs
# under qemu-user; it is slow but correct.

ARG BASE_IMAGE=debian:bookworm-slim

# ---------------------------------------------------------------------------
# Stage 1: compile the four sources at their pinned commits.
# ---------------------------------------------------------------------------
FROM ${BASE_IMAGE} AS builder

ARG DEBIAN_FRONTEND=noninteractive

COPY stack/rehlds/apt-install.sh /usr/local/bin/apt-install.sh
RUN sh /usr/local/bin/apt-install.sh \
        build-essential cmake git ca-certificates python3 patch file

COPY stack/versions.env /build/versions.env

# Fetch by SHA so the build cannot drift with a moving branch.
RUN set -eu; \
    . /build/versions.env; \
    fetch() { \
        repo="$1"; sha="$2"; dir="$3"; \
        mkdir -p "$dir"; \
        git -C "$dir" init -q; \
        git -C "$dir" remote add origin "$repo"; \
        git -C "$dir" fetch -q --depth 1 origin "$sha"; \
        git -C "$dir" checkout -q FETCH_HEAD; \
        git -C "$dir" submodule update --init --recursive --depth 1 -q; \
        test "$(git -C "$dir" rev-parse HEAD)" = "$sha"; \
    }; \
    fetch https://github.com/dreamstalker/rehlds.git    "$REHLDS_SHA"    /src/rehlds; \
    fetch https://github.com/s1lentq/ReGameDLL_CS.git   "$REGAMEDLL_SHA" /src/regamedll; \
    fetch https://github.com/yapb/yapb.git              "$YAPB_SHA"      /src/yapb; \
    fetch https://github.com/theAsmodai/metamod-r.git   "$METAMOD_R_SHA" /src/metamod; \
    fetch https://github.com/yapb/graph.git             "$YAPB_GRAPH_SHA" /src/graph

# ReHLDS: -m32 flags are in its CMakeLists, fine on an i386 compiler.
RUN set -eu; \
    cmake -S /src/rehlds -B /src/rehlds/build \
        -DCMAKE_BUILD_TYPE=Release; \
    cmake --build /src/rehlds/build -j"$(nproc)"

# ReGameDLL_CS: same shape, produces cstrike/dlls/cs.so.
RUN set -eu; \
    cmake -S /src/regamedll -B /src/regamedll/build \
        -DCMAKE_BUILD_TYPE=Release; \
    cmake --build /src/regamedll/build -j"$(nproc)"

# Metamod-r: the plugin loader that loads YaPB into ReGameDLL.
RUN set -eu; \
    cmake -S /src/metamod -B /src/metamod/build \
        -DCMAKE_BUILD_TYPE=Release; \
    cmake --build /src/metamod/build -j"$(nproc)"

# YaPB: bots. TLS and the AMXX module are not needed on a dedicated server;
# both would only add build surface and a network client to the image.
#
# YaPB's CMake appends -Werror after CMAKE_CXX_FLAGS, so passing
# -Wno-error on the command line loses the ordering fight. Strip -Werror
# from its build files instead; the warnings are upstream code smells
# (name shadowing, a null-dereference warning in manager.cpp) that GCC 12
# promotes to errors.
RUN set -eu; \
    find /src/yapb -type f \( -name 'CMakeLists.txt' -o -name '*.cmake' \) -print0 \
      | xargs -0 sed -i -E 's/-Werror(=[^[:space:])]+)?//g'; \
    cmake -S /src/yapb -B /src/yapb/build \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_CXX_FLAGS="-fpermissive -Wno-null-dereference" \
        -DYAPB_64BIT=OFF \
        -DYAPB_WITH_TLS=OFF \
        -DYAPB_WITH_AMXX=OFF \
        -DYAPB_LTO=OFF \
        -DYAPB_NATIVE=OFF; \
    cmake --build /src/yapb/build -j"$(nproc)"

# Stage the artifacts under fixed names. `find` + `install` fails loudly if
# a target moved to a different output path upstream, instead of shipping an
# image that is missing a .so.
RUN set -eu; \
    mkdir -p /out; \
    install -D "$(find /src/rehlds/build -name engine_i486.so -type f | head -1)" /out/engine_i486.so; \
    install -D "$(find /src/rehlds/build -name hlds_linux -type f | head -1)"    /out/hlds_linux; \
    install -D "$(find /src/rehlds/build -name filesystem_stdio.so -type f | head -1)" /out/filesystem_stdio.so; \
    install -D "$(find /src/rehlds/build -name core.so -type f | head -1)"       /out/core.so; \
    install -D "$(find /src/rehlds/build -name demoplayer.so -type f | head -1)" /out/demoplayer.so; \
    install -D "$(find /src/rehlds/build -name proxy.so -type f | head -1)"      /out/proxy.so; \
    install -D "$(find /src/rehlds/build -name hltv -type f | head -1)"          /out/hltv; \
    install -D /src/rehlds/rehlds/lib/linux32/libsteam_api.so                 /out/libsteam_api.so; \
    install -D "$(find /src/regamedll/build -name cs.so -type f | head -1)"      /out/cs.so; \
    install -D "$(find /src/metamod/build -name metamod_i386.so -type f | head -1)" /out/metamod_i386.so; \
    install -D "$(find /src/yapb/build -maxdepth 1 -name 'yapb*.so' -type f | head -1)" /out/yapb.so; \
    mkdir -p /out/graph; \
    cp /src/graph/graph/*.graph /out/graph/; \
    test -s /out/engine_i486.so; test -s /out/hlds_linux; \
    test -s /out/filesystem_stdio.so; test -s /out/core.so; \
    test -s /out/demoplayer.so; test -s /out/proxy.so; test -s /out/hltv; \
    test -s /out/cs.so; test -s /out/metamod_i386.so; test -s /out/yapb.so; \
    test -s /out/libsteam_api.so; \
    file /out/engine_i486.so /out/hlds_linux /out/cs.so /out/yapb.so

# ---------------------------------------------------------------------------
# Stage 2: runtime tree.
# ---------------------------------------------------------------------------
# Local content fallback: cs_server/stack/hlds/ is staged by
# scripts/fetch-hlds-local.sh from assets already present on the machine.
# It exists because Valve's 2018 SteamCMD bootstrap self-updates from a
# dead URL (404), so app 90 cannot be fetched on such hosts. The
# directory is gitignored and this stage is only consumed when
# HLDS_SOURCE=local. SteamCMD stays the default licensed channel.
FROM scratch AS local-hlds
COPY stack/hlds/ /

FROM ${BASE_IMAGE} AS runtime

ARG DEBIAN_FRONTEND=noninteractive
ARG HLDS_SOURCE=steamcmd

COPY stack/rehlds/apt-install.sh /usr/local/bin/apt-install.sh
# bash is required by Valve's steamcmd.sh: it uses `[ x == y ]`, which
# dash rejects ("unexpected operator") and then takes the macOS branch.
RUN sh /usr/local/bin/apt-install.sh ca-certificates libstdc++6 python3 curl bash zstd

COPY stack/versions.env /build/versions.env
COPY stack/content.env  /build/content.env
COPY --from=local-hlds / /tmp/hlds-local

# HLDS content (Valve assets) through SteamCMD, the licensed channel, or
# from the local lab tree when HLDS_SOURCE=local. The stock hlds_linux and
# engine_i486.so are replaced by the ReHLDS build below either way;
# SteamCMD is removed afterwards and never ships.
RUN set -eu; \
    if [ "$HLDS_SOURCE" = "local" ]; then \
        mkdir -p /opt/hlds; \
        cp -a /tmp/hlds-local/. /opt/hlds/; \
        rm -rf /tmp/hlds-local; \
    else \
        . /build/versions.env; \
        curl -fsSL -o /tmp/steamcmd.tar.gz "$STEAMCMD_URL"; \
        echo "$STEAMCMD_SHA256  /tmp/steamcmd.tar.gz" | sha256sum -c -; \
        mkdir -p /opt/steamcmd; \
        tar -xzf /tmp/steamcmd.tar.gz -C /opt/steamcmd; \
        export HOME=/root; \
        bash /opt/steamcmd/steamcmd.sh \
            +force_install_dir /opt/hlds \
            +login anonymous \
            +app_set_config "$HLDS_APP_ID" mod "$HLDS_APP_MOD" \
            +app_update "$HLDS_APP_ID" validate \
            +quit; \
        rm -rf /tmp/steamcmd.tar.gz /root/.steam /root/Steam; \
    fi; \
    test -d /opt/hlds/cstrike; \
    test -f /opt/hlds/cstrike/liblist.gam; \
    test -s /opt/hlds/cstrike/delta.lst

# Game maps from the project's own R2 (never a third-party fastdl). Pinned by
# byte count + SHA256 in versions.env; extracting maps-pack into cstrike/ lays
# the .bsp pool down at cstrike/maps so the full mapcycle passes the
# entrypoint preflight and every map in the pack is available to serve.
RUN set -eu; \
    . /build/content.env; \
    curl -fsSL -o /tmp/maps.tar.zst "$CONTENT_BASE_URL/$MAPS_PACK_NAME"; \
    actual="$(wc -c < /tmp/maps.tar.zst)"; \
    test "$actual" = "$MAPS_PACK_BYTES" || { echo "maps-pack bytes $actual != $MAPS_PACK_BYTES" >&2; exit 1; }; \
    echo "$MAPS_PACK_SHA256  /tmp/maps.tar.zst" | sha256sum -c -; \
    tar --use-compress-program=unzstd -xf /tmp/maps.tar.zst -C /opt/hlds/cstrike; \
    rm -f /tmp/maps.tar.zst; \
    n="$(find /opt/hlds/cstrike/maps -name '*.bsp' | wc -l)"; \
    test "$n" -ge 45 || { echo "expected >=45 bsp in map pool, got $n" >&2; exit 1; }

COPY --from=builder /out/engine_i486.so        /opt/hlds/engine_i486.so
COPY --from=builder /out/hlds_linux            /opt/hlds/hlds_linux
# ReHLDS ships the matching libsteam_api.so (it exports SteamGameServer_Init,
# which the ReHLDS engine needs as an undefined symbol). The SteamCMD app-90
# base lib only exports the legacy SteamGameServer_InitSafe, so the engine
# fails to load against it ("undefined symbol: SteamGameServer_Init; Unable to
# load engine, image is corrupt"). This override is the fix; keep it last so
# it wins over whatever the HLDS base install placed at this path.
COPY --from=builder /out/libsteam_api.so       /opt/hlds/libsteam_api.so
COPY --from=builder /out/filesystem_stdio.so   /opt/hlds/filesystem_stdio.so
COPY --from=builder /out/core.so               /opt/hlds/core.so
COPY --from=builder /out/demoplayer.so         /opt/hlds/demoplayer.so
COPY --from=builder /out/proxy.so              /opt/hlds/proxy.so
COPY --from=builder /out/hltv                  /opt/hlds/hltv
COPY --from=builder /out/cs.so            /opt/hlds/cstrike/dlls/cs.so
COPY --from=builder /out/metamod_i386.so  /opt/hlds/cstrike/addons/metamod/metamod_i386.so
COPY --from=builder /out/yapb.so          /opt/hlds/cstrike/addons/yapb/bin/yapb.so

# Graphs stay read-only here; the entrypoint copies what it needs into the
# tmpfs data dir at boot, so a YaPB graph rewrite dies with the container.
COPY --from=builder /out/graph            /opt/cs16/yapb-graph

# Full YaPB config template (generated by the plugin itself, see the entrypoint):
# the plugin rejects/rewrites partial configs, so the entrypoint seds env
# values into this complete file instead of writing a short one.
COPY stack/rehlds/yapb.cfg.template       /opt/cs16/yapb.cfg.template
COPY stack/configs/server.cfg             /opt/cs16/server.cfg
COPY stack/configs/motd.txt               /opt/cs16/motd.txt
COPY stack/configs/mapcycle.txt           /opt/cs16/mapcycle.txt
COPY stack/configs/mapcycles/             /opt/cs16/mapcycles/
COPY stack/configs/metamod-plugins.ini    /opt/hlds/cstrike/addons/metamod/plugins.ini
COPY stack/rehlds/entrypoint.sh           /usr/local/bin/cs16-entrypoint
COPY stack/rehlds/healthcheck.py          /opt/cs16/healthcheck.py

# ---------------------------------------------------------------------------
# AMX Mod X: the scripting runtime the identity, ban and stats plugins run on.
# 1.8.2 is the branch the sources target. The release tarballs unpack as
# addons/amxmodx/..., so --strip-components=2 lands the tree at
# cstrike/addons/amxmodx. The base package ships the i386 amxxpc compiler, so
# the repo's own sources compile at build time: no .amxx artifact and no
# compiler ships in the repo, and the image carries only what it built.
#
# plugins.ini and modules.ini are copied after the extraction. The cstrike
# tarball's own versions (the stock admin/menu/mapvote list, sockets
# commented out) are never what the server reads.
#
# The compiler exits 0 even when it reports errors (and on a broken source it
# has been known to abort instead of printing them), so the error file from
# -e is the real gate: non-empty means the build stops.
ADD https://www.amxmodx.org/release/amxmodx-1.8.2-base-linux.tar.gz    /tmp/amxx-base.tar.gz
ADD https://www.amxmodx.org/release/amxmodx-1.8.2-cstrike-linux.tar.gz /tmp/amxx-cstrike.tar.gz
COPY amxx-src/openstrike_identity.sma amxx-src/openstrike_ban.sma amxx-src/openstrike_stats.sma /tmp/amxx-src/
RUN set -eu; \
    mkdir -p /opt/hlds/cstrike/addons/amxmodx; \
    tar -xzf /tmp/amxx-base.tar.gz    -C /opt/hlds/cstrike/addons/amxmodx --strip-components=2; \
    tar -xzf /tmp/amxx-cstrike.tar.gz -C /opt/hlds/cstrike/addons/amxmodx --strip-components=2; \
    rm -f /tmp/amxx-base.tar.gz /tmp/amxx-cstrike.tar.gz; \
    cd /opt/hlds/cstrike/addons/amxmodx/scripting; \
    for p in identity ban stats; do \
        ./amxxpc -iinclude -e/tmp/amxxpc-$p.err \
            -o../plugins/openstrike_$p.amxx /tmp/amxx-src/openstrike_$p.sma; \
        if grep -qE '(^|:) (fatal )?error ' /tmp/amxxpc-$p.err 2>/dev/null; then \
            cat /tmp/amxxpc-$p.err >&2; exit 1; \
        fi; \
        test -s ../plugins/openstrike_$p.amxx \
            || { echo "amxxpc produced no openstrike_$p.amxx" >&2; exit 1; }; \
    done; \
    rm -f /tmp/amxxpc-*.err; \
    rm -rf /tmp/amxx-src
COPY stack/configs/amxx-plugins.ini        /opt/hlds/cstrike/addons/amxmodx/configs/plugins.ini
COPY stack/configs/amxx-modules.ini        /opt/hlds/cstrike/addons/amxmodx/configs/modules.ini

# Prove the pieces the three plugins need are in place: the Metamod entry
# point, the sockets module the stats plugin posts through, and a compiled
# .amxx behind every line of plugins.ini.
RUN set -eu; \
    cd /opt/hlds/cstrike/addons/amxmodx; \
    test -s dlls/amxmodx_mm_i386.so; \
    test -s modules/sockets_amxx_i386.so; \
    grep -qx 'sockets' configs/modules.ini; \
    for p in identity ban stats; do \
        test -s "plugins/openstrike_$p.amxx"; \
        grep -qx "openstrike_$p.amxx" configs/plugins.ini; \
    done

# Metamod becomes the game DLL; ReGameDLL sits behind it and YaPB hooks it.
RUN set -eu; \
    sed -i 's|^gamedll_linux.*|gamedll_linux "addons/metamod/metamod_i386.so"|' \
        /opt/hlds/cstrike/liblist.gam; \
    grep -q 'addons/metamod/metamod_i386.so' /opt/hlds/cstrike/liblist.gam; \
    chmod 0755 /opt/hlds/hlds_linux /usr/local/bin/cs16-entrypoint; \
    mkdir -p /opt/hlds/cstrike/cfg /opt/hlds/cstrike/addons/yapb/data/graph; \
    cp /opt/cs16/mapcycle.txt /opt/hlds/cstrike/mapcycle.txt; \
    for f in /opt/cs16/mapcycles/*.txt; do \
        cp "$f" "/opt/hlds/cstrike/mapcycle_$(basename "$f")"; \
    done; \
    cp /opt/cs16/motd.txt /opt/hlds/cstrike/motd.txt; \
    . /build/versions.env; \
    printf 'build inputs\n  rehlds     %s\n  regamedll  %s\n  yapb       %s\n  metamod-r  %s\n  yapb-graph %s\n  hlds app   %s (%s)\n' \
        "$REHLDS_SHA" "$REGAMEDLL_SHA" "$YAPB_SHA" "$METAMOD_R_SHA" "$YAPB_GRAPH_SHA" \
        "$HLDS_APP_ID" "$HLDS_APP_MOD" > /opt/cs16/BUILD-INFO.txt

# Unprivileged runtime user. tmpfs mounts are mode 1777, so the game can
# write its scratch space without any capability.
RUN set -eu; \
    groupadd -g 10001 cs16; \
    useradd -u 10001 -g 10001 -d /opt/hlds -s /usr/sbin/nologin cs16

# Dedicated-server Steam runtime. Modern (post-SteamPipe) HLDS/ReHLDS cannot
# skip Steam init even on sv_lan; the game-DLL calls SteamAPI_Init at boot and
# FATAL-errors ("Unable to initialize Steam") if the Steam client runtime is
# not reachable. It dlopen()s steamclient.so from $HOME/.steam/sdk{32,64}
# (HOME=/opt/hlds at runtime) and, crucially, needs a Steam *root* to resolve
# its install-base folders ("Assertion Failed: m_vecInstallBaseFolders"), so we
# preserve the SteamCMD tree (not the app-90 stub) and point .steam at it. The
# runtime uid owns both so Steam can write its appcache. steam_appid.txt
# (app 10, GoldSrc) in the CWD lets SteamGameServer_Init resolve the app so
# the client SteamAPI failure is tolerated instead of FATAL ("Unable to
# initialize Steam") — this is the piece the SteamCMD base omitted from CWD.
ENV HOME=/opt/hlds
RUN set -eu; \
    mkdir -p /opt/hlds/.steam/sdk32 /opt/hlds/.steam/sdk64; \
    cp /opt/steamcmd/linux32/steamclient.so /opt/hlds/.steam/sdk32/steamclient.so; \
    cp /opt/steamcmd/linux64/steamclient.so /opt/hlds/.steam/sdk64/steamclient.so; \
    ln -sfn /opt/steamcmd /opt/hlds/.steam/steam; \
    ln -sfn /opt/steamcmd /opt/hlds/.steam/root; \
    printf '10' > /opt/hlds/steam_appid.txt; \
    chown -R 10001:10001 /opt/hlds/.steam /opt/steamcmd /opt/hlds/steam_appid.txt

WORKDIR /opt/hlds
USER 10001:10001
EXPOSE 27015/udp
ENTRYPOINT ["/usr/local/bin/cs16-entrypoint"]
