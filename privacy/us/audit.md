# Writer audit: OpenStrike local stack (task 2.1, restricted to what exists today)

Change: `add-openstrike-privacy` (task 2.1), implementing the M1 amendment of
`add-local-cs-server`.
Scope: the compose stack in `cs_server/stack/` and nothing else. AMXX, the
Go proxy, Caddy and fastdl do not exist yet; their rows are marked deferred
so whoever adds them finds a slot in the table instead of inventing one.

Evidence tags: `[VERIFIED]` checked on this machine, `[PACK]` from the
pinned source or image config, `[INFERRED]` reasoned from code without a
live measurement, `[TODO]` not measured.

## How to re-run

```bash
cs_server/privacy/us/audit.sh --static   # compose + config, no containers
cs_server/privacy/us/audit.sh            # plus the running container
```

Exit 0 means every writer below is off, on tmpfs, or absent. Exit 1 means
one came back. The script reads `docker compose config --format json`, so a
compose edit that drops a tmpfs mount or flips the log driver fails before
anything boots.

## The table

| # | Writer | What it would write | Disposition | Where enforced | Evidence |
|---|---|---|---|---|---|
| 1 | HLDS engine log (`log on`) | `cstrike/logs/L*.log`: chat, kills, connect lines with IPs and nicks | **off**, plus tmpfs for safety | `server.cfg`: `log off`, `sv_logbans 0`, `sv_logecho 0`; compose tmpfs on `cstrike/logs` | `[PACK]` config + audit static check |
| 2 | Per-message logging (`mp_logmessages`) | chat and join lines into the engine log | **off** | `server.cfg`: `mp_logmessages 0` | `[PACK]` |
| 3 | `logaddress` remote sink | every log line to a remote collector | **none** | no `logaddress_add` in any config or the entrypoint; audit greps for one. ReHLDS has `logaddress`, `logaddress_add`, `logaddress_del` and no "delall" | `[VERIFIED]` source at pinned commit + audit |
| 4 | ReGameDLL direct writes | `regamedll.log` (append, `UTIL_Log`) and `regamedll_error.txt` (fatal error), both `fopen` relative to cwd `/opt/hlds` | **none**: the rootfs is read-only, both `fopen` calls fail | `read_only: true`; no tmpfs and no volume at `/opt/hlds` | `[VERIFIED]` source `regamedll/dlls/util.cpp:695,1798`; the write outcome is `[INFERRED]` until a live boot |
| 5 | Server demo autorecord | `.dem` files under `cstrike/` | **off** (no autorecord in GoldSrc) + tmpfs on `demos/` | no `record` in any config; `cstrike/demos` tmpfs | `[PACK]` |
| 6 | AMXX log dir | `addons/amxmodx/logs/*.log` (plugins, admin, chat) | **tmpfs** (module not installed yet) | compose tmpfs on `addons/amxmodx/logs` and `data`; `configs` stays read-only | `[PACK]` compose |
| 7 | YaPB graph analysis | rewrites `addons/yapb/data/graph/*.graph` when `yb_graph_analyze_auto_start` is on | **tmpfs** + auto-analyze not enabled | compose tmpfs on `addons/yapb/data`; entrypoint copies baked graphs in and sets `yb_graph_url ""` | `[PACK]` |
| 8 | YaPB runtime graph download | HTTPS fetch of a missing graph (`yb_graph_url`) | **none** | entrypoint writes `yb_graph_url ""` | `[PACK]` |
| 9 | Docker json-file log driver | container stdout/stderr: startup banner, map loads, plugin output | **none** | compose `logging.driver: none` (override only with `CS16_LOG_DRIVER` for a debug run) | `[VERIFIED]` compose render + audit static check; runtime check in `e2e.sh` |
| 10 | Host bind mounts | any file the container could put on the host | **none** | compose has no `volumes:` for state; audit fails on a bind | `[VERIFIED]` compose render |
| 11 | Steam / HLDS scratch | caches, `steam_appid`, temp files | **tmpfs** on `/tmp` | compose tmpfs | `[PACK]` |
| 12 | HLTV / proxy scratch | `.dem`, temp buffers | **tmpfs** on `hltv/` | compose tmpfs | `[PACK]` |
| 13 | Stock ban files (`writeid`, `writeip`) | `cstrike/banned.cfg`, `banned.ip` | **none**: no script calls them; M3's banlist is RAM-only | no `writeid`/`writeip` in configs | `[PACK]` |
| 14 | MOTD | static text file | **read-only config**, rendered from env into tmpfs | `configs/motd.txt` fallback; entrypoint writes `cfg/motd.txt` | `[PACK]` |
| 15 | Covering root filesystem | anything else the engine tries to write | **read-only** (`read_only: true`) | compose; tmpfs covers the paths above | `[VERIFIED]` compose render + audit |
| 15a | `mapcyclefile` write path (`CServerRemoteAccess::SetValue` -> `FS_Open(..., "wt")`) | rewrites any file the engine can open for write | **fixed path set at boot**, network value refused; write lands on read-only rootfs | entrypoint picks from `classic`/`competitive`/`mix` only, rejects `..`, absolute paths and symlinks, resolves the result back into `cstrike/`; audit runs 6 rejection cases | `[VERIFIED]` guard tests in `audit.sh`; source at `rehlds/engine/sv_remoteaccess.cpp:292` (pinned `83059360`) |
| 15b | `GameServerData001` remote-control interface | any `SetValue`/`ExecCommand`, including the write above | **in-process only**, not a socket; nothing on the network reaches it | ReHLDS exports it via `EXPOSE_SINGLE_INTERFACE_GLOBALVAR` (`sv_remoteaccess.cpp:340`); compose publishes UDP only; `e2e.sh` inventories `/proc/net` inside the container | `[INFERRED]` from source; listener inventory `[TODO]` live |
| 15c | rcon | arbitrary command execution, including the write above | **off**: no password set, so `SV_Rcon_Validate` returns `RCON_RESULT_NOSETPASSWORD` before the challenge | `server.cfg` has no `rcon_password`; entrypoint writes one only from `CS16_RCON_PASSWORD`; `e2e.sh` sends a canary command and fails if it is echoed | `[PACK]` config + source; probe `[TODO]` live |
| 16 | Go proxy (M5), Caddy access logs (M7), fastdl request logs (M5) | HTTP request lines with IPs and paths | deferred to those changes | not in this stack | `[TODO]` by design |
| 17 | Client-side engine log (`-condebug`) | local console log on the player's machine | out of scope (their machine, MS11) | documented in the client audit, not here | `[TODO]` M5/M6 docs |

