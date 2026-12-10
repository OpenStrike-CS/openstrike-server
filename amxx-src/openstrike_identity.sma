/*
 * openstrike_identity.sma - OpenStrike session identity (M2, task 1.4).
 *
 * What the client sends: `setinfo "openstrike_id" "<32 hex>"` in the userinfo it
 * already sends at connect. The matching `name "<nick>"` line lives in the
 * client's cstrike/userconfig.cfg, written by scripts/openstrike-identity.sh.
 *
 * What this plugin does:
 *   1. reads openstrike_id from userinfo at connect; a valid 32-hex token marks the
 *      player as tracked
 *   2. validates the nick with the same rules as the client (2..24 bytes,
 *      printable, no double quote, no backslash, no control chars, no leading
 *      or trailing whitespace) and replaces an invalid one
 *   3. keeps per-session nick uniqueness: a duplicate tracked nick becomes
 *      <nick>-2, <nick>-3, ... and the player is told once
 *   4. re-applies the same two rules when the player changes their nick with
 *      the engine's own `name` command (client_infochanged)
 *
 * What it never does: write to disk. No nvault, no log_to_file, no log_amx,
 * no server_cmd that persists state. Tokens and nicks live in these arrays and
 * die with the process or the slot. That is the whole amnesia contract for
 * identity (docs/PLAN.md, docs/security/openstrike-review.md MS13).
 *
 * Compatible by design: a stock client (no token at all) is
 * accepted as-is. It gets the character sanitizer (a quote or backslash in a
 * nick is a config/log injection vector no server should take), but no length
 * rule, no suffix and no error message. Its nick still counts as taken, so a
 * tracked player never shadows a stock player with the same name.
 *
 * Bots and HLTV are not modeled: they are skipped everywhere.
 *
 * Build: see cs_server/amxx-src/README.md.
 */

#include <amxmodx>

#define PLUGIN_NAME    "OpenStrike identity"
#define PLUGIN_VERSION "1.0.0"
#define PLUGIN_AUTHOR  "OpenStrike"

#define TOKEN_FIELD "openstrike_id"
#define TOKEN_LEN   32
#define NICK_MIN    2
#define NICK_MAX    24
#define NICK_BUF    32
#define SUFFIX_ROOM 4   // room for "-NN": trims the base before appending

/* Compile-time array bound. AMXX 1.8.2 does not define MAX_PLAYERS, and an
 * unresolved constant here makes "MAX_PLAYERS + 1" a bogus size that crashes
 * the compiler with std::bad_alloc instead of erroring. The loops that walk
 * these arrays still use get_maxplayers(), so a server with fewer slots never
 * touches the tail. */
#define MAXPLAYERS  32

new g_token[MAXPLAYERS + 1][TOKEN_LEN + 1]
new g_nick[MAXPLAYERS + 1][NICK_BUF]
new bool:g_tracked[MAXPLAYERS + 1]
new bool:g_quiet[MAXPLAYERS + 1]

public plugin_init()
{
    register_plugin(PLUGIN_NAME, PLUGIN_VERSION, PLUGIN_AUTHOR)
}

/* ---- helpers ------------------------------------------------------------ */

/* Byte-wise copy with a hard cap. Pawn has no strlcpy in every AMXX version,
 * and the cap has to be exact: a nick is config-as-code, a partial UTF-8
 * sequence is still better than an unterminated buffer. */
stock os_copy(const src[], dst[], size)
{
    new n = strlen(src)
    if (n > size - 1) n = size - 1
    for (new i = 0; i < n; i++) dst[i] = src[i]
    dst[n] = EOS
}

/* 32 hex chars, any case. Case never matters: the client lowercases before
 * hashing, and uniqueness is compared with equali. */
stock bool:os_token_ok(const tok[])
{
    if (strlen(tok) != TOKEN_LEN) return false
    for (new i = 0; i < TOKEN_LEN; i++)
    {
        new c = (tok[i] & 0xFF)
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))
            continue
        return false
    }
    return true
}

/* The client's rule, byte for byte: 2..24 bytes, printable, no quote, no
 * backslash, no control chars, no surrounding whitespace. */
