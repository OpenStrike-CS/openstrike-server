// Package config reads the web deployment's identity from the environment.
//
// Nothing user-facing is compiled in: product name, landing copy, domain
// and the probed server list all come from OPENSTRIKE_* variables
// (12-factor).
package config

import (
	"errors"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
)

// Defaults are neutral placeholders. The real values live in openstrike.env.
const (
	DefaultProductName = "Game Server"
	DefaultStaticDir   = "/app/public"
	DefaultWebPort     = "8443"
	DefaultBind        = "127.0.0.1"
	DefaultPlayDir     = "/app/play"
	DefaultStatsDB     = "/data/stats.db"
	DefaultServers     = "127.0.0.1:27815"
	// DefaultPublicHost is the host a native client dials in local mode.
	DefaultPublicHost = "localhost"
)

// Config is the resolved runtime configuration for one deployment.
type Config struct {
	// ProductName is the display name of the space.
	ProductName string
	// LandingTitle and LandingTagline are the landing copy.
	LandingTitle   string
	LandingTagline string
	// Domain is the public hostname. Empty means local mode.
	Domain string
	// StaticDir is the directory holding the landing assets.
	StaticDir string
	// PlayDir is the browser client tree (/play): engine wasm, side modules
	// and the game data zip. Missing means the browser client is not
	// installed on this deployment.
	PlayDir string
	// Theme names the directory under public/themes/ the pages load.
	// Empty leaves whatever the HTML already says, which is "default".
	// A deployment sets this instead of editing index.html, because
	// editing a file in the repo you cloned is how you lose your
	// changes on the next pull.
	Theme string
	// SrcDir serves the browser's ES module graph at /src/. It lives
	// outside the static root because the layer split in
	// openstrike-web is organised around it. Empty disables the route,
	// which is what a deployment serving a bundled build wants.
	SrcDir string
	// StatsDBPath is the SQLite file backing the ranking store. On a
	// read-only container it must point at a writable mounted volume
	// (/data/stats.db). Empty disables persistence: ranking serves empty.
	StatsDBPath string
	// Servers is the list of servers probed over A2S_INFO.
	Servers []ServerSpec
	// PublicHost is the host the landing tells native clients to dial.
	// Defaults to Domain when set, else "localhost". The probed entry is an
	// internal compose name (rehlds:27015); never show it to a visitor.
	PublicHost string
	// PublicPort overrides the published game port in the connect string.
	// Empty keeps the port of each probed entry, which matches the stack's
	// 1:1 host/container port convention.
	PublicPort string
	// Bind/WebPort/LEEmail are consumed by the compose/TLS layer, exposed
	// here so the manifest and the web agree on one source of truth.
	Bind    string
	WebPort string
	LEEmail string
}

// LocalMode reports whether the deployment runs without a public domain.
func (c Config) LocalMode() bool { return c.Domain == "" }

// Load resolves the configuration from the process environment.
func Load() (Config, error) { return LoadFrom(os.Getenv) }

// LoadFrom resolves the configuration from lookup, which makes the parsing
// testable without mutating the process environment.
func LoadFrom(lookup func(string) string) (Config, error) {
	if lookup == nil {
		return Config{}, errors.New("config: nil lookup")
	}
	// Every variable is read under the OPENSTRIKE_ prefix.
	raw := func(key string) string {
		return strings.TrimSpace(lookup("OPENSTRIKE_" + key))
	}
	get := func(key, fallback string) string {
		if v := raw(key); v != "" {
			return v
		}
		return fallback
	}

	cfg := Config{
		ProductName:    get("PRODUCT_NAME", DefaultProductName),
		Domain:         raw("DOMAIN"),
		StaticDir:      get("STATIC_DIR", DefaultStaticDir),
		PlayDir:        get("PLAY_DIR", DefaultPlayDir),
		SrcDir:         raw("SRC_DIR"),
		StatsDBPath:    get("STATS_DB", DefaultStatsDB),
		Theme:          raw("THEME"),
		Bind:           get("BIND", DefaultBind),
		WebPort:        get("WEB_PORT", DefaultWebPort),
		LEEmail:        raw("LE_EMAIL"),
		LandingTitle:   raw("LANDING_TITLE"),
		LandingTagline: raw("LANDING_TAGLINE"),
		PublicPort:     raw("PUBLIC_PORT"),
	}
	cfg.PublicHost = raw("PUBLIC_HOST")
	// The theme name becomes a path segment and an HTML attribute
	// value. Validate it here, once, so neither the file server nor
	// the page rewriter has to wonder: letters, digits, dash and
	// underscore only. No dot, so no ".." and no hidden file; no
	// quote, so nothing can close the attribute and open another.
	if cfg.Theme != "" && !validTheme(cfg.Theme) {
		return Config{}, fmt.Errorf(
			"config: THEME %q must be [a-zA-Z0-9_-]+ (it is a directory name under public/themes/)",
			cfg.Theme)
	}

	if cfg.PublicHost == "" {
		cfg.PublicHost = cfg.Domain
	}
	if cfg.PublicHost == "" {
		cfg.PublicHost = DefaultPublicHost
	}
	if cfg.LandingTitle == "" {
		cfg.LandingTitle = cfg.ProductName
	}

	servers, err := ParseServers(raw("SERVERS"))
	if err != nil {
		return Config{}, err
	}
	cfg.Servers = servers

	if cfg.Domain != "" {
		if err := ValidateDomain(cfg.Domain); err != nil {
			return Config{}, err
		}
	}
	if _, err := strconv.Atoi(cfg.WebPort); err != nil {
		// Ports consumed by compose are validated by compose, but a typo
		// here would silently break the local URL. Fail early.
		return Config{}, fmt.Errorf("config: WEB_PORT %q is not a number", cfg.WebPort)
	}
	if cfg.PublicPort != "" {
		n, err := strconv.Atoi(cfg.PublicPort)
		if err != nil || n < 1 || n > 65535 {
			return Config{}, fmt.Errorf("config: PUBLIC_PORT %q is not a valid port", cfg.PublicPort)
		}
	}
	return cfg, nil
}

