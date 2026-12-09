// Package httpapi is the web container's HTTP surface: the landing, two JSON
// endpoints and a health check. It never exposes the game protocol.
package httpapi

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"openstrike/server-api/internal/a2s"
	"openstrike/server-api/internal/config"
	"openstrike/server-api/internal/metrics"
	"openstrike/server-api/internal/store"
	"openstrike/server-api/internal/wsrelay"
)

// ProbeTimeout bounds one A2S_INFO exchange, per the spec.
const ProbeTimeout = time.Second

// Server is the HTTP handler set. The probe field is injectable for tests,
// but the default path (real UDP) is what the fake-server tests exercise.
type Server struct {
	cfg   config.Config
	probe func(ctx context.Context, addr string) (a2s.Info, error)

	// Live usage counters. relay owns the "playing now" count (active
	// WS sessions); metrics holds cookieless active/visit counters.
	relay   *wsrelay.Relay
	metrics *metrics.Store
	// stats is the ranking store, or nil when persistence is disabled or
	// the DB could not be opened; the ranking endpoints degrade to empty.
	stats *store.Store

	// The themed entry pages, rewritten once and kept. A nil entry
	// means "this path has no page", cached so a 404 does not hit the
	// disk on every request.
	themeOnce sync.Once
	themeMu   sync.RWMutex
	themed    map[string][]byte
}

// New builds the handler tree for cfg.
func New(cfg config.Config) http.Handler {
	s := &Server{
		cfg: cfg,
		probe: func(ctx context.Context, addr string) (a2s.Info, error) {
			return a2s.Query(ctx, addr, ProbeTimeout)
		},
		relay:   wsrelay.New(cfg.Servers),
		metrics: metrics.New(),
	}
	if cfg.StatsDBPath != "" {
		if st, err := store.Open(cfg.StatsDBPath, func() int64 { return time.Now().Unix() }); err != nil {
			log.Printf("ranking store disabled: %v", err)
		} else {
			s.stats = st
		}
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/config", s.handleConfig)
	mux.HandleFunc("GET /api/servers", s.handleServers)
	mux.HandleFunc("POST /api/beacon", s.handleBeacon)
	mux.HandleFunc("GET /api/metrics", s.handleMetrics)
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.HandleFunc("GET /ranking.json", s.handleRanking)
	// Loopback/private-only: the edge worker never proxies /internal/*.
	mux.HandleFunc("POST /internal/stats", s.handleIngestStats)
	// Browser game client: one binary frame per UDP datagram, allowlisted by
	// league name (see internal/wsrelay).
	mux.Handle("GET /ws/game/{id}", s.relay.Handler())
	mux.Handle("GET /play", s.playHandler())
	mux.Handle("GET /play/", s.playHandler())
	if cfg.SrcDir != "" {
		mux.Handle("GET /src/", s.srcHandler())
	}
	mux.Handle("GET /", s.staticHandler())
	return mux
}

type configResponse struct {
	ProductName    string `json:"product_name"`
	LandingTitle   string `json:"landing_title"`
	LandingTagline string `json:"landing_tagline"`
	Domain         string `json:"domain"`
	LocalMode      bool   `json:"local_mode"`
}

func (s *Server) handleConfig(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, configResponse{
		ProductName:    s.cfg.ProductName,
		LandingTitle:   s.cfg.LandingTitle,
		LandingTagline: s.cfg.LandingTagline,
		Domain:         s.cfg.Domain,
		LocalMode:      s.cfg.LocalMode(),
	})
}

// serverView is the per-server JSON shape from the spec. Down servers keep
// the same keys with zero values, so the page never has to branch on shape.
type serverView struct {
	Name       string `json:"name"`
	Addr       string `json:"addr"`
	Connect    string `json:"connect"`
	Hostname   string `json:"hostname"`
	Map        string `json:"map"`
	Players    int    `json:"players"`
	Bots       int    `json:"bots"`
	MaxPlayers int    `json:"maxplayers"`
	Status     string `json:"status"`
}

type serversResponse struct {
	Servers []serverView `json:"servers"`
}

