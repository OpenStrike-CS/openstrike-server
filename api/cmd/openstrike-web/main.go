// Command openstrike-web serves the landing page and the read-only JSON API.
//
// Everything comes from the environment (see openstrike.env.example).
// TLS terminates at the reverse proxy, never here.
package main

import (
	"flag"
	"log"
	"net"
	"net/http"
	"time"

	"openstrike/server-api/internal/config"
	"openstrike/server-api/internal/httpapi"
)

func main() {
	// Empty by default so the environment decides. Compose sets
	// OPENSTRIKE_BIND and OPENSTRIKE_WEB_PORT; the flag is for a one-off
	// run that wants to override both. A hardcoded ":8080" default here
	// silently ignored those variables, which is a confusing way to
	// find out your config is not being read.
	addr := flag.String("addr", "", "listen address, overriding OPENSTRIKE_BIND and OPENSTRIKE_WEB_PORT")
	flag.Parse()

	cfg, err := config.Load()
	if err != nil {
		log.Fatalf("openstrike-web: %v", err)
	}

	listen := *addr
	if listen == "" {
		listen = net.JoinHostPort(cfg.Bind, cfg.WebPort)
	}

	srv := &http.Server{
		Addr:              listen,
		Handler:           httpapi.New(cfg),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	log.Printf("openstrike-web: listening on %s (static=%s src=%s play=%s servers=%v domain=%q)",
		listen, cfg.StaticDir, cfg.SrcDir, cfg.PlayDir, cfg.Servers, cfg.Domain)
	if err := srv.ListenAndServe(); err != nil {
		log.Fatalf("openstrike-web: %v", err)
	}
}
