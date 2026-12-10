/*
 * openstrike_ban.sma - OpenStrike compound ban (M3, task 2.5).
 *
 * The banlist is the single explicit exception to the amnesia contract
 * (docs/PLAN.md). It lives in this plugin's arrays: no file, no nvault, no
 * log, no reason, no admin name, no history. A restart wipes it, which is the
 * documented emergency control.
 *
 * One entry stores three signals plus an expiry:
 *
 *   token  the 32-hex `setinfo openstrike_id` the client sends (M2), if any
 *   ip     the connect address as AMXX sees it (port stripped)
 *   fp     a 31-bit FNV-1a hash of the userinfo the protocol already carries
 *
 * A player is refused when ANY live entry matches ANY of its signals. Expiry
 * is 24 h after insertion, swept lazily on connect, banlist and unban.
 *
 * The fingerprint is passive: it hashes userinfo fields every GoldSrc server
 * already receives at connect. It is never computed from client-side files.
 * Two collateral rules apply:
 *   - an empty fingerprint (no field visible) is never stored or matched
 *   - the stock-install baseline (STOCK_FP) is never stored or matched, so
 *     two pristine installs cannot cross-ban each other. The constant is
 *     measured from a pristine client with `amx_banfp` (task 2.4); while it
 *     is 0 the exclusion is inactive and the boot prints a warning.
 *
 * `openstrike_ban_fp 0` disables fp matching at runtime; token and IP stay.
 *
 * Commands (all admin, all RAM):
 *   amx_ban <player|#userid>       add/replace an entry, then kick
 *   amx_unban <player|#userid|#N|token|ip>
 *   amx_banlist                    live entries, index, TTL, no reasons
 *   amx_banfp <player>             diagnostic: raw fp, fields, baseline state
 *
 * Disconnect safety: no player handle is ever stored. Slots are cleared in
 * client_disconnect, the delayed kick re-checks is_user_connected, and
 * os_signals only reads a live slot after a connectivity check.
 *
 * Build: see cs_server/amxx-src/BAN.md.
 */

#include <amxmodx>
#include <amxmisc>

/* The stack pins AMXX 1.8.2. That include set has no MAX_PLAYERS and no
 * isnum (both land in 1.8.3), and cmd_access needs amxmisc. Keep the source
 * on the 1.8.2 pin rather than raising the runtime version: 32 is the HLDS
 * slot count here, and the digit check below is what isnum does for '#N'. */
#define MAX_PLAYERS 32

#define PLUGIN_NAME    "OpenStrike ban"
#define PLUGIN_VERSION "1.0.0"
#define PLUGIN_AUTHOR  "OpenStrike"

#define TOKEN_FIELD   "openstrike_id"
#define TOKEN_LEN     32
#define NICK_BUF      32
#define IP_LEN        46      // 45 for IPv6 + NUL
#define FP_FIELD_BUF  48

#define BAN_TTL       86400   // 24 h, accepted and documented
#define MAX_BANS      64      // bounded RAM: ~64 * 100 bytes

/* FNV-1a 32-bit, truncated to 31 bits after every multiply. The identity
 * layer (scripts/openstrike-identity.sh, learning 016) uses the same convention:
 * a signed 32-bit Pawn cell cannot hold the 32-bit basis cleanly, and 31
 * bits are plenty for a collateral guard. Truncating to 32 bits first and
 * then to 31 leaves the same low 31 bits on every cell width. */
#define FP_BASIS      18652613   // 0x811C9DC5 & 0x7FFFFFFF

/* Stock-install baseline fingerprint, hex hash from a pristine client.
 * 0 = not captured yet. While it is 0, os_fingerprint() cannot exclude a
 * default install, so an fp ban on a pristine config would hit every
 * identically configured pristine client. Capture it once with
 * `amx_banfp <pristine player>` on the local stack and set this value.
 * TODO(add-openstrike-privacy 2.4): live capture; the procedure is recorded in
 * docs/learnings/020-openstrike-ban.md. */
#define STOCK_FP      0

/* Userinfo fields hashed into the passive fingerprint, in this exact order.
 * Only fields whose value is non-empty contribute, so the hash is stable
 * across engines that omit some of them. Team/cosmetic color fields are
 * deliberately absent: they change mid-session, which would make a live
 * fingerprint ambiguous. */
new const g_fp_keys[][] = {
    "cl_bob",
    "cl_bobcycle",
    "cl_bobup",
    "cl_dlmax",
    "cl_fov",
    "cl_righthand",
    "cl_minmodels",
    "cl_crosshair_size",
    "cl_crosshair_color",
    "cl_crosshair_translucent",
    "m_filter",
    "m_pitch",
    "m_yaw",
    "m_side",
    "sensitivity",
    "fps_max",
    "hud_fastswitch",
    "hud_saytext_time"
}

