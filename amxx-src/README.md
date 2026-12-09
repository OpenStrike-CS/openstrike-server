# OpenStrike AMXX sources

AMX Mod X plugins that ship with the OpenStrike server (M1 stack).

| File | Purpose | Load order |
|---|---|---|
| `openstrike_identity.sma` | OpenStrike session identity: reads `openstrike_id` from userinfo, validates the nick, keeps nick uniqueness per session with a `-2`/`-3` suffix | any, after core plugins |

`openstrike_identity` writes nothing to disk: no nvault, no logs, no state files.
Tokens and nicks live in plugin arrays for the length of the session. A client
without a token (any stock client) is accepted as-is.

The client side of this feature is `scripts/openstrike-identity.sh`, which writes
`cstrike/userconfig.cfg`:

```cfg
// openstrike identity begin
name "valiente-lince"
setinfo "openstrike_id" "0123456789abcdef0123456789abcdef"
// openstrike identity end
```

## Compile

`amxxpc` ships with the AMX Mod X base package (`addons/amxmodx/scripting/amxxpc`
plus its `include/` tree, or the same layout inside the AMXX docker image).
This repository does not vendor it, and no compile was run here because the
compiler is not installed in this environment.

From a server tree that already has AMXX unpacked:

```sh
cd <gamedir>/addons/amxmodx/scripting
./amxxpc openstrike_identity.sma \
  -i../include \
  -o../plugins/openstrike_identity.amxx
```

Replace `<gamedir>` with the game directory (for the OpenStrike stack that is the
`cstrike` gamedir mount, e.g. `/opt/cs16/cstrike` inside the server image).
Expected result: `Compile successful`, exit 0, and a new
`addons/amxmodx/plugins/openstrike_identity.amxx` (a few KB).

Flags used by `amxxpc`: `-i` adds an include directory, `-o` names the output
file. Version and debug options (`-d0..3`) do not matter for this plugin; it has
no conditionals that change behavior between debug levels.

## Install

1. Copy `openstrike_identity.amxx` to
   `<gamedir>/addons/amxmodx/plugins/openstrike_identity.amxx`.
2. Add one line to `<gamedir>/addons/amxmodx/configs/plugins.ini`:

   ```ini
   openstrike_identity.amxx
   ```

3. Restart the server, or from rcon `amx_plugins` (or the console `amxx plugins`)
   and confirm a line like:

   ```
   [  1] OpenStrike identity          1.0.0  OpenStrike      openstrike_identity.amxx  running
   ```

No modules are required beyond the AMXX core. Do not add `nvault` or a logging
plugin for this feature: the amnesia contract (`docs/PLAN.md`) forbids any
identity write.

## Behavior

- At connect, a client whose userinfo carries a valid 32-hex `openstrike_id` is
  tracked. A missing or malformed token means "stock client": the plugin
  sanitizes the nick (drops quotes, backslashes, control characters) and leaves
  everything else alone.
- A tracked nick must be 2 to 24 bytes, printable, with no double quote, no
  backslash, no control characters and no leading or trailing whitespace.
  An invalid one becomes `player`, and the player is told once.
- A tracked nick already in use becomes `<nick>-2`, then `-3`, and so on, with
  the base trimmed so the suffix never pushes the nick past 24 bytes. The taken
  set includes stock clients: a token player never shadows a stock player who
  already holds the name.
- The same two rules apply to the engine's `name` command through
  `client_infochanged`: a rejected nick is written back immediately, and a
  duplicate is suffixed, so the console command stays usable.
- On disconnect the slot is cleared. Nothing survives the session.

## Layout note for the stack change

`cs_server/stack/**` is owned by another change. The stack needs to either
compile this source at image build time (copy `cs_server/amxx-src/` into the
AMXX image and run the command above) or commit the built `.amxx` and copy it
to `addons/amxmodx/plugins/` with the `plugins.ini` line. The plugin path above
is the contract: `openstrike_identity.amxx`.

## openstrike_stats.amxx (ranking capture)

Compile and install like the others:

```sh
cd <gamedir>/addons/amxmodx/scripting
./amxxpc openstrike_stats.sma -i../include -o../plugins/openstrike_stats.amxx
```

Then register it in `configs/plugins.ini`:

```ini
openstrike_stats.amxx
```

Unlike the identity/ban plugins, this one needs the **`sockets`** AMXX module
(for the HTTP POST to the API). Confirm it is loaded in
`configs/modules.ini`. If the pinned AMXX build does not ship `sockets`, switch
the plugin's delivery to the file channel described in
`docs/specs/add-ranking-persistence.md` (append a JSON line to a volume the API
reads) rather than faking HTTP.

Two cvars tune it (set in the server config):

```
openstrike_stats_api   "web:8080"   // API host:port on the compose network
openstrike_stats_site  "MLA"        // this server's site code
```

Amnesia contract: the plugin keeps only aggregate counts in memory and emits
only `{openstrike_id, site, nick, kills, assists, deaths, match}`. No IP, no
per-event history. A client with no token is not tracked. Assists ship as 0
until the pinned ReGameDLL exposes a reliable assist signal.