## Residual risk (documented, not hidden)

### MS1: A2S_PLAYER still answers with live nicks

`[INFERRED from ReHLDS source, build not run]` ReHLDS builds the player-list
reply in `SVC_PlayerInfo` (`rehlds/engine/sv_main.cpp` at the pinned
commit), and no cvar gates it. `sv_enableoldqueries 0` only forces the
challenge handshake; a scanner that completes the challenge gets the
roster. YaPB additionally rewrites the same reply (its `SendTo` hook edits
connection times in the `D` packet), which confirms the packet is answered
in normal operation.

What the stack does today: nothing that would break the query. What
`e2e.sh` does about it: sends the challenge and the player query, and if
names come back it prints a loud SKIP with this paragraph summarized, and
records the count. `CS16_E2E_STRICT_MS1=1` turns that SKIP into a FAIL so
the fix can be gated. The fix itself (a small Metamod/rHLDS hookchain
filter that drops `A2S_PLAYER`, or a UDP sidecar that refuses `U` packets)
is not in this change. Until then the contract line "the server keeps no
nicks" is true for storage and false for the live roster: a port scan can
read who is playing right now, plus bot names.

### Case 3 (HackerOne #590279): mapcyclefile write primitive

The pinned ReHLDS has the disclosed code path unchanged. Three
independent layers keep it out of reach: the only remote entry point is
rcon (disabled, and proven by probe) or the in-process
`GameServerData001` interface (never a socket); the value is chosen by the
entrypoint from a closed set and refused if it could escape `cstrike/`;
and the root filesystem is read-only, so even a successful `FS_Open(...,
"wt")` fails and ReHLDS falls back to `_temp_mapcycle.txt` in the same
read-only tree. The residual case is a future change that mounts a config
directory writable; `audit.sh` fails on that.

### MS5: admin brute force is invisible

`[VERIFIED]` `rcon_password` is never set by this stack: `server.cfg`
documents the absence and the entrypoint only writes the line when the
operator sets `CS16_RCON_PASSWORD`. With no password the engine answers
"no password set for this server", so there is nothing to brute force.
The moment an operator sets one, the invisibility problem from the review
returns (no logs, no rate limit). The RAM-side rate limit belongs to the
admin plugin (W18), not to this stack.

### MS7: connect churn and bot fill

`[PACK]` Today the stack runs a fixed `yb_quota` with `yb_quota_mode fill`.
There is no join-rate limit in RAM yet, so a scripted join/leave loop makes
YaPB add and kick bots repeatedly. The mitigation is specified for M4
(`add-openstrike-fleet`); this stack only exposed the knob.

## What the audit cannot see yet

- Nothing proves the engine refrains from writing at runtime until the
  image builds and `audit.sh` runs against a live container. The static
  half passes; the runtime half is `[TODO]` because the image could not be
  built on this machine (see `../stack/README.md`, "Build status").
- The amnesia canary suite (`tests/e2e/suites/amnesia.sh`) belongs to
  `add-openstrike-privacy` and needs a running stack plus a client. It greps
  for canary nicks and chat after a session; that is the test that turns
  this table into a measurement rather than a config claim.
