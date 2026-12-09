package config

import (
	"strings"
	"testing"
)

func envFrom(m map[string]string) func(string) string {
	return func(key string) string { return m[key] }
}

func TestLoadDefaults(t *testing.T) {
	cfg, err := LoadFrom(envFrom(nil))
	if err != nil {
		t.Fatalf("LoadFrom: %v", err)
	}
	if cfg.ProductName != DefaultProductName {
		t.Fatalf("ProductName = %q", cfg.ProductName)
	}
	if !cfg.LocalMode() {
		t.Fatalf("LocalMode = false with empty domain")
	}
	if cfg.StaticDir != DefaultStaticDir {
		t.Fatalf("StaticDir = %q", cfg.StaticDir)
	}
	if cfg.Bind != DefaultBind || cfg.WebPort != DefaultWebPort {
		t.Fatalf("bind/port = %q/%q", cfg.Bind, cfg.WebPort)
	}
	if len(cfg.Servers) != 1 || cfg.Servers[0].Addr != DefaultServers || cfg.Servers[0].Name != "" {
		t.Fatalf("Servers = %v", cfg.Servers)
	}
	if cfg.LandingTitle != DefaultProductName {
		t.Fatalf("LandingTitle fallback = %q", cfg.LandingTitle)
	}
	if cfg.LandingTagline != "" {
		t.Fatalf("LandingTagline = %q", cfg.LandingTagline)
	}
	if cfg.PublicHost != DefaultPublicHost || cfg.PublicPort != "" {
		t.Fatalf("PublicHost/Port = %q/%q", cfg.PublicHost, cfg.PublicPort)
	}
	if got := cfg.PlayAddr(ServerSpec{Addr: "rehlds:27015"}); got != "localhost:27015" {
		t.Fatalf("PlayAddr = %q", got)
	}
}

func TestLoadOverrides(t *testing.T) {
	cfg, err := LoadFrom(envFrom(map[string]string{
		"OPENSTRIKE_PRODUCT_NAME":    "  Test Space  ",
		"OPENSTRIKE_LANDING_TITLE":   "  Welcome  ",
		"OPENSTRIKE_LANDING_TAGLINE": "  drop in  ",
		"OPENSTRIKE_DOMAIN":          "play.example.com",
		"OPENSTRIKE_STATIC_DIR":  "/srv/public",
		"OPENSTRIKE_BIND":            "0.0.0.0",
		"OPENSTRIKE_WEB_PORT":    "443",
		"OPENSTRIKE_LE_EMAIL":        "ops@example.com",
		"OPENSTRIKE_SERVERS":         " game:27015 , alt:27016 ,, ",
	}))
	if err != nil {
		t.Fatalf("LoadFrom: %v", err)
	}
	if cfg.ProductName != "Test Space" {
		t.Fatalf("ProductName = %q", cfg.ProductName)
	}
	if cfg.Domain != "play.example.com" || cfg.LocalMode() {
		t.Fatalf("Domain = %q LocalMode=%v", cfg.Domain, cfg.LocalMode())
	}
	if cfg.StaticDir != "/srv/public" || cfg.Bind != "0.0.0.0" || cfg.WebPort != "443" {
		t.Fatalf("static/bind/port = %q/%q/%q", cfg.StaticDir, cfg.Bind, cfg.WebPort)
	}
	if len(cfg.Servers) != 2 || cfg.Servers[0].Addr != "game:27015" || cfg.Servers[1].Addr != "alt:27016" {
		t.Fatalf("Servers = %v", cfg.Servers)
	}
	if cfg.Servers[0].Name != "" {
		t.Fatalf("unnamed entry got a name: %v", cfg.Servers[0])
	}
	if cfg.LEEmail != "ops@example.com" || cfg.LandingTitle != "Welcome" || cfg.LandingTagline != "drop in" {
		t.Fatalf("email/title/tagline = %q/%q/%q", cfg.LEEmail, cfg.LandingTitle, cfg.LandingTagline)
	}
	// The public host defaults to the domain: a visitor must never see the
	// internal compose name.
	if cfg.PublicHost != "play.example.com" {
		t.Fatalf("PublicHost = %q", cfg.PublicHost)
	}
	if got := cfg.PlayAddr(ServerSpec{Addr: "game:27015"}); got != "play.example.com:27015" {
		t.Fatalf("PlayAddr = %q", got)
	}
}

