# Composition root: wires the existing W5 compose stack and W12 hardening
# policy to DigitalOcean. No game knowledge lives here.

locals {
  operator_cidr = (
    can(cidrhost(var.operator_ip, 0))
    ? var.operator_ip
    : (strcontains(var.operator_ip, ":") ? "${var.operator_ip}/128" : "${var.operator_ip}/32")
  )

  # Web profile env. Written into both .env (compose interpolation) and
  # openstrike.env (the web profile's env_file) so local and droplet stay on the
  # same names. Only emitted when a domain is configured.
  # Container env_file (openstrike.env): read by the web (Go API) and caddy
  # containers. It MUST NOT carry OPENSTRIKE_WEB_PORT/OPENSTRIKE_BIND. The Go
  # API reads those as its own listen addr, so it would bind the Caddy host
  # port (443) instead of its fixed 8080, which Caddy reverse-proxies to -> 502.
  # Host-port vars live in web_interp_lines (.env, compose interpolation) only.
  web_env_lines = var.web_domain == "" ? [] : [
    "OPENSTRIKE_DOMAIN=${var.web_domain}",
    "OPENSTRIKE_LE_EMAIL=${var.web_le_email}",
    "OPENSTRIKE_SERVERS=${local.web_servers}",
  ]

  # Caddy host-port mapping. Interpolated by compose from .env only; never put
  # in the container env_file (see above).
  web_interp_lines = var.web_domain == "" ? [] : [
    "OPENSTRIKE_BIND=0.0.0.0",
    "OPENSTRIKE_WEB_PORT=${var.web_port}",
    "OPENSTRIKE_HTTP_PORT=80",
  ]

  # Env file consumed by the compose stack on the droplet. Written by the
  # deploy step, chmod 600, never committed. Base64 keeps arbitrary rcon
  # characters from breaking the remote shell.
  droplet_env = join("\n", compact(concat(
    [
      "RCON_PASSWORD=${var.rcon_password}",
      "GAME_PORT=${var.game_port}",
      var.enable_frp ? "FRP_TOKEN=${var.frp_token}" : "",
      # Game identity + bots. Public bind so native clients reach the reserved
      # IP. CS16_LAN=1 (no Steam master heartbeat, no Steam auth required):
      # lets the non-Steam browser client (Xash3D FWGS, no Steam ticket) connect
      # as well as native clients by direct IP. Discovery is our own A2S-probed
      # server list, not the Steam master browser, so the heartbeat is not
      # needed, and this drops an external runtime dependency. Branding is config.
      "CS16_HOSTNAME=${var.cs16_hostname}",
      "CS16_MAXPLAYERS=${var.cs16_maxplayers}",
      "CS16_BOT_QUOTA=${var.cs16_bot_quota}",
      "CS16_BOT_PREFIX=${var.cs16_bot_prefix}",
      "CS16_LAN=1",
      "CS16_BIND_IP=0.0.0.0",
      "CS16_PORT=27015",
      "CS16_RCON_PASSWORD=${var.rcon_password}",
    ],
    local.web_interp_lines,
  )))

  # Same block, standalone, for the web overlay's env_file.
  web_env = join("\n", local.web_env_lines)

  # The game service (stack/docker-compose.yml) always listens on 27015
  # inside its container. game_port only changes the host-side mapping, so
  # the web container probes the service name and the container port.
  web_servers = "OpenStrike-01=rehlds:27015"

  compose_profiles = join(" ", compact([
    "--profile public",
    var.enable_frp ? "--profile frp" : "",
    var.web_domain != "" ? "--profile web" : "",
  ]))
}

resource "digitalocean_droplet" "game" {
  name       = var.droplet_name
  region     = var.region
  size       = var.size
  image      = var.image
  ssh_keys   = var.ssh_key_ids
  ipv6       = var.enable_ipv6
  backups    = var.enable_backups
  monitoring = var.enable_monitoring
  tags       = var.tags

  user_data = templatefile("${path.module}/templates/cloud-init.yaml", {
    game_port     = var.game_port
    operator_cidr = local.operator_cidr
    web_domain    = var.web_domain
    web_port      = var.web_port
  })
}

