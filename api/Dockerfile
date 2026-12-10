# The API image: the Go binary and nothing else.
#
#   docker build -f api/Dockerfile -t openstrike-api:local api/
#
# The landing, the themes and the module graph are NOT baked in. They
# belong to openstrike-web, which is a separate repository with its own
# release cadence, and a web change should not need an API rebuild.
# Compose mounts them; see docker-compose.e2e.yml.

FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY . ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" \
      -o /out/openstrike-web ./cmd/openstrike-web

FROM alpine:3.22
WORKDIR /app
RUN addgroup -g 10002 -S web && adduser -u 10002 -S -G web web
COPY --from=build /out/openstrike-web /app/openstrike-web

# Where the mounts land. Empty directories in the image: the content
# comes from outside, and a deployment that forgets to mount gets an
# empty page rather than a stale one baked in months ago.
#
# /data is the ranking store's mount point. Creating it owned by web lets
# a fresh stats_data volume inherit that ownership: the container runs
# read-only as uid 10002, and a root-owned volume would fail the SQLite
# open with SQLITE_CANTOPEN.
RUN mkdir -p /app/public /app/src /app/play /data && chown -R web:web /app /data
ENV OPENSTRIKE_STATIC_DIR=/app/public \
    OPENSTRIKE_SRC_DIR=/app/src \
    OPENSTRIKE_PLAY_DIR=/app/play \
    OPENSTRIKE_BIND=0.0.0.0 \
    OPENSTRIKE_WEB_PORT=8080
EXPOSE 8080
USER web
ENTRYPOINT ["/app/openstrike-web"]
