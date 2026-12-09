terraform {
  required_version = ">= 1.6.0"

  required_providers {
    cloudflare = {
      source = "cloudflare/cloudflare"
      # v4 line: cloudflare_record + cloudflare_zone data source. Pinned so a
      # provider major bump (v5 renames resources) never breaks a plan.
      version = "~> 4.40"
    }

    digitalocean = {
      source = "digitalocean/digitalocean"
      # Pinned to the 2.x line. 2.109.0 was current when this module was
      # authored (2026-12-06); the lock file pins the exact build.
      version = "~> 2.109"
    }
  }
}

provider "digitalocean" {
  # Token comes from TF_VAR_do_token only. Never put it in a tfvars file.
  # If null, the provider falls back to DIGITALOCEAN_TOKEN from the env.
  token = var.do_token
}

# Cloudflare manages the web zone (the worker serves the apex; this module
# points the api subdomain at the droplet). Token from TF_VAR_cloudflare_api_token
# only, never a tfvars file. Needs Zone:DNS:Edit on the zone.
provider "cloudflare" {
  api_token = var.cloudflare_api_token
}