# Stable public address across droplet rebuilds. The probe targets this IP.
resource "digitalocean_reserved_ip" "game" {
  region     = var.region
  droplet_id = digitalocean_droplet.game.id
}

# Least-privilege surface: ssh only from the operator, the game port over udp
# from the world. Nothing else inbound. Outbound stays unrestricted (the
# droplet needs apt, docker base images and steam/heartbeat traffic).
resource "digitalocean_firewall" "game" {
  name        = "${var.droplet_name}-fw"
  droplet_ids = [digitalocean_droplet.game.id]

  # Egress. A DigitalOcean firewall with no outbound rules denies ALL
  # egress, which silently breaks apt, docker pulls and steamcmd at boot:
  # cloud-init hangs fetching packages. Allow outbound so the droplet can
  # reach the internet; inbound is where the least-privilege surface lives.
  outbound_rule {
    protocol              = "tcp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "udp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  outbound_rule {
    protocol              = "icmp"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }

  inbound_rule {
    protocol         = "tcp"
    port_range       = "22"
    source_addresses = [local.operator_cidr]
  }

  # GitHub Actions deploys over SSH. The Actions runner pool publishes
  # thousands of granular CIDRs, far past the 50-rule cloud firewall limit,
  # so the edge stays open here and the droplet narrows it: an ipset of the
  # aggregated ranges (gh-allowlist.service, /etc/ipset-ghactions.conf)
  # accepts port 22 before ufw's default drop. The operator rule above still
  # holds. Refresh the ipset when CI fails to reach the droplet.
  inbound_rule {
    protocol         = "tcp"
    port_range       = "22"
    source_addresses = ["0.0.0.0/0"]
  }

  inbound_rule {
    protocol         = "udp"
    port_range       = tostring(var.game_port)
    source_addresses = ["0.0.0.0/0", "::/0"]
  }

  # Web/TLS. 443 is the public landing; 80 exists only so Let's Encrypt can
  # complete the HTTP-01 challenge on the origin. Both stay closed unless a
  # web_domain is configured. No new firewall resource: same droplet, same
  # least-privilege surface plus two ports.
  dynamic "inbound_rule" {
    for_each = var.web_domain == "" ? [] : [
      { port = "80" },
      { port = tostring(var.web_port) },
    ]

    content {
      protocol         = "tcp"
      port_range       = inbound_rule.value.port
      source_addresses = ["0.0.0.0/0", "::/0"]
    }
  }

  # enable_frp relays a home-hosted server through this droplet, which needs a
  # second inbound port (frps bind + relay). The firewall intentionally does
  # NOT open it: the v1 surface is ssh + game port only. A frp deployment
  # must add an explicitly reviewed rule before enable_frp is used in anger.
}

# Create a project only when no existing one is named. The operator may
# already have an "OpenStrike" project; point at it with existing_project_id
# so the droplet lands there instead of a duplicate.
resource "digitalocean_project" "this" {
  count       = var.existing_project_id == "" ? 1 : 0
  name        = var.project_name
  description = "OpenStrike self-hosted game server."
  purpose     = "Game Server"
  environment = "Production"
}

locals {
  project_id = var.existing_project_id != "" ? var.existing_project_id : digitalocean_project.this[0].id
}

resource "digitalocean_project_resources" "game" {
  project   = local.project_id
  resources = [digitalocean_droplet.game.urn]
}

# Optional DNS. The record points at the reserved IP, so a droplet rebuild
# does not invalidate clients' saved addresses.
resource "digitalocean_record" "game" {
  count = var.enable_dns ? 1 : 0

  domain = var.domain
  type   = "A"
  name   = var.dns_record_name
  value  = digitalocean_reserved_ip.game.ip_address
  ttl    = 300
}
