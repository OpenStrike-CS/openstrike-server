# Ports of the composition root (see docs/architecture.md).
# Every infrastructure difference is expressed here; the W5 stack and the
# W12 hardening policy are never restated in this module.

variable "do_token" {
  description = "DigitalOcean API token. Pass via TF_VAR_do_token, never via tfvars."
  type        = string
  sensitive   = true
  default     = null
  nullable    = true
}

variable "region" {
  description = "DigitalOcean region slug. nyc3 (New York) is the default; DO has no Santiago region."
  type        = string
  default     = "nyc3"

  validation {
    condition     = can(regex("^[a-z]{3}[0-9]$", var.region))
    error_message = "region must look like a DO slug (nyc3, scl1, ams3, ...)."
  }
}

variable "size" {
  description = "Droplet size slug. amd64, 1 vCPU / 1 GiB is plenty for GoldSrc."
  type        = string
  default     = "s-1vcpu-1gb"

  validation {
    condition     = can(regex("^s-[0-9]+vcpu-[0-9]+gb(-amd|-intel)?$", var.size))
    error_message = "size must be a basic droplet slug such as s-1vcpu-1gb or s-1vcpu-2gb-amd."
  }
}

variable "image" {
  description = "Base image slug. Ubuntu 24.04 LTS; cloud-init installs docker."
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "droplet_name" {
  description = "Droplet hostname."
  type        = string
  default     = "cs16-game"
}

variable "game_port" {
  description = "UDP port the game server listens on (host and container)."
  type        = number
  default     = 27015

  validation {
    condition     = var.game_port > 1024 && var.game_port < 65536
    error_message = "game_port must be an unprivileged UDP port."
  }
}

variable "operator_ip" {
  description = "Operator public IP (or CIDR) allowed to reach ssh. Required."
  type        = string
  nullable    = false

  validation {
    condition     = can(cidrhost(var.operator_ip, 0)) || can(regex("^[0-9A-Fa-f:.]+$", var.operator_ip))
    error_message = "operator_ip must be an IPv4/IPv6 address or CIDR block."
  }
}

variable "ssh_key_ids" {
  description = "DigitalOcean SSH key IDs (fingerprint ids) installed on the droplet."
  type        = list(string)
  nullable    = false

  validation {
    condition     = length(var.ssh_key_ids) > 0
    error_message = "At least one ssh key id is required (doctl compute ssh-key list)."
  }
}

variable "ssh_private_key_path" {
  description = "Local private key used by the v1 provisioners. Set to null to use ssh-agent."
  type        = string
  default     = "~/.ssh/id_ed25519"
  nullable    = true
}

variable "rcon_password" {
  description = "RCON password written to the droplet's gitignored .env. Pass via TF_VAR_rcon_password."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = length(var.rcon_password) >= 24
    error_message = "rcon_password must be at least 24 characters (W12 hardening policy)."
  }
}

variable "enable_frp" {
  description = "Add the frps sidecar so this droplet can relay a home-hosted server."
  type        = bool
  default     = false
}

variable "frp_token" {
  description = "frps auth token. Required when enable_frp is true."
  type        = string
  sensitive   = true
  default     = ""
  nullable    = false

  validation {
    condition     = var.enable_frp ? length(var.frp_token) >= 16 : true
    error_message = "frp_token must be at least 16 characters when enable_frp is true."
  }
}

variable "enable_dns" {
  description = "Create an A record for this droplet in a DigitalOcean-managed domain."
  type        = bool
  default     = false
}

variable "domain" {
  description = "Domain already added to the DO account (e.g. example.com)."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = var.enable_dns ? can(regex("^[a-z0-9.-]+\\.[a-z]{2,}$", var.domain)) : true
    error_message = "domain must be a registered domain name when enable_dns is true."
  }
}

variable "dns_record_name" {
  description = "Record name inside the domain. '@' for apex, 'cs' for cs.example.com."
  type        = string
  default     = "cs"
}

