# v1 deploy: push the cs_server tree at var.repo_ref and bring the W5 stack
# up with docker compose. Provisioners are used on purpose (see tradeoff
# below); nothing here knows what the game is.

locals {
  bundle_path = "${path.module}/tmp/deploy-bundle.tar.gz"

  # The bundle extracts cs_server/ at /opt/cs16, so the stack keeps its
  # in-repo layout (stack/docker-compose.yml) and the web overlay sits at the
  # tree root. Both are passed explicitly so the compose project is the same
  # in local and droplet runs.
  compose_files = join(" ", compact([
    "-f stack/docker-compose.yml",
    var.web_domain != "" ? "-f docker-compose.web.yml" : "",
  ]))
  compose         = "docker compose ${local.compose_files} ${local.compose_profiles}"
  droplet_env_b64 = base64encode(local.droplet_env)
  web_env_b64     = base64encode(local.web_env)
}

# ---------------------------------------------------------------------------
# v1 -> v2 TRADEOFF (recorded here, not built):
#
# v1 (this file): the laptop tars cs_server/ at repo_ref, scps it over ssh
# and runs `compose up --build` on the droplet. Pros: zero registry, zero
# extra credentials, the pipeline is self-contained before the repo is
# published. Cons: the build happens on a 1 vCPU droplet, the artifact is
# "whatever the tarball contained" (H5 gate in probe.sh compensates), and
# redeploys need ssh access from the operator's machine.
#
# v2 (future): build the image once in CI, push to a container registry
# (GHCR or the DO registry), and let cloud-init pull the pinned digest. The
# provisioners disappear, deploy becomes `docker compose pull && up -d`, and
# the H5 artifact gate becomes a digest comparison with no ssh needed for the
# comparison itself. Deferred until the repo is published somewhere.
# ---------------------------------------------------------------------------

resource "terraform_data" "bundle" {
  # Rebuild when any bundled source file changes, not just when the ref does.
  # bundle.sh tars the working tree, so a content hash keeps the droplet in
  # sync with local edits without a manual ref bump (the old repo_ref-only
  # trigger shipped stale code). infra/ is excluded: it never ships.
  triggers_replace = {
    repo_ref = var.repo_ref
    sources = sha1(join("", [
      for f in fileset("${path.module}/../..", "{stack,api,scripts,amxx,amxx-src,web,privacy}/**") :
      filesha1("${path.module}/../../${f}")
    ]))
  }

  provisioner "local-exec" {
    working_dir = path.module
    environment = {
      BUNDLE_OUT = local.bundle_path
      REPO_REF   = var.repo_ref
    }
    command = "bash ./bundle.sh"
  }
}

resource "terraform_data" "deploy" {
  triggers_replace = {
    droplet_id  = digitalocean_droplet.game.id
    reserved_ip = digitalocean_reserved_ip.game.ip_address
    repo_ref    = var.repo_ref
    bundle      = terraform_data.bundle.id
    game_port   = var.game_port
    profiles    = local.compose_profiles
    # Web redeploy is env-only: changing the domain, port or ACME email must
    # rewrite .env and restart the web profile, not rebuild the droplet.
    web_domain   = var.web_domain
    web_port     = var.web_port
    web_le_email = var.web_le_email
    # Rotating the rcon password must redeploy the env file, not the droplet.
    rcon_hash = sha256(var.rcon_password)
    frp_hash  = var.enable_frp ? sha256(var.frp_token) : ""
  }

  connection {
    type        = "ssh"
    host        = digitalocean_droplet.game.ipv4_address
    user        = "root"
    agent       = true
    private_key = var.ssh_private_key_path == null ? null : file(pathexpand(var.ssh_private_key_path))
    timeout     = "20m"
  }

  provisioner "file" {
    source      = local.bundle_path
    destination = "/tmp/cs16-bundle.tar.gz"
  }

  provisioner "remote-exec" {
    inline = [
      "set -euo pipefail",
      "export DEBIAN_FRONTEND=noninteractive",
      "cloud-init status --wait >/dev/null 2>&1 || true",
      # cloud-init can report done before the docker package is usable, and a
      # slow boot must not fail the deploy. Poll until the daemon answers.
      "for i in $(seq 1 90); do command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && break; echo \"waiting for docker ($i/90)\"; sleep 10; done",
      "command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 || { echo 'FATAL: docker not available after 15m'; exit 1; }",
      "install -d -m 0755 /opt/cs16",
      "tar -xzf /tmp/cs16-bundle.tar.gz -C /opt/cs16 --strip-components=1",
      "test -f /opt/cs16/stack/docker-compose.yml || { echo 'FATAL: W5 compose stack missing in the bundle (cs_server/stack/docker-compose.yml)'; exit 1; }",
      var.web_domain != "" ? "test -f /opt/cs16/docker-compose.web.yml || { echo 'FATAL: web compose overlay missing in the bundle (cs_server/docker-compose.web.yml)'; exit 1; }" : "echo 'web: disabled (web_domain empty), local-only stack'",
      "printf '%s' '${local.droplet_env_b64}' | base64 --decode > /opt/cs16/.env",
      "chmod 600 /opt/cs16/.env",
      var.web_domain != "" ? "printf '%s' '${local.web_env_b64}' | base64 --decode > /opt/cs16/openstrike.env && chmod 600 /opt/cs16/openstrike.env" : "rm -f /opt/cs16/openstrike.env",
      "cd /opt/cs16",
      "${local.compose} pull || true",
      "${local.compose} up -d --build",
      "rm -f /tmp/cs16-bundle.tar.gz",
      "${local.compose} ps",
    ]
  }

  depends_on = [
    digitalocean_reserved_ip.game,
    terraform_data.bundle,
  ]
}