/* ---- ban table (the only state; process lifetime) ----------------------- */
new g_ban_token[MAX_BANS][TOKEN_LEN + 1]
new g_ban_ip[MAX_BANS][IP_LEN]
new g_ban_fp[MAX_BANS]
new g_ban_expire[MAX_BANS]
new bool:g_ban_used[MAX_BANS]

/* ---- per-session mirror (cleared at disconnect) ------------------------- */
new g_tok[MAX_PLAYERS + 1][TOKEN_LEN + 1]
new g_ip[MAX_PLAYERS + 1][IP_LEN]
new g_fp[MAX_PLAYERS + 1]
new bool:g_kick[MAX_PLAYERS + 1]

public plugin_init()
{
    register_plugin(PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR)

    register_cvar("openstrike_ban_fp", "1")
    register_concmd("amx_ban", "cmd_ban", ADMIN_BAN,
        "<player|#userid> : ban token+ip+fp for 24h (RAM only)")
    register_concmd("amx_unban", "cmd_unban", ADMIN_BAN,
        "<player|#userid|#N|token|ip> : remove matching entries")
    register_concmd("amx_banlist", "cmd_banlist", ADMIN_BAN,
        ": list live RAM bans with remaining TTL")
    register_concmd("amx_banfp", "cmd_banfp", ADMIN_BAN,
        "<player> : print the passive fingerprint (diagnostic, writes nothing)")

    if (get_cvar_num("openstrike_ban_fp") != 0 && STOCK_FP == 0)
        server_print("[openstrike] ban: openstrike_ban_fp is on but STOCK_FP is 0; stock-install exclusion is inactive until task 2.4 captures the baseline")
}

/* ---- small helpers ------------------------------------------------------ */

stock os_copy(const src[], dst[], size)
{
    new n = strlen(src)
    if (n > size - 1) n = size - 1
    for (new i = 0; i < n; i++) dst[i] = src[i]
    dst[n] = EOS
}

/* Lowercase a valid 32-hex token in place; anything else becomes "". */
stock os_token_normalize(tok[])
{
    if (strlen(tok) != TOKEN_LEN)
    {
        tok[0] = EOS
        return
    }
    for (new i = 0; i < TOKEN_LEN; i++)
    {
        new c = (tok[i] & 0xFF)
        if (c >= 'A' && c <= 'F')
        {
            tok[i] = c + 32
            continue
        }
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))
            continue
        tok[0] = EOS
        return
    }
}

/* ---- fingerprint -------------------------------------------------------- */

stock os_fp_mix(h, const s[])
{
    for (new i = 0; s[i] != EOS; i++)
    {
        h = h ^ (s[i] & 0xFF)
        h = (h * 16777619) & 0x7FFFFFFF
    }
    return h
}

/* Raw hash: 0 means "no visible field", never a real fingerprint. */
stock os_fingerprint_raw(id)
{
    new buf[FP_FIELD_BUF], h = FP_BASIS, fields = 0

    /* The engine build lives in the connect packet, not in the AMXX native
     * surface. A client that sends `setinfo cl_build "<build>"` contributes
     * it here; that is how our native clients expose it. TODO(2.4): confirm
     * the exact key with a gcap capture against the local stack, and hash
     * the native build field instead if an AMXX version exposes one. */
    buf[0] = EOS
    get_user_info(id, "cl_build", buf, charsmax(buf))
    if (buf[0] != EOS)
    {
        h = os_fp_mix(h, "b=")
        h = os_fp_mix(h, buf)
        h = os_fp_mix(h, ";")
        fields++
    }

    for (new i = 0; i < sizeof g_fp_keys; i++)
    {
        buf[0] = EOS
        get_user_info(id, g_fp_keys[i], buf, charsmax(buf))
        if (buf[0] == EOS) continue
        h = os_fp_mix(h, g_fp_keys[i])
        h = os_fp_mix(h, "=")
        h = os_fp_mix(h, buf)
        h = os_fp_mix(h, ";")
        fields++
    }

    if (fields == 0 || h == FP_BASIS) return 0
    return h
}

/* Matchable fingerprint: the raw hash minus the stock baseline. */
stock os_fingerprint(id)
{
    new h = os_fingerprint_raw(id)
    if (h == 0) return 0
    if (STOCK_FP != 0 && h == STOCK_FP) return 0
    return h
}

/* ---- ban table operations ---------------------------------------------- */