// PlayAddr turns a probed entry (an internal compose name, e.g.
// rehlds:27015) into the address a visitor can dial: the public host plus
// the entry's own ConnectPort override, the deployment-wide PublicPort
// override, or the probed port.
func (c Config) PlayAddr(spec ServerSpec) string {
	_, probedPort, err := net.SplitHostPort(spec.Addr)
	if err != nil {
		return spec.Addr
	}
	port := probedPort
	if spec.ConnectPort != "" {
		port = spec.ConnectPort
	} else if c.PublicPort != "" {
		port = c.PublicPort
	}
	if c.PublicHost == "" {
		return net.JoinHostPort(DefaultPublicHost, port)
	}
	return net.JoinHostPort(c.PublicHost, port)
}

// ServerSpec is one probed server. Name is the short league code the
// landing shows (MLB, MLA, ...); it is optional and falls back to the addr.
// ConnectPort is the visitor-facing port when the probe target is the
// container port (fleet: probe rehlds:27015, publish 27815); empty keeps
// the probed port or the global PublicPort override.
type ServerSpec struct {
	Name        string
	Addr        string
	ConnectPort string
}

// ParseServers splits a comma-separated list of entries into specs. An entry
// is "host:port", "NAME=host:port" or "NAME=host:port>publicport": the
// optional name is what lets the landing show MLB/MLA/MLC/MCO, and the
// optional public port is what the landing shows when the probe target is
// the container port while visitors dial a mapped one. Whitespace is
// trimmed, empty entries dropped, anything malformed rejected.
func ParseServers(raw string) ([]ServerSpec, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		raw = DefaultServers
	}
	out := make([]ServerSpec, 0, strings.Count(raw, ",")+1)
	for _, entry := range strings.Split(raw, ",") {
		entry = strings.TrimSpace(entry)
		if entry == "" {
			continue
		}
		name := ""
		if i := strings.IndexByte(entry, '='); i >= 0 {
			name = strings.TrimSpace(entry[:i])
			entry = strings.TrimSpace(entry[i+1:])
			if !validName(name) {
				return nil, fmt.Errorf("config: SERVERS name %q is not a short code", name)
			}
		}
		connectPort := ""
		if i := strings.IndexByte(entry, '>'); i >= 0 {
			connectPort = strings.TrimSpace(entry[i+1:])
			entry = strings.TrimSpace(entry[:i])
			n, err := strconv.Atoi(connectPort)
			if err != nil || n < 1 || n > 65535 {
				return nil, fmt.Errorf("config: SERVERS public port %q is invalid", connectPort)
			}
		}
		host, port, err := net.SplitHostPort(entry)
		if err != nil {
			return nil, fmt.Errorf("config: SERVERS entry %q: %w", entry, err)
		}
		if host == "" {
			return nil, fmt.Errorf("config: SERVERS entry %q has no host", entry)
		}
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 {
			return nil, fmt.Errorf("config: SERVERS entry %q has an invalid port", entry)
		}
		out = append(out, ServerSpec{Name: name, Addr: entry, ConnectPort: connectPort})
	}
	if len(out) == 0 {
		return nil, errors.New("config: SERVERS has no usable entries")
	}
	return out, nil
}

// validName keeps the code a safe, short label: letters, digits, dash, one
// to sixteen characters. It ends up as textContent, never as a selector.
// validTheme accepts a single safe directory name and nothing else.
func validTheme(name string) bool {
	if name == "" || len(name) > 32 {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
		default:
			return false
		}
	}
	return true
}

func validName(name string) bool {
	if name == "" || len(name) > 16 {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '-', r == '_':
		default:
			return false
		}
	}
	return true
}

// ValidateDomain rejects hostnames that would make Caddy's site address
// ambiguous (spaces, schemes, ports, paths).
func ValidateDomain(domain string) error {
	if strings.ContainsAny(domain, " \t/\\:") {
		return fmt.Errorf("config: DOMAIN %q must be a bare hostname", domain)
	}
	if strings.HasPrefix(domain, ".") || strings.HasSuffix(domain, ".") || !strings.Contains(domain, ".") {
		return fmt.Errorf("config: DOMAIN %q must be a fully qualified hostname", domain)
	}
	return nil
}
