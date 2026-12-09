# OpenStrike — Deploy runbook

Standard recipe to stand up OpenStrike in production: the web on Cloudflare,
the API and the game servers on one DigitalOcean droplet, with room for
several game servers (MLA, MLB, ...) on the same box. Reuse it verbatim for
another brand (a different theme, etc.): same Terraform, same workflows, different
domain and theme.

## Architecture (B: edge web + droplet backend)

```
          openstrikecs.com  ──►  Cloudflare Worker  (edge: CDN, DDoS, cache)
                                   ├─ static: landing, play shell, themes
                                   └─ /api/*  /ws/*  /play/<heavy>  ──► proxy to origin
                                                                          │
                                 api.openstrikecs.com (DNS-only) ─────────┤
                                                                          ▼
                                      DigitalOcean droplet (45.55.124.216)
                                      ├─ caddy   :443   (TLS via Let's Encrypt)
                                      ├─ web     (Go API: /api, /ws relay, /play)
                                      ├─ rehlds-mla :27015 ┐
                                      ├─ rehlds-mlb :27016 ├─ game servers
                                      └─ rehlds-…   :270NN ┘
```

Why this shape:

- The browser only ever talks to `openstrikecs.com`. The worker serves the
  static shell from the edge and reverse-proxies `/api`, `/ws` and the heavy
  `/play` assets to the droplet. Same-origin, so the web ships no backend URL.
- **UDP is never proxied.** Cloudflare's free plan proxies HTTP/WS only; raw
  UDP needs Spectrum (enterprise). Native clients connect straight to the
  droplet IP on the game port. The droplet IP is public by necessity, so the
  `api` subdomain stays DNS-only (grey cloud): Let's Encrypt works directly
  and the worker reaches the origin without an extra hop. Proxy it later with
  a Cloudflare Origin cert only if you want to shield the HTTP side.

## Prerequisites

- `doctl` authenticated (`doctl auth token` yields the Terraform token).
- `terraform` >= 1.6.
- An SSH keypair uploaded to DigitalOcean; its id goes in `ssh_key_ids`.
- Cloudflare: `wrangler` logged into the account that owns the domain + R2.
- `terraform.tfvars` filled (gitignored). See `infra/do/terraform.tfvars`.

## 1. Provision the droplet (Terraform)

```
cd infra/do
export TF_VAR_do_token="$(doctl auth token)"
export TF_VAR_rcon_password="<24+ char secret>"
export TF_VAR_operator_ip="<your public IP>"
terraform init
terraform apply
```

This creates: the droplet, a reserved IP, the cloud firewall, and assigns
them to the DO project. Outputs give the reserved IP and the SSH command.

### Firewall: egress is mandatory

A DigitalOcean cloud firewall with inbound rules but **no outbound rules
denies all egress**. The symptom is brutal and silent: cloud-init hangs
forever fetching apt packages, docker never installs, and the deploy
provisioner fails with a useless exit code. `main.tf` ships explicit
`outbound_rule` blocks (tcp/udp/icmp to anywhere) for exactly this reason.
Never remove them.

Inbound is where least-privilege lives: SSH from the operator CIDR only, the
game UDP ports open to the world, and 80/443 only when `web_domain` is set.

## 2. Configure `.env` on the droplet

The game containers read `${CS16_*}` via compose interpolation from
`/opt/cs16/.env`; the API container reads `OPENSTRIKE_*` from the same file.
Terraform writes a base `.env` (rcon, ports, web vars). For a branded server
with bots it also needs the `CS16_*` block:

```
RCON_PASSWORD=<secret>
GAME_PORT=27015
CS16_HOSTNAME=OpenStrike-1
CS16_MAXPLAYERS=20
CS16_BOT_QUOTA=10
CS16_BOT_PREFIX=[BOT] 
CS16_LAN=0
CS16_RCON_PASSWORD=<secret>
CS16_PORT=27015
CS16_BIND_IP=0.0.0.0
```

`CS16_BIND_IP=0.0.0.0` and `CS16_LAN=0` make the server public; the default
`127.0.0.1` is loopback-only (local lab).

## 3. Bring up the stack

