# OpenStrike compound ban (M3)

`openstrike_ban.sma` is the only moderation state the OpenStrike server keeps, and it
is the single explicit exception to the amnesia contract in `docs/PLAN.md`.
It lives in RAM. A restart erases it. That is the trade, stated here once and
not hidden in a config comment.

## What it stores

One entry is `{token, ip, fp_hash, expires_at}`. Nothing else:

- no reason, no admin name, no timestamp of the ban decision, no history
- no file, no nvault, no `log_to_file`, no `log_amx`, no console log line
- no persistent ban, no reputation, no velocity counter

A player is refused when **any** live entry matches **any** of three signals:

| Signal | Source | Rotation cost |
|---|---|---|
| token | `setinfo openstrike_id "<32 hex>"` (M2), validated and lowercased | delete one local file |
| IP | AMXX `get_user_ip`, port stripped | VPN, mobile data, CGNAT restart |
| fp | 31-bit FNV-1a over selected userinfo fields | change build or cvars |

TTL is 24 hours from insertion. Expiry is lazy: every path that reads the
table (`client_putinserver`, `amx_banlist`, `amx_unban`) drops expired
entries before using it. There is no sweeper task and no timer.

The table is bounded at 64 entries. When it is full the soonest-expiring
entry is evicted before the new one is stored, so a ban flood cannot grow
memory.

## Fingerprint

The fingerprint is passive. It hashes only what the protocol already
carries at connect: a `cl_build` userinfo value when the client sends one,
then these fields in order, only when non-empty:

```
cl_bob cl_bobcycle cl_bobup cl_dlmax cl_fov cl_righthand cl_minmodels
cl_crosshair_size cl_crosshair_color cl_crosshair_translucent
m_filter m_pitch m_yaw m_side sensitivity fps_max hud_fastswitch
hud_saytext_time
```

Canonical form: `key=value;` in that order. Hash: FNV-1a 32-bit with the
`0x811C9DC5` basis, truncated to 31 bits after every multiply. The identity
layer (`scripts/openstrike-identity.sh`, learning 016) uses the same 31-bit
convention, and the low 31 bits are identical whether the cell is 32 or 64
bits wide. No AMXX hashing native is required.

Two guards:

1. **No signal, no fingerprint.** A client that sends none of the fields
   hashes to `0` and never contributes a match. This avoids treating a
   common empty value as a shared identity.
2. **Stock-install exclusion.** The hash of a pristine install (`STOCK_FP`)
   is never stored and never matched, so two default clients cannot
   cross-ban each other. `STOCK_FP` is a compile-time constant. It is `0`
   today, meaning the exclusion is inactive, and the plugin prints a boot
   warning saying so. Capture the constant with `amx_banfp` (below) on a
   pristine client and set it.

`openstrike_ban_fp 0` disables fingerprint matching at runtime. Token and IP
keep working. This is the documented fallback if the fingerprint proves
noisy in the field.

Two customized clients with identical settings still share one hash. That
collateral is accepted and documented in `docs/security/openstrike-review.md`
(MS6); it only reaches entries created by an explicit admin ban, and the TTL
caps it at 24 hours.

## Commands

All admin-level. On the OpenStrike stack there is no rcon by default, so the
normal caller is the server console (an rcon-enabled lab run is documented
for the E2E suite).

```
amx_ban <player|#userid>
amx_unban <player|#userid|#N|token|ip>
amx_banlist
amx_banfp <player>
```

- `amx_ban` resolves a connected player, reads all three signals, stores the
  entry, and kicks the player after one tick. Re-banning the same token
  refreshes its TTL instead of stacking a second entry.
- `amx_unban` removes every live entry that matches any signal of a
  connected player. Offline forms: `#N` (the index `amx_banlist` prints), a
  full 32-hex token, or a literal IP. Partial nick and `#userid` are also
  accepted for connected players.
- `amx_banlist` prints live entries as
  `N. tok=<first 8 hex> ip=<addr> fp=0x<hash> ttl=<h>h<m>m`, then the count.
  The token is truncated on purpose: console scrollback is a small egress
  even when the engine log is off.
- `amx_banfp <player>` prints the raw hash, every field it came from, and
  whether the hash equals `STOCK_FP`. It is the capture tool for the
  baseline; it writes nothing and creates no entry.

## Compile

`amxxpc` ships with the AMX Mod X package (`addons/amxmodx/scripting/`
including `include/`). This repository does not vendor it, and no compile
was run in this environment because the compiler is not installed here.
From an unpacked AMXX tree:

```sh
cd <gamedir>/addons/amxmodx/scripting
./amxxpc openstrike_ban.sma \
  -i../include \
  -o../plugins/openstrike_ban.amxx
```

Expected: `Compile successful`, exit 0, and
`addons/amxmodx/plugins/openstrike_ban.amxx`. No modules are required beyond
the AMXX core. Do not add `nvault` or any logging plugin for this feature.

## Install in the stack image

The contract is the same as `openstrike_identity.amxx`:

1. copy `openstrike_ban.amxx` to
   `<gamedir>/addons/amxmodx/plugins/openstrike_ban.amxx`
2. add one line to `<gamedir>/addons/amxmodx/configs/plugins.ini`:

```ini
openstrike_ban.amxx
```

3. restart the server and confirm the loaded list (`amx_plugins` from the
   console) shows `OpenStrike ban 1.0.0 OpenStrike openstrike_ban.amxx running`.

`cs_server/stack/**` belongs to another change, so the stack must either
compile `cs_server/amxx-src/` at image build time or copy the built `.amxx`
into `addons/amxmodx/plugins/` and append the `plugins.ini` line. Load order
against `openstrike_identity.amxx` does not matter: this plugin reads the same
`openstrike_id` userinfo field and does not depend on the identity plugin's nick
work.

## Restart wipes bans

`docker compose restart`, a container recreate, or a plugin reload clears
the table. This is intentional:

- the 24 h TTL caps the damage either way, so persistence buys little
- a restart is a documented, operator-usable "wipe all bans" control
- nothing writable exists to leak, back up, or subvert

The cost is that a restart also frees every currently banned player. The
fleet (M4) shares no ban state between nodes for the same reason; a ban is
per-process and per-TTL.

## UAF / disconnect safety

No player handle is stored. The table is keyed by strings and time only.
The per-slot mirror (`g_tok`, `g_ip`, `g_fp`) is cleared in
`client_disconnect`, and the delayed kick re-checks `is_user_connected`
before touching the slot. A disconnect between the check and the kick is a
no-op.

## Verification

- `tests/privacy/test-privacy-model.sh` runs the ban model in pure shell:
  TTL math, match-any, stock exclusion, fp toggle, restart wipe, dedupe,
  the FNV vectors. No server, no docker.
- `tests/e2e/suites/amnesia.sh` exercises the live flow once a stack image
  exists: canary session, `docker compose down`, canary grep, ban ->
  reconnect denied -> unban -> allowed -> restart -> clean, and the
  A2S_PLAYER (MS1) check.
- What remains: compile with `amxxpc`, load on the stack, and run the live
  E2E. The stock baseline needs one pristine client capture with
  `amx_banfp`.