func TestLoadPublicAddr(t *testing.T) {
	cfg, err := LoadFrom(envFrom(map[string]string{
		"OPENSTRIKE_DOMAIN":      "play.example.com",
		"OPENSTRIKE_PUBLIC_HOST": "  cs.example.net  ",
		"OPENSTRIKE_PUBLIC_PORT": "27016",
	}))
	if err != nil {
		t.Fatalf("LoadFrom: %v", err)
	}
	if cfg.PublicHost != "cs.example.net" || cfg.PublicPort != "27016" {
		t.Fatalf("PublicHost/Port = %q/%q", cfg.PublicHost, cfg.PublicPort)
	}
	if got := cfg.PlayAddr(ServerSpec{Addr: "game:27015"}); got != "cs.example.net:27016" {
		t.Fatalf("PlayAddr = %q", got)
	}
	// A malformed probed entry passes through untouched instead of panicking.
	if got := cfg.PlayAddr(ServerSpec{Addr: "not-a-hostport"}); got != "not-a-hostport" {
		t.Fatalf("PlayAddr passthrough = %q", got)
	}
}

func TestParseServersPublicPort(t *testing.T) {
	specs, err := ParseServers(" MLB=rehlds:27015>27815 , MLA=mla:27015>27816 ")
	if err != nil {
		t.Fatalf("ParseServers: %v", err)
	}
	if len(specs) != 2 {
		t.Fatalf("specs = %v", specs)
	}
	if specs[0].Addr != "rehlds:27015" || specs[0].ConnectPort != "27815" || specs[0].Name != "MLB" {
		t.Fatalf("spec[0] = %+v", specs[0])
	}
	if specs[1].ConnectPort != "27816" {
		t.Fatalf("spec[1] = %+v", specs[1])
	}
	// A per-entry port wins over the global OPENSTRIKE_PUBLIC_PORT default.
	cfg, err := LoadFrom(envFrom(map[string]string{
		"OPENSTRIKE_SERVERS": "OpenStrike-1=rehlds:27015>27815",
		"OPENSTRIKE_PUBLIC_PORT": "9999",
	}))
	if err != nil {
		t.Fatalf("LoadFrom: %v", err)
	}
	if got := cfg.PlayAddr(cfg.Servers[0]); got != "localhost:27815" {
		t.Fatalf("PlayAddr = %q", got)
	}
}

func TestParseServersBadPublicPort(t *testing.T) {
	if _, err := ParseServers("MLB=rehlds:27015>nope"); err == nil {
		t.Fatal("ParseServers accepted a non-numeric public port")
	}
}

func TestLoadErrors(t *testing.T) {
	cases := []struct {
		name string
		env  map[string]string
	}{
		{"bad server entry", map[string]string{"OPENSTRIKE_SERVERS": "localhost"}},
		{"empty host", map[string]string{"OPENSTRIKE_SERVERS": ":27015"}},
		{"bad port", map[string]string{"OPENSTRIKE_SERVERS": "host:notaport"}},
		{"port range", map[string]string{"OPENSTRIKE_SERVERS": "host:0"}},
		{"port too big", map[string]string{"OPENSTRIKE_SERVERS": "host:70000"}},
		{"only separators", map[string]string{"OPENSTRIKE_SERVERS": " , , "}},
		{"empty name", map[string]string{"OPENSTRIKE_SERVERS": "=host:27015"}},
		{"name with space", map[string]string{"OPENSTRIKE_SERVERS": "M L B=host:27015"}},
		{"name too long", map[string]string{"OPENSTRIKE_SERVERS": "ABCDEFGHIJKLMNOPQ=host:27015"}},
		{"domain with scheme", map[string]string{"OPENSTRIKE_DOMAIN": "https://example.com"}},
		{"domain with port", map[string]string{"OPENSTRIKE_DOMAIN": "example.com:443"}},
		{"domain not fqdn", map[string]string{"OPENSTRIKE_DOMAIN": "localhost"}},
		{"domain trailing dot", map[string]string{"OPENSTRIKE_DOMAIN": "example.com."}},
		{"web port not a number", map[string]string{"OPENSTRIKE_WEB_PORT": "four"}},
		{"public port not a number", map[string]string{"OPENSTRIKE_PUBLIC_PORT": "game"}},
		{"public port range", map[string]string{"OPENSTRIKE_PUBLIC_PORT": "70000"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := LoadFrom(envFrom(tc.env)); err == nil {
				t.Fatalf("LoadFrom(%v) = nil error", tc.env)
			}
		})
	}
}

