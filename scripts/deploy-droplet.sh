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
trap 'rm -f "$bundle"' EXIT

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
docker compose $compose_files $profiles pull || true
docker compose $compose_files $profiles up -d --build
docker compose $compose_files $profiles ps
REMOTE
echo "deploy: done"
