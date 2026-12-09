# Working in this repo

## Hard rules

**`terraform apply` needs the operator's explicit approval, every
time.** It spends money and it changes live infrastructure. A task
file saying to deploy is not that approval. Ask, and wait.

**Campaigns go against `replica/`, never production.** Fuzzing,
sweeps and load tests run in the local lab against the pinned
replication. Production is where people are playing.

**No secret enters the tree.** Not in a config, not in a compose file,
not in a comment, not in a test fixture, not "temporarily". Every one
comes from the environment.

**No game content.** The `hlds/` trees are fetched at build time and
gitignored. They are Valve's.

## Before committing

```sh
cd api && go test ./... && go vet ./...
```

Check what you are about to add:

```sh
git diff --cached --name-only | grep -E '\.(so|bsp|wad|mdl|tfstate)$'
```

Empty, or you are about to commit something that does not belong.
That list is in `.gitignore` already; this is the second look.

## Written as if public

This repo is private today and the intent is to open it. That only
works if it is written that way from the start, so treat every file as
though a stranger will read it next week. Opening it should be a
setting, not a cleanup.
