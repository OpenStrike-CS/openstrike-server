# OpenStrike local stack (M1)

Compose stack for the OpenStrike game server: ReHLDS + ReGameDLL_CS + Metamod-r
+ YaPB on Steam-provided HLDS content, with the privacy dispositions of
`add-openstrike-privacy` baked in from the first boot. One parameterized
service; the fleet (M4) and the public deploy (M7) override env instead of
editing files.

```
cs_server/stack/
├── docker-compose.yml        rehlds (default) + xashds (profile)
├── versions.env              every pinned commit, one line each
├── a2s_probe.py              A2S_INFO / A2S_PLAYER client used by e2e and audit
├── e2e.sh                    boot, probe, assert, tear down
├── configs/
│   ├── server.cfg            privacy baseline, commented per line
│   ├── mapcycle.txt          classic cycle (default)
│   ├── mapcycles/            competitive.txt, mix.txt (fleet)
│   ├── metamod-plugins.ini   loads YaPB and AMX Mod X, nothing else
│   ├── amxx-plugins.ini      the three OpenStrike plugins, baked
│   ├── amxx-modules.ini      sockets only (the stats delivery channel)
│   └── motd.txt              neutral fallback
├── rehlds/
│   ├── Dockerfile            multi-stage, pinned sources by SHA
│   ├── entrypoint.sh         renders env into tmpfs cfg, then execs
│   ├── healthcheck.py        A2S_INFO liveness
│   └── apt-install.sh        apt wrapper with signature fallback (see below)
└── xashds/Dockerfile         optional alternative engine, [TODO] unbuilt

amxx-src/                     the three plugins, compiled at image build time
```

The image build context is the repo root, not `stack/`: the Dockerfile needs
both the stack files and `amxx-src/`.

## Build status: blocked on this machine (2026-12-07)

The image could not be built here, for two independent environment reasons.
Nothing about the Dockerfile was disproven; the build never reached the
compiler.

1. **The colima VM disk is full.** `docker run --rm debian:bookworm-slim
   df -h /` prints `59G 58G 0 100%`. Any apt install fails with
   `E: You don't have enough free space in /var/cache/apt/archives/.`
   `docker system df` reports 59.53GB of images, 26.95GB of it reclaimable.
   Freeing that requires removing images this session did not create, which
   is an operator decision, so it was not touched.
2. **No buildx, so cross-platform builds are impossible.** The image is
   `linux/386` (HLDS ABI). `docker build --platform linux/386` with the
   legacy builder resolves the amd64 base and then dies at the first COPY:
   `image ... was found but does not provide the specified platform
   (linux/386)`. `DOCKER_BUILDKIT=1` answers `BuildKit is enabled but the
   buildx component is missing or broken`. Fix: install the buildx plugin
   or build on an amd64 host, where the platform is free.

Exact session transcript (trimmed):

```
$ docker build --platform linux/386 -f stack/rehlds/Dockerfile \
    -t openstrike-cs16:local .
Step 1/37 : ARG BASE_IMAGE=debian:bookworm-slim
Step 2/37 : FROM ${BASE_IMAGE} AS builder
 ---> e67eeead736f
Step 4/37 : COPY rehlds/apt-install.sh /usr/local/bin/apt-install.sh
failed to get destination image "sha256:8f8e38df...": image ... does not
provide the specified platform (linux/386)

$ DOCKER_BUILDKIT=1 docker build ...
ERROR: BuildKit is enabled but the buildx component is missing or broken.
```

What was verified instead: `docker compose config` renders (exit 0), the
audit script passes all static checks (17/17), every shell and Python file
parses, and the A2S assertions in `e2e.sh` were exercised against a
synthetic A2S server (see `docs/learnings/015-local-stack.md`).

To build once the disk and buildx problems are gone:

```bash
# option A: buildx installed (context: repo root)
docker build --platform linux/386 -f stack/rehlds/Dockerfile \
  -t openstrike-cs16:local .

# option B: compose (passes the service platform through)
docker compose -f cs_server/stack/docker-compose.yml build
```

Expect a slow first build on arm64: four 32-bit C++ projects and SteamCMD
under qemu-user. Everything is pinned by SHA except Steam's HLDS app 90.

## Run

```bash
# defaults: 127.0.0.1:27015/udp, hostname "Counter-Strike 1.6 Server", de_dust2
docker compose -f cs_server/stack/docker-compose.yml up -d
docker compose -f cs_server/stack/docker-compose.yml down

# one-shot test: boots with a unique hostname, asserts A2S, tears down
CS16_E2E_BUILD=1 cs_server/stack/e2e.sh
```

