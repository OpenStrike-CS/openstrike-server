# openstrike-web (Go)

Read-only HTTP surface for the deployment: the landing page, `/api/config`,
`/api/servers` (A2S_INFO probe of every configured server) and `/health`.
TLS terminates at Caddy; this process speaks plain HTTP on `:8080` inside the
compose network. Standard library only.

## Env (all of it, no other config source)

| Variable | Default | Meaning |
|---|---|---|
| `OPENSTRIKE_PRODUCT_NAME` | `Game Server` | display name |
| `OPENSTRIKE_LANDING_TITLE` | product name | hero heading |
| `OPENSTRIKE_LANDING_TAGLINE` | empty | one line of copy |
| `OPENSTRIKE_DOMAIN` | unset | public hostname, unset = local mode |
| `OPENSTRIKE_STATIC_DIR` | `/app/public` | directory holding `index.html` |
| `OPENSTRIKE_SERVERS` | `127.0.0.1:27815` | comma separated `host:port` to probe |
| `OPENSTRIKE_PUBLIC_HOST` | domain, else `localhost` | host in the connect string |
| `OPENSTRIKE_PUBLIC_PORT` | probed port | override the port in the connect string |
| `OPENSTRIKE_BIND` / `OPENSTRIKE_WEB_PORT` / `OPENSTRIKE_LE_EMAIL` | unset | consumed by compose/Caddy |

`OPENSTRIKE_SERVERS` entries are validated at startup: a malformed list fails
fast instead of silently showing an empty page. `/api/servers` returns both
`addr` (the internal probe target) and `connect` (what the landing shows),
so a compose name like `rehlds:27015` never reaches a visitor.

## Build, run, test (from this directory)

```sh
go build ./...
go vet ./...
go test -cover ./...
go run ./cmd/openstrike-web -addr :8080
```

Try it without a game server:

```sh
OPENSTRIKE_STATIC_DIR=$(pwd)/../../web/client/public OPENSTRIKE_SERVERS=127.0.0.1:27815 \
  go run ./cmd/openstrike-web -addr 127.0.0.1:8080
curl -s localhost:8080/api/servers   # status "down" is a valid answer
```

The image is built by `cs_server/docker-compose.web.yml` (context is the repo
root because the image also carries `web/client/public`):

```sh
docker build -f web/proxy/Dockerfile -t openstrike-web:local .
```

## Notes

- Coverage: `go test -cover ./...` reports 100% for `internal/config` and
  `internal/httpapi`, 97.1% for `internal/a2s` (unreachable UDP write/deadline
  error paths). Combined `internal/...` is 98.3%; `cmd/openstrike-web` is a
  thin `main` with no logic to test, so the module total reads ~94.6%.
- A2S: one `A2S_INFO` per server, one goroutine each, 1s deadline, optional
  challenge retry. Short or garbage replies are `status:"down"` with HTTP
  200, never an error response. GoldSrc (address-first, bots at the end) and
  Source-style (protocol byte, bots after maxplayers) `0x49` bodies both
  parse; a missing trailing bots byte counts as zero bots.
- Local browser on the host: the published port is loopback-only, so port
  forward first (`ssh -L 8443:127.0.0.1:8443 <guest>`) and open
  `https://localhost:8443` (self-signed warning is expected; Caddy's internal
  cert is issued for `localhost`, so `127.0.0.1` fails the SNI/cert check).
- Compose path: the web container probes from inside its own network
  namespace, so `OPENSTRIKE_SERVERS` must be reachable from there. Use the compose
  service and container port (`rehlds:27015`) when the game runs in this
  project; `127.0.0.1:27815` only works for a process on the same host
  namespace. This is the one place where the example file's default is not
  the container answer.
- Deviations from the design text, smallest first: the landing is
  `index.html` + `app.css` + `app.js` instead of one inline file, because
  `default-src 'self'` blocks inline script/style; the Caddyfile is one
  env-parameterized site block (`localhost` + `tls internal` locally, hostname
  + LE email publicly) instead of two literal blocks, since Caddy has no
  conditionals; the compose overlay publishes a loopback
  `${OPENSTRIKE_HTTP_PORT:-9080}` mapping because compose cannot publish a port
  conditionally (unused locally, `OPENSTRIKE_HTTP_PORT=80` on the droplet).
