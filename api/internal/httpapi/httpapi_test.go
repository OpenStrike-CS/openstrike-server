package httpapi

import (
	"bytes"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"openstrike/server-api/internal/config"
)

func putStr(b *bytes.Buffer, s string) {
	b.WriteString(s)
	b.WriteByte(0x00)
}

// testPacket is a GoldSrc S2A_INFO reply with all fields the API shows.
func testPacket() []byte {
	var b bytes.Buffer
	b.Write([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x49})
	putStr(&b, "10.0.0.1:27015")
	putStr(&b, "Test server")
	putStr(&b, "de_dust2")
	putStr(&b, "cstrike")
	putStr(&b, "Counter-Strike")
	b.WriteByte(5)  // players
	b.WriteByte(16) // maxplayers
	b.WriteByte(48) // protocol
	b.WriteByte('d')
	b.WriteByte('l')
	b.WriteByte(0) // visibility
	b.WriteByte(0) // mod
	b.WriteByte(1) // secure
	b.WriteByte(2) // bots
	return b.Bytes()
}

// startFakeGame answers every A2S_INFO with packet, or stays silent when
// packet is nil. It returns the addr to put in OPENSTRIKE_SERVERS.
func startFakeGame(t *testing.T, packet []byte) string {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	if packet != nil {
		go func() {
			buf := make([]byte, 2048)
			for {
				_, from, err := pc.ReadFrom(buf)
				if err != nil {
					return
				}
				_, _ = pc.WriteTo(packet, from)
			}
		}()
	}
	return pc.LocalAddr().String()
}

// closedUDPAddr returns a loopback address with nothing listening.
func closedUDPAddr(t *testing.T) string {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	addr := pc.LocalAddr().String()
	_ = pc.Close()
	return addr
}

func testConfig(t *testing.T) config.Config {
	t.Helper()
	dir := t.TempDir()
	index := filepath.Join(dir, "index.html")
	if err := os.WriteFile(index, []byte("<!doctype html><title>landing</title>"), 0o644); err != nil {
		t.Fatalf("WriteFile: %v", err)
	}
	return config.Config{
		ProductName:    "Test Space",
		LandingTitle:   "Test landing",
		LandingTagline: "self-hosted",
		StaticDir:      dir,
		Servers:        []config.ServerSpec{{Name: "MLB", Addr: startFakeGame(t, testPacket())}},
	}
}

func doRequest(t *testing.T, h http.Handler, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestConfigEndpoint(t *testing.T) {
	h := New(testConfig(t))
	rec := doRequest(t, h, http.MethodGet, "/api/config")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
		t.Fatalf("Content-Type = %q", ct)
	}
	var got configResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if got.ProductName != "Test Space" || got.LandingTitle != "Test landing" {
		t.Fatalf("body = %+v", got)
	}
	if got.LandingTagline != "self-hosted" || got.Domain != "" || !got.LocalMode {
		t.Fatalf("body = %+v", got)
	}
}

func TestConfigEndpointDomainMode(t *testing.T) {
	cfg := testConfig(t)
	cfg.Domain = "play.example.com"
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/config")
	var got configResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if got.Domain != "play.example.com" || got.LocalMode {
		t.Fatalf("body = %+v", got)
	}
}

func TestHealth(t *testing.T) {
	rec := doRequest(t, New(testConfig(t)), http.MethodGet, "/health")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	if body := strings.TrimSpace(rec.Body.String()); body != "ok" {
		t.Fatalf("body = %q", body)
	}
}

func TestServersUp(t *testing.T) {
	cfg := testConfig(t)
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/servers")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	var got serversResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if len(got.Servers) != 1 {
		t.Fatalf("servers = %+v", got.Servers)
	}
	srv := got.Servers[0]
	if srv.Name != "MLB" || srv.Addr != cfg.Servers[0].Addr || srv.Status != "up" {
		t.Fatalf("server = %+v", srv)
	}
	if srv.Hostname != "Test server" || srv.Map != "de_dust2" {
		t.Fatalf("server = %+v", srv)
	}
	if srv.Players != 5 || srv.MaxPlayers != 16 || srv.Bots != 2 {
		t.Fatalf("server = %+v", srv)
	}
	// Connect is the visitor-facing address, not the internal probe target.
	if want := cfg.PlayAddr(cfg.Servers[0]); srv.Connect != want {
		t.Fatalf("Connect = %q, want %q", srv.Connect, want)
	}
	if strings.Contains(srv.Connect, "rehlds") {
		t.Fatalf("Connect leaked the compose name: %q", srv.Connect)
	}
}