variable "enable_backups" {
  description = "DO droplet backups (adds ~20% to the droplet price). Off for the smoke."
  type        = bool
  default     = false
}

variable "enable_monitoring" {
  description = "DO free agent-based monitoring."
  type        = bool
  default     = true
}

variable "enable_ipv6" {
  description = "Give the droplet an IPv6 address (firewall opens the game port on v6 too)."
  type        = bool
  default     = false
}

variable "existing_project_id" {
  description = "Use this existing DO project instead of creating one. Empty creates a project named project_name."
  type        = string
  default     = ""
}

variable "project_name" {
  description = "DO project the droplet is assigned to (created if missing, free)."
  type        = string
  default     = "cs16-hosting"
}

variable "tags" {
  description = "Tags applied to the droplet."
  type        = list(string)
  default     = ["cs16", "game", "self-hosted"]
}

variable "repo_ref" {
  description = "Git ref of this repo to deploy (v1 bundles that ref and ships it)."
  type        = string
  default     = "main"
}

# --- Public web (optional) -------------------------------------------------
# Empty web_domain keeps the droplet on the local-only stack: the web profile
# is not started, ports 80/443 stay closed, and ufw opens only the game port.

variable "web_domain" {
  description = "Public hostname for the web/TLS profile (e.g. play.example.com). Empty disables the web."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition = (
      var.web_domain == ""
      ? true
      : can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$", var.web_domain))
    )
    error_message = "web_domain must be a lowercase DNS name such as play.example.com, or empty."
  }
}

variable "web_port" {
  description = "Host TCP port Caddy publishes in domain mode. 443 is required for the default HTTPS URL."
  type        = number
  default     = 443

  validation {
    condition     = var.web_port >= 1 && var.web_port <= 65535 && !(var.web_domain != "" && var.web_port == 80)
    error_message = "web_port must be 1-65535 and must not be 80 (80 is reserved for the ACME HTTP-01 challenge)."
  }
}

variable "web_le_email" {
  description = "ACME account email for Let's Encrypt expiry notices. Optional but recommended in domain mode."
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition = (
      var.web_le_email == ""
      ? true
      : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.web_le_email))
    )
    error_message = "web_le_email must be a plain email address, or empty."
  }
}

# ---------------------------------------------------------------------------
# Cloudflare DNS (web zone). The apex is served by the Worker (managed in the
# web repo via wrangler); this module only points the api subdomain at the
# droplet so Caddy can issue TLS and the Worker can proxy /api and /ws to it.
# ---------------------------------------------------------------------------

variable "enable_cloudflare_dns" {
  description = "Create the api.<zone> A record in Cloudflare pointing at the reserved IP."
  type        = bool
  default     = false
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token with Zone:DNS:Edit on the web zone. From TF_VAR_cloudflare_api_token only; never a tfvars file."
  type        = string
  default     = ""
  sensitive   = true
}

variable "cloudflare_zone" {
  description = "The web zone name, e.g. openstrikecs.com. Required when enable_cloudflare_dns is true."
  type        = string
  default     = ""
}

variable "api_subdomain" {
  description = "Subdomain for the droplet backend inside the zone. 'api' -> api.<zone>."
  type        = string
  default     = "api"
}

# ---------------------------------------------------------------------------
# Game identity. Branding is config: another brand overrides these, nothing
# is baked into the image.
# ---------------------------------------------------------------------------
variable "cs16_hostname" {
  description = "Server name shown in the browser and A2S."
  type        = string
  default     = "OpenStrike-1"
}

variable "cs16_maxplayers" {
  description = "Max player slots."
  type        = number
  default     = 20
}

variable "cs16_bot_quota" {
  description = "Number of bots to fill with."
  type        = number
  default     = 10
}

variable "cs16_bot_prefix" {
  description = "Prefix prepended to every bot name."
  type        = string
  default     = "[BOT] "
}
