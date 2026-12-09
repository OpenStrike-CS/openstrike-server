---
name: openstrike-deploy
description: Stand up or extend OpenStrike in production — the Cloudflare worker web plus the DigitalOcean droplet that runs the API and one or more game servers (e.g. MLA, MLB). Use to provision a droplet, bring the stack up, add a game server, wire DNS, or reuse the recipe for another brand/theme.
---

# openstrike-deploy

Production topology is **B**: static web at the Cloudflare edge, API and game
servers on one droplet. The browser only ever talks to the public domain; the
worker reverse-proxies `/api`, `/ws` and heavy `/play` assets to the droplet.
UDP (the game) is never proxied — native clients hit the droplet IP directly.

The authoritative runbook with the full procedure and every trap lives in this
repo: **`docs/DEPLOY.md`**. Read it before changing infra. This skill is the
quick operating contract.

Branding is a theme, not a repo: a use case like "OpenStrike" is just
`OPENSTRIKE_THEME=your-theme` over the same stack. There is no separate codebase.

## Hard rules

- **`terraform apply` and any spend need the operator's explicit OK.** Never
  apply on your own.
- **Egress is mandatory.** A DigitalOcean firewall with no outbound rules
  denies all egress: cloud-init hangs on apt, docker never installs, the
  deploy fails with a bare exit code. `infra/do/main.tf` ships tcp/udp/icmp
  outbound rules. Never drop them.
- **UDP stays direct.** Cloudflare free proxies HTTP/WS only. The `api`
  subdomain is DNS-only (grey cloud) so Let's Encrypt works and the worker
  reaches the origin cleanly.

## Provision (operator-gated)

```
cd infra/do
export TF_VAR_do_token="$(doctl auth token)"
export TF_VAR_rcon_password="<24+ chars>"
export TF_VAR_operator_ip="<your IP>"
terraform apply          # only after the operator says go
```

Outputs give the reserved IP and SSH command.

## Bring the stack up

On the droplet, `/opt/cs16/.env` holds `CS16_*` (game) and `OPENSTRIKE_*`
(API). For a public branded server set `CS16_BIND_IP=0.0.0.0`, `CS16_LAN=0`,
`CS16_BOT_QUOTA`, `CS16_BOT_PREFIX=[BOT] `.

```
cd /opt/cs16
docker compose -f stack/docker-compose.yml --profile public up -d --build      # game only
docker compose -f stack/docker-compose.yml -f docker-compose.web.yml \
  --profile web up -d --build                                                   # + API + Caddy
```

First build pulls the engine via steamcmd: 10-20 min on 2 vCPU / 2 GB. The
rehlds image needs `stack/hlds/.keep` present (the `local-hlds` stage copies
it) even in steamcmd mode. Verify with `docker ps` and an A2S query to
`<reserved-ip>:<port>/udp`.

## Add a game server (MLA, MLB, ...)

One API, N `rehlds-<league>` containers, each on its own UDP port. The API
lists them in `OPENSTRIKE_SERVERS=MLA=rehlds-mla:27015,MLB=rehlds-mlb:27015`;
the relay reaches each by container name. Open each UDP port in the firewall.
RAM is the limit, not CPU — a GoldSrc server is light.

## DNS + worker

- apex domain → worker custom domain (remove registrar parking A records
  first, or you get a 525).
- `api.<domain>` → reserved IP, DNS-only.
- worker proxies `/api`, `/ws`, `/play/<heavy>` to the api subdomain.

## Reuse for another brand

Same Terraform (new `droplet_name`, `web_domain`, `project_name`), set
`OPENSTRIKE_THEME=<brand>`, point `<brand>.com` the same way. Nothing else
changes.

## When the deploy "fails with status N"

The deploy `remote-exec` runs with a sensitive value, so Terraform suppresses
its output. Reproduce the failing step over SSH to see the real error; don't
guess from the exit code.