stock os_ban_clear(slot)
{
    g_ban_used[slot] = false
    g_ban_token[slot][0] = EOS
    g_ban_ip[slot][0] = EOS
    g_ban_fp[slot] = 0
    g_ban_expire[slot] = 0
}

/* Drop expired entries, return the live count. Called on every path that
 * reads the table, so no timer task has to run forever. */
stock os_ban_sweep()
{
    new now = get_systime(), n = 0
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) continue
        if (g_ban_expire[i] <= now)
        {
            os_ban_clear(i)
            continue
        }
        n++
    }
    return n
}

/* Slot of the soonest-expiring entry when the table is full. Banning is
 * bounded: a flood of bans can never grow memory. */
stock os_ban_evict()
{
    new best = -1
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) return i
        if (best < 0 || g_ban_expire[i] < g_ban_expire[best]) best = i
    }
    if (best >= 0) os_ban_clear(best)
    return best
}

/* Slot stored, -1 = nowhere to store. */
stock os_ban_store(const tok[], const ip[], fp)
{
    new slot = -1, free = -1, now = get_systime()

    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i])
        {
            if (free < 0) free = i
            continue
        }
        if (g_ban_expire[i] <= now)
        {
            os_ban_clear(i)
            if (free < 0) free = i
            continue
        }
        /* Re-banning the same token refreshes its TTL instead of stacking
         * entries. Without a token, the IP is the identity key. */
        if (tok[0] != EOS && g_ban_token[i][0] != EOS && equali(g_ban_token[i], tok))
        {
            slot = i
            break
        }
        if (tok[0] == EOS && ip[0] != EOS && g_ban_ip[i][0] != EOS && equal(g_ban_ip[i], ip))
        {
            slot = i
            break
        }
    }

    if (slot < 0) slot = free
    if (slot < 0) slot = os_ban_evict()
    if (slot < 0) return -1

    os_copy(tok, g_ban_token[slot], TOKEN_LEN + 1)
    os_copy(ip, g_ban_ip[slot], IP_LEN)
    g_ban_fp[slot] = fp
    g_ban_expire[slot] = now + BAN_TTL
    g_ban_used[slot] = true
    return slot
}

/* Slot of the nth live entry (1-based, the index amx_banlist prints). */
stock os_ban_nth(n)
{
    if (n < 1) return -1
    new seen = 0
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) continue
        seen++
        if (seen == n) return i
    }
    return -1
}

/* Slot+1 of the first live entry that matches ANY signal, 0 = allowed. */
stock os_ban_match(const tok[], const ip[], fp)
{
    new now = get_systime()
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) continue
        if (g_ban_expire[i] <= now)
        {
            os_ban_clear(i)
            continue
        }
        if (tok[0] != EOS && g_ban_token[i][0] != EOS && equali(g_ban_token[i], tok))
            return i + 1
        if (ip[0] != EOS && g_ban_ip[i][0] != EOS && equal(g_ban_ip[i], ip))
            return i + 1
        if (fp != 0 && g_ban_fp[i] != 0 && g_ban_fp[i] == fp)
            return i + 1
    }
    return 0
}

/* Remove every live entry matching any provided signal. Returns the count. */
stock os_ban_purge(const tok[], const ip[], fp)
{
    new n = 0, now = get_systime()
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) continue
        if (g_ban_expire[i] <= now)
        {
            os_ban_clear(i)
            continue
        }
        if (tok[0] != EOS && g_ban_token[i][0] != EOS && equali(g_ban_token[i], tok))
        {
            os_ban_clear(i)
            n++
            continue
        }
        if (ip[0] != EOS && g_ban_ip[i][0] != EOS && equal(g_ban_ip[i], ip))
        {
            os_ban_clear(i)
            n++
            continue
        }
        if (fp != 0 && g_ban_fp[i] != 0 && g_ban_fp[i] == fp)
        {
            os_ban_clear(i)
            n++
            continue
        }
    }
    return n
}

/* ---- player helpers ----------------------------------------------------- */

/* true when the string is one or more decimal digits. amxmisc's isnum is not
 * in the 1.8.2 include set; this is the same test for the '#' index forms. */
stock os_is_all_digits(const s[])
{
    new len = strlen(s)
    if (len == 0) return false
    for (new i = 0; i < len; i++)
        if (s[i] < '0' || s[i] > '9') return false
    return true
}