func (s *Server) handleServers(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), ProbeTimeout)
	defer cancel()

	specs := s.cfg.Servers
	views := make([]serverView, len(specs))
	done := make(chan struct{}, len(specs))
	for i, spec := range specs {
		go func(i int, spec config.ServerSpec) {
			defer func() { done <- struct{}{} }()
			views[i] = s.probeOne(ctx, spec)
		}(i, spec)
	}
	for range specs {
		<-done
	}
	writeJSON(w, http.StatusOK, serversResponse{Servers: views})
}

func (s *Server) probeOne(ctx context.Context, spec config.ServerSpec) serverView {
	// Connect is the visitor-facing address; Addr stays the internal probe
	// target so operators can see what the web actually queried.
	view := serverView{
		Name:    spec.Name,
		Addr:    spec.Addr,
		Connect: s.cfg.PlayAddr(spec),
		Status:  "down",
	}
	info, err := s.probe(ctx, spec.Addr)
	if err != nil {
		return view
	}
	view.Hostname = info.Hostname
	view.Map = info.Map
	view.Players = info.Players
	view.Bots = info.Bots
	view.MaxPlayers = info.MaxPlayers
	view.Status = "up"
	return view
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok"))
}

// beaconReq is the tiny, identifier-free body the page posts. id is a
// random value the browser holds in memory only (never stored by it or us);
// nav marks a page load. Both are optional.
type beaconReq struct {
	ID  string `json:"id"`
	Nav bool   `json:"nav"`
}

// handleBeacon records one cookieless heartbeat. It honours Do-Not-Track,
// reads at most a few hundred bytes, and never logs or stores an IP.
func (s *Server) handleBeacon(w http.ResponseWriter, r *http.Request) {
	if r.Header.Get("DNT") == "1" {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	var b beaconReq
	// Tolerate an empty or malformed body: a beacon is best-effort.
	_ = json.NewDecoder(io.LimitReader(r.Body, 512)).Decode(&b)
	id := b.ID
	if len(id) > 64 {
		id = id[:64]
	}
	s.metrics.Beacon(id, b.Nav)
	w.WriteHeader(http.StatusNoContent)
}

// handleMetrics returns aggregate counts only: playing now (live relay
// sessions), active on site, and visits today/total. No identifiers.
func (s *Server) handleMetrics(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.metrics.Snapshot(s.relay.Peers()))
}

// rankingRows caps each leaderboard list, matching the web's RANKING_ROWS.
const rankingRows = 10

// emptyRanking is what /ranking.json returns before any match, or when the
// store is unavailable: valid shape, empty lists.
func emptyRanking() store.Ranking {
	return store.Ranking{Demo: false, MatchesPlayed: nil, Formula: store.Formula,
		Global: []store.Row{}, PerSite: map[string][]store.Row{}}
}

// handleRanking serves the leaderboard the web consumes. With no store it
// serves the empty document so the page renders rather than erroring.
func (s *Server) handleRanking(w http.ResponseWriter, _ *http.Request) {
	if s.stats == nil {
		writeJSON(w, http.StatusOK, emptyRanking())
		return
	}
	r, err := s.stats.Ranking(rankingRows)
	if err != nil {
		writeJSON(w, http.StatusOK, emptyRanking())
		return
	}
	writeJSON(w, http.StatusOK, r)
}

