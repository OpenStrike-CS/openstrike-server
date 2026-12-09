# openstrike-server

Private. The game servers, the API behind the site, and the
infrastructure that runs them.

```
stack/     the game server images, compose files, configs
replica/   a pinned replication of the production stack, for the lab
api/       the Go service: A2S queries, the server list, the WS relay
infra/     Terraform for the droplets, and the DNS script
privacy/   the audit that checks what the stack logs
amxx-src/  server plugins
```

## Private, but written as if public

Opening this later should be a visibility flip, not a rewrite. So:

- **No secret is in the tree, and none is going in.** Every one comes
  from the environment. `server.cfg` has a comment where the rcon
  password would go, saying not to put it there: with no
  `rcon_password` set, the engine rejects every rcon attempt, which is
  the safe default and the one we ship.
- No hostnames or addresses belonging to anyone else.
- No game content. The trees under `hlds/` are fetched at build time
  and gitignored.
- English everywhere.

## Running the lab

```sh
cd stack && docker compose up
```

`replica/` is a pinned copy of what production runs, which is what
campaigns and load tests go against. Never production.

Pins live in `versions.env` as commit SHAs rather than branches or
tags, so a rebuild in a different month produces the same code.

## The API

Go, no framework. `api/internal/a2s` speaks the query protocol,
`api/internal/wsrelay` carries one UDP datagram per binary WebSocket
frame and pins the real server, `api/internal/httpapi` serves the
server list the site reads.

```sh
cd api && go test ./...
```

## Infrastructure

Terraform under `infra/do`. **`terraform apply` spends money and needs
the operator's explicit approval every time.** Not a policy an agent
can decide it has satisfied.