func TestServersDownIs200(t *testing.T) {
	cfg := testConfig(t)
	cfg.Servers = []config.ServerSpec{{Addr: closedUDPAddr(t)}}
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/servers")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	var got serversResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if len(got.Servers) != 1 || got.Servers[0].Status != "down" {
		t.Fatalf("servers = %+v", got.Servers)
	}
	if got.Servers[0].Hostname != "" || got.Servers[0].Players != 0 {
		t.Fatalf("down entry kept fields: %+v", got.Servers[0])
	}
	if got.Servers[0].Connect == "" {
		t.Fatalf("down entry lost its connect string: %+v", got.Servers[0])
	}
}

func TestServersGarbageReplyIsDown(t *testing.T) {
	cfg := testConfig(t)
	cfg.Servers = []config.ServerSpec{{Addr: startFakeGame(t, []byte{0x00, 0x01, 0x02})}}
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/servers")
	var got serversResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if got.Servers[0].Status != "down" {
		t.Fatalf("server = %+v", got.Servers[0])
	}
}

func TestServersMultipleKeepOrder(t *testing.T) {
	up := startFakeGame(t, testPacket())
	down := closedUDPAddr(t)
	cfg := testConfig(t)
	cfg.Servers = []config.ServerSpec{{Addr: up}, {Addr: down}}
	start := time.Now()
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/servers")
	if elapsed := time.Since(start); elapsed > 3*time.Second {
		t.Fatalf("probe took %v", elapsed)
	}
	var got serversResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if len(got.Servers) != 2 {
		t.Fatalf("servers = %+v", got.Servers)
	}
	if got.Servers[0].Addr != up || got.Servers[0].Status != "up" {
		t.Fatalf("first = %+v", got.Servers[0])
	}
	if got.Servers[1].Addr != down || got.Servers[1].Status != "down" {
		t.Fatalf("second = %+v", got.Servers[1])
	}
}

func TestServersEmptyListIsJSONArray(t *testing.T) {
	cfg := testConfig(t)
	cfg.Servers = nil
	rec := doRequest(t, New(cfg), http.MethodGet, "/api/servers")
	if body := strings.TrimSpace(rec.Body.String()); body != `{"servers":[]}` {
		t.Fatalf("body = %s", body)
	}
}

func TestStaticLanding(t *testing.T) {
	rec := doRequest(t, New(testConfig(t)), http.MethodGet, "/")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	if !strings.Contains(rec.Body.String(), "<title>landing</title>") {
		t.Fatalf("body = %q", rec.Body.String())
	}
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "text/html") {
		t.Fatalf("Content-Type = %q", ct)
	}
	if rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatal("missing nosniff header")
	}
}

func TestStaticMissingAsset(t *testing.T) {
	rec := doRequest(t, New(testConfig(t)), http.MethodGet, "/nope.css")
	if rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d", rec.Code)
	}
}

func TestStaticEmptyDir(t *testing.T) {
	cfg := testConfig(t)
	cfg.StaticDir = ""
	rec := doRequest(t, New(cfg), http.MethodGet, "/")
	if rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d", rec.Code)
	}
}

func TestMethodNotAllowed(t *testing.T) {
	h := New(testConfig(t))
	for _, path := range []string{"/api/config", "/api/servers", "/health"} {
		rec := doRequest(t, h, http.MethodPost, path)
		if rec.Code != http.StatusMethodNotAllowed {
			t.Fatalf("POST %s = %d, want 405", path, rec.Code)
		}
	}
}

