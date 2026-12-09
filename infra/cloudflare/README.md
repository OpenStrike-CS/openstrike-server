# Cloudflare DNS for the CS16 droplet

`dns.sh` points a hostname at the droplet's reserved IP. It creates the
record on the first run and updates the address later, so a droplet rebuild
does not break saved client addresses.

## Prerequisites

1. The domain is already a zone in the Cloudflare account.
2. An API token scoped to `Zone:DNS:Edit` for that zone only. Create it at
   Cloudflare dashboard -> My Profile -> API Tokens.
3. The reserved IP:

   ```sh
   cd cs_server/infra/do
   terraform output -raw ipv4
   ```

The token belongs in the environment. Never put it in a file inside this
repo, a tfvars file, a Terraform state file or a shell history. `dns.sh`
reads it from `CF_API_TOKEN` and never prints it.

## Usage

```sh
export CF_API_TOKEN="$(cat ~/.config/cf/cs16.token)"   # chmod 600
export CF_ZONE="example.com"
export CF_RECORD="play"                                # or @ for the apex
export CF_CONTENT="203.0.113.10"                       # terraform output ipv4

./dns.sh --dry-run    # prints the planned calls, sends nothing
./dns.sh              # creates or updates the record
```

Optional variables:

| Variable | Default | Meaning |
|---|---|---|
| `CF_PROXIED` | `false` | Gray cloud (`false`) or orange cloud (`true`). |
| `CF_TTL` | `300` | Record TTL in seconds, 60 to 86400. |

The script picks `A` or `AAAA` from `CF_CONTENT`. When `enable_ipv6 = true`
in Terraform, add a second record with the droplet's IPv6 address and
`CF_RECORD` unchanged, because A and AAAA records can share a name.

Verify after the run:

```sh
dig +short play.example.com
curl -sI https://play.example.com/
```

## Keep it DNS-only (gray cloud)

Leave `CF_PROXIED=false`. Both services on this droplet need it.

**The game port is UDP 27015.** Cloudflare's proxy handles HTTP and HTTPS on
its standard ports. It does not forward arbitrary UDP for a proxied DNS
record. Spectrum can forward UDP, but it is a paid enterprise product and is
out of scope here. A gray-clouded record resolves straight to the reserved
IP, so `DOMAIN:27015/udp` reaches the droplet.

**Let's Encrypt HTTP-01 needs a reachable origin.** With an orange cloud,
Cloudflare answers port 80 and 443 at its edge and the origin never sees the
ACME challenge, so Caddy cannot finish HTTP-01. If proxying is wanted later,
switch Caddy to DNS-01 with a Cloudflare API token, or install a Cloudflare
origin certificate. Orange-clouding 443 without one of those breaks TLS.

The same constraint applies to the SSH port and to the terraform deploy.
Keep the record gray and connect to the droplet address for administration.

## Scope

This script only writes one DNS record. Terraform does not manage Cloudflare
records, so `terraform destroy` leaves the record alone. Delete it with the
Cloudflare dashboard when the droplet is gone, or keep it if a new droplet
will reuse the reserved IP.

## Token hygiene

- Scope the token to one zone and DNS edit.
- Export it in the shell, do not commit it.
- Rotate it if it ever lands in a transcript, a log or a git object.
- The repo's `make secret-scan` looks for DigitalOcean and game-server
  secrets. It does not know `CF_API_TOKEN`, so keep that one out of files
  yourself.