```
ssh root@<droplet>
cd /opt/cs16
# game server only:
docker compose -f stack/docker-compose.yml --profile public up -d --build
# full web stack (API + Caddy TLS + relay), needs web_domain in .env:
docker compose -f stack/docker-compose.yml -f docker-compose.web.yml \
  --profile web up -d --build
```

The first build pulls the engine via steamcmd and takes 10-20 min on a
2 vCPU / 2 GB droplet. Verify: `docker ps`, then an A2S query to
`<reserved-ip>:27015/udp`.

## 4. Multiple game servers on one droplet

One API, N game containers. Each `rehlds-<league>` runs on its own published
UDP port; the API lists them all in `OPENSTRIKE_SERVERS`:

```
OPENSTRIKE_SERVERS=MLA=rehlds-mla:27015,MLB=rehlds-mlb:27015
```

The relay reaches each container by name on the compose network. Open each
UDP port in the firewall (`game_ports` in `terraform.tfvars`) so native
clients can connect directly; browser players reach any server through the
one relay. RAM is the limit, not CPU: a GoldSrc dedicated server is light,
so a 2 GB box holds several.

## 5. DNS + the worker

- `openstrikecs.com` apex → Cloudflare Worker custom domain (remove any
  registrar parking A records first; leftover parking IPs cause a 525).
- `api.openstrikecs.com` → reserved IP, **DNS-only** (grey cloud).
- The worker proxies `/api`, `/ws`, `/play/<heavy>` to `api.openstrikecs.com`.
- Native clients use `<reserved-ip>:<game-port>/udp` directly.

## 6. CI/CD

- Web repo: push to `main` builds `dist/` and deploys the worker
  (`.github/workflows/deploy.yml`). Secrets: `CLOUDFLARE_API_TOKEN`,
  `CLOUDFLARE_ACCOUNT_ID`.
- Server repo: push to `main` ships to the droplet over SSH
  (`.github/workflows/deploy-backend.yml`). Secrets: `DROPLET_HOST`,
  `DEPLOY_SSH_KEY`. The deploy preserves `/opt/cs16/.env`.

## Reuse for another brand

New droplet via the same Terraform (new `droplet_name`, `web_domain`,
`project_name`), set `OPENSTRIKE_THEME=<brand>`, point `<brand>.com` the same
way. Nothing else changes.

## Gotchas we actually hit

- **No egress rule** → cloud-init stuck on apt, docker missing. Fixed by the
  outbound rules in `main.tf` (§1).
- **Terraform bundle cache**: `terraform_data.bundle` only rebuilt on a
  changed `repo_ref`, so a stale tarball shipped. Force a rebuild or ship the
  bundle manually with `infra/do/bundle.sh`.
- **ReHLDS engine must load Steam**: pin `REHLDS_SHA` to a stable release
  (BUILD 4341, `stack/versions.env`). Newer commits built an
  `engine_i486.so` that fails at load with `undefined symbol:
  SteamGameServer_Init` ("Unable to load engine, image is corrupt").
- **Maps come from our R2, never a third-party fastdl**: the server build
  fetches `maps-pack.tar.zst` (pinned in `versions.env`) and extracts it into
  `cstrike/maps`, so the full 26-map classic cycle passes the entrypoint
  preflight. The HLDS SteamCMD base install does not ship de_vegas /
  cs_thunder / as_tundra; without the pack the preflight FATALs.
- **Web container port**: `OPENSTRIKE_WEB_PORT` is the Caddy host port (443),
  interpolated from `.env` only. It must NOT be in the web container's
  env_file (`openstrike.env`): the Go API would bind it as its own listen
  port instead of 8080, which Caddy reverse-proxies to -> 502. Terraform keeps
  them split (`web_interp_lines` vs `web_env_lines`).
- **sv_lan**: `CS16_LAN=1`. The browser client (Xash3D FWGS) has no Steam
  ticket; `sv_lan 0` would demand Steam auth and reject it. Discovery is our
  own A2S server list, not the Steam master browser.
- **Provisioner hides errors**: the deploy `remote-exec` runs with a
  sensitive value, so its output is suppressed and failures show only
  "exited with status N". Reproduce the step over SSH to see the real error.