// handleIngestStats folds one per-map record into the store. It is reachable
// only from loopback or the private compose network; a public source is
// refused. The edge worker does not proxy /internal/*, so this is defence in
// depth, not the only guard.
func (s *Server) handleIngestStats(w http.ResponseWriter, r *http.Request) {
	if !localRemote(r.RemoteAddr) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if s.stats == nil {
		http.Error(w, "ranking store unavailable", http.StatusServiceUnavailable)
		return
	}
	var rec store.Record
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&rec); err != nil {
		http.Error(w, "bad record", http.StatusBadRequest)
		return
	}
	if err := s.stats.Ingest(rec); err != nil {
		http.Error(w, "ingest failed", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// localRemote reports whether addr is loopback or an RFC1918/ULA private
// address (the compose network), i.e. not a public client.
func localRemote(addr string) bool {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		host = addr
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	return ip.IsLoopback() || ip.IsPrivate()
}

// playHandler serves the browser client tree. It is a separate root because
// the engine needs byte-identical file names (.so side modules) and a large
// gamedata zip that must not live in the landing image.
func (s *Server) playHandler() http.Handler {
	dir := s.cfg.PlayDir
	if dir == "" {
		dir = config.DefaultPlayDir
	}
	if _, err := os.Stat(filepath.Join(dir, "index.html")); err != nil {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, "browser client not installed on this deployment", http.StatusNotFound)
		})
	}
	files := http.StripPrefix("/play", http.FileServerFS(os.DirFS(dir)))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if r.URL.Path == "/play" {
			http.Redirect(w, r, "/play/", http.StatusMovedPermanently)
			return
		}
		if r.URL.Path == "/play/" {
			http.ServeFile(w, r, filepath.Join(dir, "index.html"))
			return
		}
		files.ServeHTTP(w, r)
	})
}

// srcHandler serves the ES module graph at /src/.
//
// os.DirFS confines it: a request that climbs out with .. does not
// resolve, so the route cannot be used to read the rest of the host.
func (s *Server) srcHandler() http.Handler {
	dir := s.cfg.SrcDir
	files := http.StripPrefix("/src/", http.FileServerFS(os.DirFS(dir)))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Modules are served by extension elsewhere; be explicit here
		// so a strict browser does not refuse them for the MIME type.
		if strings.HasSuffix(r.URL.Path, ".js") {
			w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		}
		files.ServeHTTP(w, r)
	})
}

// staticHandler serves the landing out of StaticDir. The directory is baked
// into the image at build time and overridable for tests via env.
func (s *Server) staticHandler() http.Handler {
	dir := s.cfg.StaticDir
	if dir == "" {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.NotFound(w, r)
		})
	}
	files := http.FileServerFS(os.DirFS(dir))
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if page, ok := s.themedPage(r.URL.Path); ok {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			// No caching of the themed page: the body depends on
			// config, and a proxy holding yesterday's theme is a
			// support ticket nobody can reproduce.
			w.Header().Set("Cache-Control", "no-cache")
			http.ServeContent(w, r, "index.html", time.Time{}, bytes.NewReader(page))
			return
		}
		files.ServeHTTP(w, r)
	})
}

// themedPage serves an HTML entry point with the deployment's theme
// written into it.
//
// The alternative was to have the page fetch its theme name and then
// fetch the theme, which is two round trips before the first paint and
// a visible flash from the built-in colours to the real ones.
//
// The theme name is validated as a single path segment before it gets
// here, so it cannot climb out of the themes directory or carry a
// quote that would break out of the attribute.
func (s *Server) themedPage(urlPath string) ([]byte, bool) {
	if s.cfg.Theme == "" {
		return nil, false
	}
	var rel string
	switch urlPath {
	case "/", "/index.html":
		rel = "index.html"
	case "/play/", "/play/index.html":
		// /play is served from PlayDir by its own handler; this is
		// only reached when the landing root holds the page.
		rel = "play/index.html"
	default:
		return nil, false
	}
	s.themeOnce.Do(func() { s.themed = map[string][]byte{} })
	s.themeMu.RLock()
	cached, ok := s.themed[rel]
	s.themeMu.RUnlock()
	if ok {
		return cached, cached != nil
	}

	raw, err := os.ReadFile(filepath.Join(s.cfg.StaticDir, rel))
	if err != nil {
		s.themeMu.Lock()
		s.themed[rel] = nil
		s.themeMu.Unlock()
		return nil, false
	}
	// One substitution, on an attribute the pages are known to carry.
	// If it is absent the page is served untouched rather than
	// rewritten by guesswork.
	out := bytes.Replace(raw,
		[]byte(`data-theme-default="default"`),
		[]byte(`data-theme-default="`+s.cfg.Theme+`"`), 1)
	s.themeMu.Lock()
	s.themed[rel] = out
	s.themeMu.Unlock()
	return out, true
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}