Each env var exists so the fleet and the deploy can compose on top without
forking the files:

| Variable | Default | Effect |
|---|---|---|
| `CS16_PORT` | `27015` | published UDP port, same port inside |
| `CS16_BIND_IP` | `127.0.0.1` | publish address, localhost-only until M7 |
| `CS16_HOSTNAME` | `Counter-Strike 1.6 Server` | A2S hostname, rendered at boot |
| `CS16_MOTD` | `Welcome.` | MOTD text, rendered into tmpfs at boot |
| `CS16_STARTMAP` | `de_dust2` | first map |
| `CS16_MAPCYCLE` | `classic` | `classic` (mapcycle.txt), `competitive`, `mix` |
| `CS16_MAXPLAYERS` | `16` | slots |
| `CS16_BOT_QUOTA` | `0` | YaPB quota, `fill` mode when > 0 |
| `CS16_LAN` | `0` | `sv_lan` value |
| `CS16_DOWNLOADURL` | empty | fastdl URL, empty means none |
| `CS16_RCON_PASSWORD` | empty | empty leaves rcon disabled |
| `CS16_LOG_DRIVER` | `none` | debug escape hatch only |
| `CS16_IMAGE` | `openstrike-cs16:local` | image tag |
| `CS16_BASE_IMAGE` | `debian:bookworm-slim` | base image (i386 variant) |

E2E knobs: `CS16_E2E_PORT` (default 27815, keeps clear of a real server on
27015), `CS16_E2E_BUILD=1`, `CS16_E2E_WAIT` (seconds),
`CS16_E2E_STRICT_MS1=1` (turns the A2S_PLAYER SKIP into a FAIL),
`CS16_E2E_EXTERNAL=1` (probe an already-running server, touch no docker).

## Ported hardening (Valve case 3, HackerOne #590279)

The disclosed case: `CServerRemoteAccess::SetValue` writes
`FS_Open(mapcyclefile.string, "wt")` with no canonicalization, so anything
that can set a cvar remotely (rcon, or the `GameServerData001` interface)
gets arbitrary write, and `listmaps` turns it into arbitrary read. The
pinned ReHLDS at `83059360` has the same code, verbatim:
`rehlds/engine/sv_remoteaccess.cpp:292` and
`EXPOSE_SINGLE_INTERFACE_GLOBALVAR(..., "GameServerData001", ...)` at line
340. What this stack does about it:

| Case item | Where | State |
|---|---|---|
| 1. config paths fixed at build/boot, never from the network | `entrypoint.sh` chooses `mapcyclefile` from a closed set (`classic`/`competitive`/`mix`), rejects `..`, absolute paths and symlinks, and resolves the result back into `cstrike/`. `sv_downloadurl` accepts only `http(s)://` with a restricted charset. AMXX config paths and `plugins.ini` are baked read-only. | `[VERIFIED]` guard tests in `audit.sh` (6 rejection cases) |
| 2. read-only rootfs, tmpfs for writable dirs, no writable config mounts | compose `read_only: true` plus nine tmpfs mounts; `addons/amxmodx/configs` is deliberately *not* mounted. A write path found later lands in memory and dies with the container. | `[VERIFIED]` compose render + audit |
| 3. rcon explicitly disabled, proven | no `rcon_password` line anywhere; the entrypoint only writes one when the operator sets `CS16_RCON_PASSWORD`. ReHLDS `SV_Rcon_Validate` returns `RCON_RESULT_NOSETPASSWORD` when the cvar is empty, before the challenge check, and the redirect answers "Bad rcon_password. No password set for this server." That reply is the proof target. | probe implemented; `[TODO]` run against a live build |
| 4. remote-control surface enumerated | ReHLDS exports `GameServerData001` (`sv_remoteaccess.cpp:340`) as an in-process dlopen interface, not a socket. The engine opens UDP for the game and the Steam auth path; there is no TCP listener in `net_ws.cpp` / `sv_steam3.cpp`. Compose publishes UDP only. | `[INFERRED]` from the pinned source; `e2e.sh` inventories `/proc/net/{udp,tcp}` inside the container and fails the run loud on an unexpected port |
| 5. E2E probes | (a) traversal: with `CS16_E2E_RCON_PASSWORD` set in a lab run, the suite sends `mapcyclefile ../../../../etc/passwd` then `listmaps` and fails if `/etc/passwd` content comes back; without a password it SKIPs with the reason (the primitive has no remote entry point when rcon is off). (b) rcon refusal: the suite sends a canary command and fails if the canary is echoed. | probe implemented; `[TODO]` run against a live build |