/* #userid, exact nick, then unique partial nick. 0 = no match. */
stock os_find_player(const arg[])
{
    new name[NICK_BUF]

    if (arg[0] == '#' && os_is_all_digits(arg[1]))
    {
        new uid = str_to_num(arg[1])
        if (uid > 0)
        {
            for (new i = 1; i <= get_maxplayers(); i++)
                if (is_user_connected(i) && get_user_userid(i) == uid)
                    return i
        }
        return 0
    }

    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (!is_user_connected(i) || is_user_bot(i) || is_user_hltv(i)) continue
        get_user_name(i, name, charsmax(name))
        if (equali(name, arg)) return i
    }

    new hit = 0
    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (!is_user_connected(i) || is_user_bot(i) || is_user_hltv(i)) continue
        get_user_name(i, name, charsmax(name))
        if (containi(name, arg) == -1) continue
        if (hit != 0) return 0      // ambiguous partial
        hit = i
    }
    return hit
}

/* Read the three signals of a connected slot. The caller must have checked
 * connectivity; every read here is slot-local, no handle is retained. */
stock os_signals(id, tok[], toklen, ipbuf[], iplen, &fp)
{
    get_user_info(id, TOKEN_FIELD, tok, toklen)
    os_token_normalize(tok)
    get_user_ip(id, ipbuf, iplen, 1)
    fp = os_fingerprint(id)
}

/* ---- connection gate ---------------------------------------------------- */

public client_putinserver(id)
{
    g_kick[id] = false
    g_tok[id][0] = EOS
    g_ip[id][0] = EOS
    g_fp[id] = 0

    if (is_user_bot(id) || is_user_hltv(id)) return

    get_user_info(id, TOKEN_FIELD, g_tok[id], charsmax(g_tok[]))
    os_token_normalize(g_tok[id])
    get_user_ip(id, g_ip[id], charsmax(g_ip[]), 1)
    g_fp[id] = os_fingerprint(id)

    // fp matching is gated; token and IP are never gated.
    new fp_match = (get_cvar_num("openstrike_ban_fp") != 0) ? g_fp[id] : 0
    if (os_ban_match(g_tok[id], g_ip[id], fp_match))
    {
        g_kick[id] = true
        /* Defer one tick: a kick issued inside client_putinserver can race
         * the engine's own slot setup. The task re-checks the slot. */
        set_task(0.2, "task_ban_kick", id)
    }
}

public task_ban_kick(id)
{
    if (!g_kick[id]) return
    g_kick[id] = false
    if (!is_user_connected(id)) return      // post-disconnect: do nothing

    client_print(id, print_console, "[openstrike] this server banned you for up to 24 hours")
    server_cmd("kick #%d", get_user_userid(id))
}

public client_disconnect(id)
{
    remove_task(id)
    g_kick[id] = false
    g_tok[id][0] = EOS
    g_ip[id][0] = EOS
    g_fp[id] = 0
}

/* ---- commands ----------------------------------------------------------- */

public cmd_ban(id, level, cid)
{
    if (!cmd_access(id, level, cid, 2)) return PLUGIN_HANDLED

    new arg[NICK_BUF], tok[TOKEN_LEN + 1], ipbuf[IP_LEN], fp, name[NICK_BUF]
    read_argv(1, arg, charsmax(arg))

    new target = os_find_player(arg)
    if (target == 0)
    {
        console_print(id, "[openstrike] ban: no connected player matches '%s'", arg)
        return PLUGIN_HANDLED
    }

    get_user_name(target, name, charsmax(name))
    os_signals(target, tok, charsmax(tok), ipbuf, charsmax(ipbuf), fp)

    if (tok[0] == EOS && ipbuf[0] == EOS && fp == 0)
    {
        console_print(id, "[openstrike] ban: %s exposes no signal to match on", name)
        return PLUGIN_HANDLED
    }

    new slot = os_ban_store(tok, ipbuf, fp)
    if (slot < 0)
    {
        console_print(id, "[openstrike] ban: table full, eviction failed; nothing stored")
        return PLUGIN_HANDLED
    }

    // Display buffers: the console never sees a full token (scrollback is a
    // small egress) and a missing signal prints as "-".
    new tok8[9], ipdisp[IP_LEN]
    os_copy(tok, tok8, sizeof(tok8))
    if (tok8[0] == EOS) os_copy("-", tok8, sizeof(tok8))
    os_copy(ipbuf, ipdisp, sizeof(ipdisp))
    if (ipdisp[0] == EOS) os_copy("-", ipdisp, sizeof(ipdisp))

    console_print(id, "[openstrike] ban: %s -> tok=%s ip=%s fp=0x%x ttl=24h (RAM only)",
        name, tok8, ipdisp, fp)

    g_kick[target] = true
    set_task(0.2, "task_ban_kick", target)
    return PLUGIN_HANDLED
}