func TestLoadNilLookup(t *testing.T) {
	if _, err := LoadFrom(nil); err == nil {
		t.Fatal("LoadFrom(nil) = nil error")
	}
}

func TestLoadReal(t *testing.T) {
	t.Setenv("OPENSTRIKE_PRODUCT_NAME", "From env")
	t.Setenv("OPENSTRIKE_SERVERS", "127.0.0.1:27015")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load: %v", err)
	}
	if cfg.ProductName != "From env" || cfg.Servers[0].Addr != "127.0.0.1:27015" {
		t.Fatalf("cfg = %+v", cfg)
	}
}

func TestParseServersWhitespaceOnly(t *testing.T) {
	servers, err := ParseServers("   ")
	if err != nil {
		t.Fatalf("ParseServers: %v", err)
	}
	if len(servers) != 1 || servers[0].Addr != DefaultServers {
		t.Fatalf("servers = %v", servers)
	}
}

func TestParseServersNames(t *testing.T) {
	specs, err := ParseServers(" MLB = game:27015 , MLA=alt:27016, plain:27017 ")
	if err != nil {
		t.Fatalf("ParseServers: %v", err)
	}
	if len(specs) != 3 {
		t.Fatalf("specs = %v", specs)
	}
	if specs[0].Name != "MLB" || specs[0].Addr != "game:27015" {
		t.Fatalf("spec[0] = %+v", specs[0])
	}
	if specs[1].Name != "MLA" || specs[1].Addr != "alt:27016" {
		t.Fatalf("spec[1] = %+v", specs[1])
	}
	if specs[2].Name != "" || specs[2].Addr != "plain:27017" {
		t.Fatalf("spec[2] = %+v", specs[2])
	}
}

// TestEnvReadsOpenstrikePrefix pins that configuration is read under the
// OPENSTRIKE_ prefix and nothing else. There is no legacy fallback.
func TestEnvReadsOpenstrikePrefix(t *testing.T) {
	env := map[string]string{
		"OPENSTRIKE_PRODUCT_NAME": "From env",
		"OPENSTRIKE_WEB_PORT":     "9443",
		"OPENSTRIKE_SERVERS":      "OLD=game:27015",
	}
	cfg, err := LoadFrom(envFrom(env))
	if err != nil {
		t.Fatalf("env must load: %v", err)
	}
	if cfg.ProductName != "From env" || cfg.WebPort != "9443" {
		t.Fatalf("env not read: name=%q port=%q", cfg.ProductName, cfg.WebPort)
	}
	if len(cfg.Servers) != 1 || cfg.Servers[0].Name != "OLD" {
		t.Fatalf("SERVERS not read: %v", cfg.Servers)
	}
}

// TestThemeIsValidated covers a value that ends up in two dangerous
// places: a filesystem path and an HTML attribute.
func TestThemeIsValidated(t *testing.T) {
	ok := []string{"default", "openstrike", "my-theme", "theme_2", "A1"}
	for _, name := range ok {
		if _, err := LoadFrom(envFrom(map[string]string{"OPENSTRIKE_THEME": name})); err != nil {
			t.Errorf("theme %q should be accepted: %v", name, err)
		}
	}

	// Each of these would do something other than name a theme.
	bad := []string{
		"../../etc",             // climbs out
		"a/b",                   // not one segment
		".hidden",               // a dot is not needed and invites ..
		`x" onload="alert(1)`,   // closes the attribute
		"x'",                    // the other quote
		"théme",                 // non-ASCII in a path and an attribute
		"a b",                   // a space splits the attribute
		strings.Repeat("a", 33), // unbounded names are not a thing
	}
	for _, name := range bad {
		if _, err := LoadFrom(envFrom(map[string]string{"OPENSTRIKE_THEME": name})); err == nil {
			t.Errorf("theme %q should be rejected", name)
		}
	}

	// Empty is fine and means "leave the page alone".
	cfg, err := LoadFrom(envFrom(nil))
	if err != nil || cfg.Theme != "" {
		t.Fatalf("no theme must load clean, got %q %v", cfg.Theme, err)
	}
}