Reproduce the rcon proof by hand on a running stack:

```bash
python3 cs_server/stack/a2s_probe.py rcon 127.0.0.1 27015 \
  --password wrong --command "echo should-not-run"
# expected: {"reply": "Bad rcon_password.\nNo password set for this server.\n", "refused": true}
```

## Privacy shape

- All writable game state is tmpfs: `cstrike/logs`, `cstrike/cfg`,
  `cstrike/demos`, AMXX `logs`/`data`, YaPB `data`, `hltv`, `valve/logs`,
  `/tmp`. Restart is amnesia. Config directories are *not* writable:
  `addons/amxmodx/configs` stays on the read-only image on purpose.
- Root filesystem is read-only; there are no host bind mounts. Graphs are
  baked read-only and copied into tmpfs at boot, so a bot cannot rewrite
  them in place.
- Container logging driver is `none`. Debugging a boot failure means
  `CS16_LOG_DRIVER=json-file` for that run, documented as a temporary
  deviation.
- `log off`, `mp_logmessages 0`, `sv_logbans 0`, `logaddress_delall`, no
  rcon password, `sv_allowupload 0`, voice on and never recorded. Each line
  in `configs/server.cfg` says which writer it turns off.
- Every identity string comes from env. No brand, domain or map name is
  hardcoded in the image.

The writer inventory, the dispositions and the open risks are in
`cs_server/privacy/us/audit.md`; `audit.sh` re-checks them.

## The xashds alternative

`xashds` is a second service behind the compose profile `xashds`, same port
space, same privacy mounts, same entrypoint with a different engine and
dll selector. It is not built or run in this pass; `xashds/Dockerfile` is
pinned and marked `[TODO]`. To try it (after freeing disk and buildx):

```bash
CS16_PORT=27016 docker compose -f cs_server/stack/docker-compose.yml \
  --profile xashds up -d --build xashds
```

Reason for the separate port: a plain `up` always starts `rehlds`, so the
alternative needs a free host port or a stopped rehlds.

## apt on this machine

Debian's archive signature check fails inside this Docker VM for every
suite ("At least one invalid signature was encountered"), while `gpgv`
verifies the same InRelease byte for byte. `rehlds/apt-install.sh` tries
plain apt first, and only if that fails it rewrites the sources as
`[trusted=yes]`, installs, and then verifies the archive signatures itself
(each suite's InRelease must gpgv-verify, and its payload must byte-match
the Release apt used). On a normal host the fallback never runs. This is
why the Dockerfile calls the wrapper instead of `apt-get` directly.

## HLDS content source: SteamCMD vs local lab tree

The default is SteamCMD (`CS16_HLDS_SOURCE=steamcmd`, build arg
`HLDS_SOURCE=steamcmd`), the licensed channel for app 90.

On hosts where Valve's tarball still ships the 2018 bootstrap, SteamCMD
self-updates from `client-download.steampowered.com/client/steam_cmd_linux`
which now returns 404, so `+app_update 90` cannot run. The symptom is a
silent exit 1 with an empty `steamcmd` log. The workaround for the local
lab is a content tree staged from assets already downloaded on the
machine:

```bash
scripts/fetch-hlds-local.sh --force       # -> cs_server/stack/hlds/ (gitignored)
docker buildx build --platform linux/386 \
  --build-arg HLDS_SOURCE=local -f stack/rehlds/Dockerfile \
  -t openstrike-cs16:local .
```

The local tree carries Valve assets and is local-only; it is not
redistributed. The deploy path (M7) must use SteamCMD on a host where the
bootstrap works, or pin a content bundle fetched through the licensed
channel.

## Known gaps

- The build and the boot are unverified here (see "Build status"). The
  local content mode exists because SteamCMD's 2018 bootstrap is dead on
  this host; it does not replace the licensed path.
- `A2S_PLAYER` still leaks live nicks: MS1 filter not implemented. `e2e.sh`
  reports it as a loud SKIP.
- AMXX 1.8.2 is installed and the three `amxx-src/` plugins are compiled at
  image build time; whether they load at boot is post-deploy evidence
  (`addons/amxmodx/logs/`), not verified here. `addons/amxmodx/data` is a
  tmpfs mount, so the stock `data/lang` files from the tarball are hidden at
  runtime; the plugins do not use them, but AMXX logs a lang warning.
- `motdfile` and `mapcyclefile` resolution through `cfg/` is `[INFERRED]`
  from ReHLDS' `FS_OpenPathID` search paths and needs one live boot to
  confirm.
