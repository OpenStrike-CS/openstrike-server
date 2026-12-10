#!/usr/bin/env bash
# Ships the current server tree to a running droplet and brings the stack
# up, without Terraform. Used by CI (deploy-backend workflow) and runnable
# by hand. The droplet's /opt/cs16/.env (rcon and identity) is written once
# by Terraform at provision time and is never touched here.
#
# Required env:
#   DROPLET_HOST          the droplet's IP or hostname (the reserved IP)
#   DEPLOY_SSH_KEY_FILE   path to the private key that reaches it
# Optional:
#   WEB_DOMAIN            set to bring up the web+TLS profile too
set -euo pipefail

: "${DROPLET_HOST:?set DROPLET_HOST to the droplet IP}"
: "${DEPLOY_SSH_KEY_FILE:?set DEPLOY_SSH_KEY_FILE to the private key path}"

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"
bundle="$(mktemp -t os-deploy-XXXX).tar.gz"
allowlist_meta="$(mktemp -t os-meta-XXXX).json"
allowlist_conf="$(mktemp -t os-allow-XXXX).conf"
trap 'rm -f "$bundle" "$allowlist_meta" "$allowlist_conf"' EXIT

echo "deploy: bundling $repo_root"
BUNDLE_OUT="$bundle" "$repo_root/infra/do/bundle.sh"

ssh_opts=(-i "$DEPLOY_SSH_KEY_FILE" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20)

profiles="--profile public"
compose_files="-f stack/docker-compose.yml"
if [ -n "${WEB_DOMAIN:-}" ]; then
  profiles="$profiles --profile web"
  compose_files="$compose_files -f docker-compose.web.yml"
fi

echo "deploy: shipping to $DROPLET_HOST"
# Ship a fresh GitHub Actions allowlist with the bundle: the runner pool
# rotates through ranges GitHub republishes often, and a stale list reads
# as CI unable to reach the droplet. IPv4 only: the droplet has no v6.
if curl -fsS --max-time 30 -H "User-Agent: openstrike-deploy" \
     https://api.github.com/meta -o "$allowlist_meta" \
   && python3 - "$allowlist_meta" > "$allowlist_conf" <<'PY'
import ipaddress, json, sys
meta = json.load(open(sys.argv[1]))
nets = [ipaddress.ip_network(c) for c in meta["actions"] if ":" not in c]
print("create ghactions hash:net family inet hashsize 4096 maxelem 65536 -exist")
for n in ipaddress.collapse_addresses(nets):
    print(f"add ghactions {n} -exist")
PY
then
  scp "${ssh_opts[@]}" "$allowlist_conf" "root@$DROPLET_HOST:/tmp/cs16-gh-allowlist.conf"
else
  echo "deploy: warning: could not refresh the GH allowlist; keeping the existing one" >&2
fi

scp "${ssh_opts[@]}" "$bundle" "root@$DROPLET_HOST:/tmp/cs16-bundle.tar.gz"

ssh "${ssh_opts[@]}" "root@$DROPLET_HOST" bash -s <<REMOTE
set -euo pipefail
install -d -m 0755 /opt/cs16
tar -xzf /tmp/cs16-bundle.tar.gz -C /opt/cs16 --strip-components=1
rm -f /tmp/cs16-bundle.tar.gz
test -f /opt/cs16/.env || { echo "FATAL: /opt/cs16/.env missing; provision with Terraform first"; exit 1; }
cd /opt/cs16
# Compose interpolates the CS16_* values from the shell, never from files: without
# this the stack boots on the image defaults and sv_lan 0 rejects every
# browser client. /opt/cs16/.env is written once by Terraform.
set -a
. ./.env
set +a
# Refresh the GitHub Actions SSH allowlist shipped with this deploy; the
# copy in /usr/local/sbin is what the gh-allowlist.service runs at boot.
if test -f /tmp/cs16-gh-allowlist.conf; then
  install -m 0644 /tmp/cs16-gh-allowlist.conf /etc/ipset-ghactions.conf
  install -m 0755 /opt/cs16/scripts/gh-allowlist.sh /usr/local/sbin/gh-allowlist.sh
  /usr/local/sbin/gh-allowlist.sh || echo "deploy: warning: allowlist refresh failed; keeping the current rules" >&2
  rm -f /tmp/cs16-gh-allowlist.conf
fi
docker compose $compose_files $profiles pull || true
docker compose $compose_files $profiles up -d --build
docker compose $compose_files $profiles ps
REMOTE
echo "deploy: done"