func TestBeaconAndMetrics(t *testing.T) {
	h := New(testConfig(t))

	post := func(body, dnt string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPost, "/api/beacon", strings.NewReader(body))
		if dnt != "" {
			req.Header.Set("DNT", dnt)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}

	// A page load and a heartbeat from the same tab.
	if rec := post(`{"id":"tabA","nav":true}`, ""); rec.Code != http.StatusNoContent {
		t.Fatalf("beacon nav: code %d, want 204", rec.Code)
	}
	post(`{"id":"tabA","nav":false}`, "")
	post(`{"id":"tabB","nav":true}`, "")

	// A DNT beacon must not count.
	if rec := post(`{"id":"tabC","nav":true}`, "1"); rec.Code != http.StatusNoContent {
		t.Fatalf("beacon dnt: code %d, want 204", rec.Code)
	}

	rec := doRequest(t, h, http.MethodGet, "/api/metrics")
	if rec.Code != http.StatusOK {
		t.Fatalf("metrics: code %d, want 200", rec.Code)
	}
	if cc := rec.Header().Get("Cache-Control"); cc != "no-store" {
		t.Fatalf("metrics cache-control = %q, want no-store", cc)
	}
	var snap struct {
		Playing     int `json:"playing"`
		Active      int `json:"active"`
		VisitsToday int `json:"visits_today"`
		VisitsTotal int `json:"visits_total"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &snap); err != nil {
		t.Fatalf("metrics body: %v", err)
	}
	// tabA + tabB active (tabC was DNT), 2 visits, 0 playing (no relay sessions).
	if snap.Active != 2 {
		t.Fatalf("active = %d, want 2", snap.Active)
	}
	if snap.VisitsTotal != 2 {
		t.Fatalf("visits total = %d, want 2 (DNT not counted)", snap.VisitsTotal)
	}
	if snap.Playing != 0 {
		t.Fatalf("playing = %d, want 0", snap.Playing)
	}
}

func TestRankingIngestAndServe(t *testing.T) {
	cfg := testConfig(t)
	cfg.StatsDBPath = filepath.Join(t.TempDir(), "rank.db")
	h := New(cfg)

	body := `{"openstrike_id":"a","site":"MLA","nick":"lobo","kills":3,"deaths":1,"match":1}`

	// A public source is refused.
	bad := httptest.NewRequest(http.MethodPost, "/internal/stats", strings.NewReader(body))
	bad.RemoteAddr = "8.8.8.8:1111"
	recBad := httptest.NewRecorder()
	h.ServeHTTP(recBad, bad)
	if recBad.Code != http.StatusForbidden {
		t.Fatalf("public ingest: code %d, want 403", recBad.Code)
	}

	// Loopback is accepted and upserts.
	ok := httptest.NewRequest(http.MethodPost, "/internal/stats", strings.NewReader(body))
	ok.RemoteAddr = "127.0.0.1:2222"
	recOK := httptest.NewRecorder()
	h.ServeHTTP(recOK, ok)
	if recOK.Code != http.StatusNoContent {
		t.Fatalf("loopback ingest: code %d, want 204", recOK.Code)
	}

	rec := doRequest(t, h, http.MethodGet, "/ranking.json")
	if rec.Code != http.StatusOK {
		t.Fatalf("ranking: code %d, want 200", rec.Code)
	}
	var rk struct {
		Formula string `json:"formula"`
		Global  []struct {
			Rank            int    `json:"rank"`
			Name            string `json:"name"`
			Points          int    `json:"points"`
			Kills, Deaths   int
			Matches         int `json:"matches"`
		} `json:"global"`
		PerSite map[string][]struct {
			Name   string `json:"name"`
			Points int    `json:"points"`
		} `json:"per_site"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &rk); err != nil {
		t.Fatalf("ranking body: %v", err)
	}
	if len(rk.Global) != 1 || rk.Global[0].Points != 5 || rk.Global[0].Name != "lobo" || rk.Global[0].Rank != 1 {
		t.Fatalf("global = %+v, want 1 row lobo points5 rank1", rk.Global)
	}
	if len(rk.PerSite["MLA"]) != 1 || rk.PerSite["MLA"][0].Points != 5 {
		t.Fatalf("per_site MLA = %+v, want points5", rk.PerSite["MLA"])
	}
}

func TestRankingEmptyWhenNoStore(t *testing.T) {
	// testConfig leaves StatsDBPath empty -> store disabled -> empty doc.
	rec := doRequest(t, New(testConfig(t)), http.MethodGet, "/ranking.json")
	if rec.Code != http.StatusOK {
		t.Fatalf("code %d, want 200", rec.Code)
	}
	if !strings.Contains(rec.Body.String(), `"global":[]`) {
		t.Fatalf("want empty global, got %s", rec.Body.String())
	}
}
