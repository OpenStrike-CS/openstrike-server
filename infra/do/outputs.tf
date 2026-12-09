# Outputs are the outward ports of the composition root: everything the
# operator (or a future skill) needs, no internals.

output "ipv4" {
  description = "Reserved IPv4 clients connect to (stable across rebuilds)."
  value       = digitalocean_reserved_ip.game.ip_address
}

output "droplet_ipv4" {
  description = "The droplet's own public IPv4 (bypasses the reserved IP)."
  value       = digitalocean_droplet.game.ipv4_address
}

output "ipv6" {
  description = "Droplet IPv6 address, empty when enable_ipv6 is false."
  value       = var.enable_ipv6 ? digitalocean_droplet.game.ipv6_address : ""
}

output "ssh_command" {
  description = "Ready-to-paste ssh command."
  value       = "ssh root@${digitalocean_droplet.game.ipv4_address}"
}

output "probe_command" {
  description = "A2S probe against the reserved IP (H5 gate runs in make probe)."
  value       = "make probe   # target ${digitalocean_reserved_ip.game.ip_address}:${var.game_port}/udp"
}

output "connect_address" {
  description = "What a player types in the client console: connect <ipv4>:<port>."
  value       = "${digitalocean_reserved_ip.game.ip_address}:${var.game_port}"
}

output "project_id" {
  description = "DO project holding the droplet."
  value       = local.project_id
}

output "dns_fqdn" {
  description = "DNS name when enable_dns is true."
  value       = var.enable_dns ? "${var.dns_record_name}.${var.domain}" : ""
}

output "web_url" {
  description = "Public web URL when web_domain is set; empty when the web profile is off."
  value       = var.web_domain == "" ? "" : "https://${var.web_domain}"
}

output "web_ports" {
  description = "Inbound TCP ports opened for the web profile (empty when web_domain is empty)."
  value       = var.web_domain == "" ? [] : [80, var.web_port]
}

output "api_fqdn" {
  description = "Backend origin FQDN (empty unless Cloudflare DNS is enabled)."
  value       = var.enable_cloudflare_dns ? "${var.api_subdomain}.${var.cloudflare_zone}" : ""
}
