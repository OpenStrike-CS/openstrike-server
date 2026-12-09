#!/usr/bin/env bash
# Builds the v1 deploy bundle: the openstrike-server tree, tarred for the
# file provisioner in deploy.tf. The tarball has a single top-level dir, so
# deploy.tf's `tar --strip-components=1` lands the repo contents at
# /opt/cs16 (stack/docker-compose.yml, docker-compose.web.yml, api/, ...).
#
# Working-tree tar by default so local fixes ship before they are committed
# or the repo is pushed. git archive of a ref is used only when REPO_REF
# resolves to a commit AND USE_GIT=1, which CI will set once the repo is
# published.
#
# Usage: BUNDLE_OUT=tmp/deploy-bundle.tar.gz REPO_REF=main ./bundle.sh
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/../.." && pwd)"      # openstrike-server
base="$(basename "$repo_root")"
parent="$(cd "$repo_root/.." && pwd)"
out="${BUNDLE_OUT:-$here/tmp/deploy-bundle.tar.gz}"
ref="${REPO_REF:-main}"

mkdir -p "$(dirname "$out")"

if [ "${USE_GIT:-0}" = "1" ] &&
   git -C "$repo_root" rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1; then
  echo "bundle: git archive $ref from $repo_root"
  git -C "$repo_root" archive --format=tar --prefix="$base/" "$ref" | gzip -9 >"$out"
else
  echo "bundle: working tree from $repo_root"
  # The bundle never needs infra, git history, local run state, node modules
  # or the 296 MB web asset tree. The droplet builds images from api/ and the
  # stack; maps the server needs stay in.
  tar -C "$parent" \
    --exclude="$base/infra" \
    --exclude="$base/.git" \
    --exclude="$base/tmp" \
    --exclude="$base/.run" \
    --exclude="$base/web/node_modules" \
    --exclude='.DS_Store' \
    -czf "$out" "$base"
fi

echo "bundle: $(du -h "$out" | cut -f1) -> $out"
