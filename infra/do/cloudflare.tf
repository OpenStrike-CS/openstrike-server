# Cloudflare DNS for the droplet backend.
#
# The web zone lives in Cloudflare and the Worker serves the apex
# (openstrikecs.com) as a custom domain, managed in the web repo's
# wrangler config. This module owns exactly one record: the api subdomain,
# pointed at the droplet's reserved IP.
#
# DNS-only (grey cloud), on purpose:
#   - Caddy on the droplet issues Let's Encrypt via HTTP-01, which a proxied
#     record would intercept.
#   - The game's UDP port already exposes the droplet IP, so proxying the api
#     subdomain hides nothing. Add an Origin cert + proxy later if the HTTP
#     side ever needs Cloudflare in front.
#
# The record points at the RESERVED IP, so rebuilding the droplet keeps DNS
# stable. Linked to digitalocean_reserved_ip.game — one apply builds the box
# and publishes its name.

data "cloudflare_zone" "web" {
  count = var.enable_cloudflare_dns ? 1 : 0
  name  = var.cloudflare_zone
}

resource "cloudflare_record" "api" {
  count   = var.enable_cloudflare_dns ? 1 : 0
  zone_id = data.cloudflare_zone.web[0].id
  name    = var.api_subdomain
  type    = "A"
  content = digitalocean_reserved_ip.game.ip_address
  proxied = false
  ttl     = 1 # auto
  comment = "OpenStrike backend origin (droplet reserved IP). Managed by Terraform."
}