public cmd_unban(id, level, cid)
{
    if (!cmd_access(id, level, cid, 2)) return PLUGIN_HANDLED

    new arg[NICK_BUF], removed = 0
    read_argv(1, arg, charsmax(arg))

    if (arg[0] == '#' && os_is_all_digits(arg[1]))
    {
        new slot = os_ban_nth(str_to_num(arg[1]))
        if (slot < 0)
        {
            console_print(id, "[openstrike] unban: no live entry %s", arg)
            return PLUGIN_HANDLED
        }
        os_ban_clear(slot)
        console_print(id, "[openstrike] unban: entry %s removed", arg)
        return PLUGIN_HANDLED
    }

    new target = os_find_player(arg)
    if (target != 0)
    {
        new tok[TOKEN_LEN + 1], ipbuf[IP_LEN], fp
        os_signals(target, tok, charsmax(tok), ipbuf, charsmax(ipbuf), fp)
        removed = os_ban_purge(tok, ipbuf, fp)
    }
    else
    {
        /* Offline removal by the same strings the list prints: a full token
         * or a literal IP. A short token prefix is not enough. */
        new tok[TOKEN_LEN + 1]
        os_copy(arg, tok, TOKEN_LEN + 1)
        os_token_normalize(tok)
        if (tok[0] != EOS)
            removed = os_ban_purge(tok, "", 0)
        else
            removed = os_ban_purge("", arg, 0)
    }

    if (removed == 0)
        console_print(id, "[openstrike] unban: nothing matched '%s'", arg)
    else if (removed == 1)
        console_print(id, "[openstrike] unban: 1 live entry removed")
    else
        console_print(id, "[openstrike] unban: %d live entries removed", removed)
    return PLUGIN_HANDLED
}

public cmd_banlist(id, level, cid)
{
    if (!cmd_access(id, level, cid, 1)) return PLUGIN_HANDLED

    new n = os_ban_sweep(), now = get_systime(), shown = 0
    for (new i = 0; i < MAX_BANS; i++)
    {
        if (!g_ban_used[i]) continue
        shown++

        new left = g_ban_expire[i] - now
        if (left < 0) left = 0

        new tok8[9], ipdisp[IP_LEN]
        os_copy(g_ban_token[i], tok8, sizeof(tok8))
        if (tok8[0] == EOS) os_copy("-", tok8, sizeof(tok8))
        os_copy(g_ban_ip[i], ipdisp, sizeof(ipdisp))
        if (ipdisp[0] == EOS) os_copy("-", ipdisp, sizeof(ipdisp))

        console_print(id, "[openstrike] %d. tok=%s ip=%s fp=0x%x ttl=%dh%dm",
            shown, tok8, ipdisp, g_ban_fp[i],
            left / 3600, (left % 3600) / 60)
    }

    console_print(id, "[openstrike] %d live ban(s); RAM only, restart wipes the list", n)
    return PLUGIN_HANDLED
}

public cmd_banfp(id, level, cid)
{
    if (!cmd_access(id, level, cid, 2)) return PLUGIN_HANDLED

    new arg[NICK_BUF]
    read_argv(1, arg, charsmax(arg))

    new target = os_find_player(arg)
    if (target == 0)
    {
        console_print(id, "[openstrike] banfp: no connected player matches '%s'", arg)
        return PLUGIN_HANDLED
    }

    new buf[FP_FIELD_BUF], raw = os_fingerprint_raw(target), fields = 0

    buf[0] = EOS
    get_user_info(target, "cl_build", buf, charsmax(buf))
    if (buf[0] != EOS)
    {
        console_print(id, "[openstrike] banfp: cl_build=%s", buf)
        fields++
    }

    for (new i = 0; i < sizeof g_fp_keys; i++)
    {
        buf[0] = EOS
        get_user_info(target, g_fp_keys[i], buf, charsmax(buf))
        if (buf[0] == EOS) continue
        console_print(id, "[openstrike] banfp: %s=%s", g_fp_keys[i], buf)
        fields++
    }

    if (STOCK_FP == 0)
        console_print(id, "[openstrike] banfp: fields=%d raw=0x%x stock=baseline-unset (set STOCK_FP to this value)", fields, raw)
    else if (raw != 0 && raw == STOCK_FP)
        console_print(id, "[openstrike] banfp: fields=%d raw=0x%x stock=yes (excluded from matching)", fields, raw)
    else
        console_print(id, "[openstrike] banfp: fields=%d raw=0x%x stock=no", fields, raw)

    return PLUGIN_HANDLED
}
