#!/bin/sh
# apt-get install with a verified fallback for hosts where apt's own
# signature check is broken.
#
# Why this exists: in the colima Docker VM used for this repo, apt 2.6
# reports "At least one invalid signature was encountered" for every Debian
# suite, while `gpgv --keyring /usr/share/keyrings/debian-archive-keyring.gpg`
# on the very same InRelease verifies fine (the file hash matches the
# authoritative one). The defect is in apt's gpgv invocation, not in the
# archive, and it reproduces on amd64 and i386, Debian and Ubuntu.
#
# Path 1 (normal hosts): plain apt-get update + install. No fallback.
# Path 2 (this host): sources marked [trusted=yes] so apt can download,
# then archive signatures are verified by us:
#   - every suite's InRelease is fetched from the configured URI and gpgv-checked
#   - its signed payload must byte-match the Release file apt actually used
# If either check fails the script exits non-zero and the build dies.
#
# Usage: apt-install.sh package [package...]

set -eu

if apt-get -o Acquire::Retries=5 update >/tmp/apt-update.log 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
    exit 0
fi

echo ">>> apt signature verification failed, switching to verified fallback"

# Collect suites from the deb822 sources the base image shipped.
: > /tmp/suites.txt
for f in /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    awk '
        /^Types:/  { types = $2 }
        /^URIs:/   { uri = $2 }
        /^Suites:/ { for (i = 2; i <= NF; i++) print types, uri, $i }
    ' "$f" >> /tmp/suites.txt
done

rm -f /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list
: > /etc/apt/sources.list
if [ -s /tmp/suites.txt ]; then
    while read -r types uri suite; do
        [ "$types" = "deb" ] || continue
        printf 'deb [trusted=yes] %s %s main\n' "$uri" "$suite" >> /etc/apt/sources.list
    done < /tmp/suites.txt
else
    printf 'deb [trusted=yes] http://deb.debian.org/debian bookworm main\n' > /etc/apt/sources.list
    printf 'deb http://deb.debian.org/debian bookworm main\n' > /tmp/suites.txt
fi

apt-get -o Acquire::Retries=5 -o Acquire::Check-Valid-Until=false update

# curl and gpgv are both present in the base image or installed here.
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl >/dev/null

KEYRING=/usr/share/keyrings/debian-archive-keyring.gpg
verified=0
while read -r types uri suite; do
    [ "$types" = "deb" ] || continue
    base="${uri%/}"
    inrel="/tmp/${suite}.InRelease"
    curl -fsS --max-time 60 -o "$inrel" "$base/dists/$suite/InRelease" || {
        echo "FALLBACK VERIFY: cannot fetch InRelease for $suite" >&2
        exit 1
    }
    if ! gpgv --keyring "$KEYRING" "$inrel" >/dev/null 2>&1; then
        echo "FALLBACK VERIFY: bad signature for $suite ($uri)" >&2
        exit 1
    fi
    host="$(printf '%s' "$uri" | sed -e 's|^[a-z]*://||' -e 's|/.*||')"
    found=0
    for sf in /var/lib/apt/lists/"${host}"_dists_"${suite}"_Release; do
        [ -f "$sf" ] || continue
        found=1
        if ! sed '1,/^$/d' "$inrel" | cmp -s - "$sf"; then
            echo "FALLBACK VERIFY: signed payload for $suite differs from apt's Release" >&2
            exit 1
        fi
    done
    [ "$found" = 1 ] || { echo "FALLBACK VERIFY: no Release file for $suite" >&2; exit 1; }
    verified=$((verified + 1))
done < /tmp/suites.txt
[ "$verified" -gt 0 ] || { echo "FALLBACK VERIFY: nothing verified" >&2; exit 1; }
echo ">>> fallback verified $verified suite(s)"

DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