stock bool:os_nick_ok(const nick[])
{
    new len = strlen(nick)
    if (len < NICK_MIN || len > NICK_MAX) return false

    for (new i = 0; i < len; i++)
    {
        new c = (nick[i] & 0xFF)
        if (c < 32 || c == 127) return false
        if (c == '"' || c == '\') return false
    }
    if (nick[0] == ' ' || nick[0] == '^t') return false
    if (nick[len - 1] == ' ' || nick[len - 1] == '^t') return false
    return true
}

/* Drop what no server should carry (quote, backslash, control chars), trim the
 * edges, and fall back to "player" when nothing survives. This is what stock
 * clients get; it changes a nick only when the nick is dangerous. */
stock os_sanitize_nick(const src[], dst[], size)
{
    new n = 0, c, len = strlen(src)
    for (new i = 0; i < len && n < size - 1; i++)
    {
        c = (src[i] & 0xFF)
        if (c < 32 || c == 127) continue
        if (c == '"' || c == '\') continue
        dst[n++] = c
    }
    dst[n] = EOS

    new start = 0
    while (start < n && (dst[start] == ' ' || dst[start] == '^t')) start++
    new end = n
    while (end > start && (dst[end - 1] == ' ' || dst[end - 1] == '^t')) end--
    if (start > 0 || end < n)
    {
        new k = 0
        for (new i = start; i < end; i++) dst[k++] = dst[i]
        dst[k] = EOS
    }

    if (dst[0] == EOS) os_copy("player", dst, size)
}

/* Nick already held by another connected player, case-insensitive. */
stock bool:os_nick_taken(const nick[], exclude)
{
    for (new i = 1; i <= get_maxplayers(); i++)
    {
        if (i == exclude) continue
        if (!is_user_connected(i)) continue
        if (g_nick[i][0] == EOS) continue
        if (equali(g_nick[i], nick)) return true
    }
    return false
}

/* base, then base-2, base-3, ... until one is free. The suffix is added to a
 * base trimmed to leave four bytes, so the result never exceeds NICK_MAX. */
stock os_resolve_nick(id, const base[], out[], size)
{
    os_copy(base, out, size)
    if (!os_nick_taken(out, id)) return

    new root[NICK_BUF], cand[NICK_BUF]
    if (strlen(base) > NICK_MAX - SUFFIX_ROOM)
        os_copy(base, root, NICK_MAX - SUFFIX_ROOM + 1)
    else
        os_copy(base, root, charsmax(root))

    for (new n = 2; n < 100; n++)
    {
        formatex(cand, charsmax(cand), "%s-%d", root, n)
        if (!os_nick_taken(cand, id))
        {
            os_copy(cand, out, size)
            return
        }
    }
    os_copy(cand, out, size)
}

/* Write the accepted nick back to userinfo only when it differs, and remember
 * it. g_quiet stops the client_infochanged we may have triggered from looping;
 * the equality check in client_infochanged stops the asynchronous case. */
stock os_apply_nick(id, const nick[])
{
    new cur[NICK_BUF]
    get_user_info(id, "name", cur, charsmax(cur))
    if (equal(cur, nick))
    {
        os_copy(nick, g_nick[id], charsmax(g_nick[]))
        return
    }

    g_quiet[id] = true
    set_user_info(id, "name", nick)
    g_quiet[id] = false
    os_copy(nick, g_nick[id], charsmax(g_nick[]))
}

/* ---- forwards ----------------------------------------------------------- */

public client_putinserver(id)
{
    g_token[id][0] = EOS
    g_nick[id][0] = EOS
    g_tracked[id] = false
    g_quiet[id] = false

    if (is_user_bot(id) || is_user_hltv(id)) return

    get_user_info(id, TOKEN_FIELD, g_token[id], charsmax(g_token[]))
    g_tracked[id] = os_token_ok(g_token[id])

    new cur[NICK_BUF], clean[NICK_BUF], final[NICK_BUF]
    get_user_name(id, cur, charsmax(cur))
    os_sanitize_nick(cur, clean, charsmax(clean))

    if (!g_tracked[id])
    {
        // Stock client: no token, no persistent identity, no message.
        os_apply_nick(id, clean)
        return
    }

    if (!os_nick_ok(clean))
    {
        os_copy("player", clean, charsmax(clean))
        client_print(id, print_chat, "[openstrike] nick rejected: 2 to 24 printable characters, no quotes or backslashes, no spaces at the ends")
    }

    os_resolve_nick(id, clean, final, charsmax(final))
    if (!equal(final, clean))
        client_print(id, print_chat, "[openstrike] %s is already playing; you are %s", clean, final)

    os_apply_nick(id, final)
}

public client_infochanged(id)
{
    if (!is_user_connected(id)) return
    if (is_user_bot(id) || is_user_hltv(id)) return
    if (g_quiet[id]) return

    new cur[NICK_BUF]
    get_user_info(id, "name", cur, charsmax(cur))
    if (equal(cur, g_nick[id])) return

    new clean[NICK_BUF], final[NICK_BUF], keep[NICK_BUF]
    os_sanitize_nick(cur, clean, charsmax(clean))

    if (g_tracked[id] && !os_nick_ok(clean))
    {
        client_print(id, print_chat, "[openstrike] nick rejected: 2 to 24 printable characters, no quotes or backslashes, no spaces at the ends")
        if (g_nick[id][0] == EOS) os_copy("player", keep, charsmax(keep))
        else os_copy(g_nick[id], keep, charsmax(keep))
        os_apply_nick(id, keep)
        return
    }

    if (!g_tracked[id])
    {
        os_apply_nick(id, clean)
        return
    }

    os_resolve_nick(id, clean, final, charsmax(final))
    if (!equal(final, clean))
        client_print(id, print_chat, "[openstrike] %s is already playing; you are %s", clean, final)

    os_apply_nick(id, final)
}

public client_disconnect(id)
{
    // The session map entry dies here. Nothing was written anywhere.
    g_token[id][0] = EOS
    g_nick[id][0] = EOS
    g_tracked[id] = false
    g_quiet[id] = false
}
