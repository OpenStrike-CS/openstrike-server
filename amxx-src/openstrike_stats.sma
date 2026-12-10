/*
 * openstrike_stats.sma - ranking capture (spec add-ranking-persistence).
 *
 * Accumulates per-map kills/assists/deaths for HUMAN players only, keyed on
 * the stable `openstrike_id` token the client sends via setinfo. At map end it
 * POSTs one aggregate record per tracked player to the local API
 * (POST /internal/stats), which upserts into the SQLite ranking store.
 *
 * Amnesia contract (narrowed, per the spec, operator-approved 2026-12-09):
 * this plugin keeps only aggregate counts in memory and emits only aggregate
 * scores + the display nick. No IP, no connection log, no per-event history is
 * written anywhere. A client with no token is not tracked (no stable key); it
 * plays normally, it just does not score.
 *
 * Delivery: raw HTTP POST over the `sockets` module to the API container
 * (default host:port `web:8080`, reachable on the private compose network;
 * the API refuses any non-local/non-private source). If the pinned AMXX build
 * does not ship `sockets`, switch DELIVERY to the file channel (append one
 * JSON line to a shared volume the API reads) — see the spec. This file has
 * NOT been compiled in CI; it is built and verified in the cs_server/ lab.
 *
 * Assists: the pinned ReGameDLL does not expose a reliable assist signal, so
 * v1 ships assists = 0 rather than faking it (spec: out of scope until the pin
 * exposes it).
 */
#include <amxmodx>
#include <sockets>

#define TOKEN_FIELD "openstrike_id"
#define MAXPLAYERS  32
#define TOKEN_LEN   32

new g_kills[MAXPLAYERS + 1]
new g_deaths[MAXPLAYERS + 1]
new g_token[MAXPLAYERS + 1][TOKEN_LEN + 1]
new g_nick[MAXPLAYERS + 1][32]

// Whether a human was on the server at any point this map. "Matches played"
// counts maps people played, so a map that only ever held bots must not add
// to it: the bots rotate the mapcycle on their own, and counting those turns
// the number into a clock. plugin_end runs once per map, so this resets with
// the map.
new bool:g_had_human = false

new g_cvarApi      // host:port of the API, e.g. "web:8080"
new g_cvarSite     // this server's site code, e.g. "MLA"

public plugin_init() {
    register_plugin("OpenStrike Stats", "1.0", "OpenStrike")
    register_event("DeathMsg", "onDeath", "a")
    g_cvarApi  = register_cvar("openstrike_stats_api", "web:8080")
    g_cvarSite = register_cvar("openstrike_stats_site", "MLA")
}

// Reset a player's tally when they connect, and cache their token + nick.
public client_putinserver(id) {
    if (!is_user_bot(id) && !is_user_hltv(id)) g_had_human = true
    g_kills[id] = 0
    g_deaths[id] = 0
    get_user_info(id, TOKEN_FIELD, g_token[id], charsmax(g_token[]))
    get_user_info(id, "name", g_nick[id], charsmax(g_nick[]))
}

// Flush a leaver before their slot is reused, then clear it.
public client_disconnected(id) {
    flushPlayer(id)
    g_kills[id] = 0
    g_deaths[id] = 0
    g_token[id][0] = 0
}

// DeathMsg: data 1 = killer, data 2 = victim. Humans only; bots and HLTV
// never add or subtract. A suicide (no killer, or killer == victim) is a
// death with no kill.
public onDeath() {
    new killer = read_data(1)
    new victim = read_data(2)

    if (is_human(victim)) {
        g_deaths[victim]++
        // refresh the nick in case it changed mid-map
        get_user_info(victim, "name", g_nick[victim], charsmax(g_nick[]))
    }
    if (killer && killer != victim && is_human(killer)) {
        g_kills[killer]++
        get_user_info(killer, "name", g_nick[killer], charsmax(g_nick[]))
    }
}

// Map end: one match marker, then everyone still on the server. The store
// counts matches from these markers, not from the per-player rows (three
// humans on one map are one match, not three). The marker is gated on a human
// having been present: a bot-only rotation is not a match anyone played.
// plugin_end also fires on a clean shutdown, which still means the match that
// was being played ended.
public plugin_end() {
    if (g_had_human) {
        new site[16], api[64], mapname[32]
        get_pcvar_string(g_cvarSite, site, charsmax(site))
        get_pcvar_string(g_cvarApi, api, charsmax(api))
        get_mapname(mapname, charsmax(mapname))

        new body[128]
        formatex(body, charsmax(body),
            "{^"map_end^":true,^"site^":^"%s^",^"map^":^"%s^"}", site, mapname)
        postJSON(api, "/internal/stats", body)
    }

    for (new id = 1; id <= MAXPLAYERS; id++) {
        flushPlayer(id)
    }
}

is_human(id) {
    if (id < 1 || id > MAXPLAYERS) return false
    if (!is_user_connected(id)) return false
    if (is_user_bot(id) || is_user_hltv(id)) return false
    return true
}

// Emit one aggregate record for a tracked player with a valid token and at
// least one counted event. assists is 0 (see header).
flushPlayer(id) {
    if (g_token[id][0] == 0) return
    if (strlen(g_token[id]) != TOKEN_LEN) return
    if (g_kills[id] == 0 && g_deaths[id] == 0) return

    new site[16], api[64]
    get_pcvar_string(g_cvarSite, site, charsmax(site))
    get_pcvar_string(g_cvarApi, api, charsmax(api))

    new body[256]
    formatex(body, charsmax(body),
        "{^"openstrike_id^":^"%s^",^"site^":^"%s^",^"nick^":^"%s^",^"kills^":%d,^"assists^":0,^"deaths^":%d,^"match^":1}",
        g_token[id], site, g_nick[id], g_kills[id], g_deaths[id])

    postJSON(api, "/internal/stats", body)

    g_kills[id] = 0
    g_deaths[id] = 0
}

// Minimal HTTP/1.0 POST over the sockets module. Fire-and-forget: the record
// is best-effort and must never stall the map change.
postJSON(const hostport[], const path[], const body[]) {
    new host[48], portstr[8], port
    strtok(hostport, host, charsmax(host), portstr, charsmax(portstr), ':')
    port = str_to_num(portstr)
    if (port <= 0) port = 8080

    new err, sock
    sock = socket_open(host, port, SOCKET_TCP, err)
    if (sock <= 0) return

    new req[512]
    formatex(req, charsmax(req),
        "POST %s HTTP/1.0^r^nHost: %s^r^nContent-Type: application/json^r^nContent-Length: %d^r^nConnection: close^r^n^r^n%s",
        path, host, strlen(body), body)
    socket_send(sock, req, strlen(req))
    socket_close(sock)
}
