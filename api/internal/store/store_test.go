package store

import (
	"path/filepath"
	"testing"
)

func open(t *testing.T) *Store {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "stats.db"), func() int64 { return 1000 })
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	return s
}

func TestPoints(t *testing.T) {
	cases := []struct{ k, a, d, want int }{
		{0, 0, 0, 0}, {1, 0, 0, 2}, {0, 1, 0, 1}, {0, 0, 1, -1}, {5, 3, 2, 11},
	}
	for _, c := range cases {
		if got := Points(c.k, c.a, c.d); got != c.want {
			t.Errorf("Points(%d,%d,%d)=%d, want %d", c.k, c.a, c.d, got, c.want)
		}
	}
}

func TestIngestAccumulatesAndRecomputesPoints(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 3, Deaths: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo2", Kills: 2, Assists: 1, Deaths: 1, Match: 1}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	row := r.PerSite["MLA"][0]
	// kills 5, assists 1, deaths 2 -> points 2*5+1-2 = 9; matches 2; nick updated
	if row.Points != 9 || row.Kills != 5 || row.Deaths != 2 || row.Matches != 2 {
		t.Fatalf("row = %+v, want points9 kills5 deaths2 matches2", row)
	}
	if row.Name != "lobo2" {
		t.Fatalf("nick = %q, want lobo2 (newest)", row.Name)
	}
}

func TestGlobalIsSumOfSites(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 4, Deaths: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "a", Site: "MLB", Nick: "lobo", Kills: 1, Deaths: 0, Match: 1}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Global) != 1 {
		t.Fatalf("global rows = %d, want 1", len(r.Global))
	}
	g := r.Global[0]
	// MLA: 2*4-1=7, MLB: 2*1=2 -> global 9; kills 5; matches 2
	if g.Points != 9 || g.Kills != 5 || g.Matches != 2 || g.Rank != 1 {
		t.Fatalf("global = %+v, want points9 kills5 matches2 rank1", g)
	}
}

func TestRankingSortsAndCaps(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "low", Site: "MLA", Nick: "low", Kills: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "high", Site: "MLA", Nick: "high", Kills: 5, Match: 1}))
	must(t, s.Ingest(Record{ID: "mid", Site: "MLA", Nick: "mid", Kills: 3, Match: 1}))
	r, err := s.Ranking(2) // cap at 2
	if err != nil {
		t.Fatal(err)
	}
	list := r.PerSite["MLA"]
	if len(list) != 2 {
		t.Fatalf("capped list = %d, want 2", len(list))
	}
	if list[0].Name != "high" || list[0].Rank != 1 || list[1].Name != "mid" {
		t.Fatalf("order = %q,%q want high,mid", list[0].Name, list[1].Name)
	}
}

func TestIngestIgnoresKeyless(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "", Site: "MLA", Nick: "x", Kills: 9, Match: 1}))
	must(t, s.Ingest(Record{ID: "y", Site: "", Nick: "x", Kills: 9, Match: 1}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Global) != 0 || len(r.PerSite) != 0 {
		t.Fatalf("keyless records were stored: global=%d sites=%d", len(r.Global), len(r.PerSite))
	}
}

func TestRankingShapeDefaults(t *testing.T) {
	s := open(t)
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	// With a store the count is real: zero matches, not null.
	if r.Demo || r.MatchesPlayed == nil || *r.MatchesPlayed != 0 || r.Formula == "" {
		t.Fatalf("defaults wrong: %+v", r)
	}
	if r.Global == nil || r.PerSite == nil {
		t.Fatal("global/per_site must be non-nil for JSON")
	}
}

func TestMapEndCountsMatchesNotPlayers(t *testing.T) {
	s := open(t)
	// One finished map with two humans on it is one match, not two.
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 3, Deaths: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "b", Site: "MLA", Nick: "zorro", Kills: 2, Deaths: 2, Match: 1}))
	must(t, s.Ingest(Record{Site: "MLA", Map: "de_dust2", MapEnd: true}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if r.MatchesPlayed == nil {
		t.Fatal("matches_played is nil with a store")
	}
	if *r.MatchesPlayed != 1 {
		t.Fatalf("matches_played = %d, want 1", *r.MatchesPlayed)
	}

	// A second map end counts; player records never move the counter.
	must(t, s.Ingest(Record{Site: "MLA", Map: "de_inferno", MapEnd: true}))
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 1, Match: 1}))
	r, err = s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if *r.MatchesPlayed != 2 {
		t.Fatalf("matches_played = %d, want 2", *r.MatchesPlayed)
	}
}

func TestMapEndDoesNotUpsertPlayer(t *testing.T) {
	s := open(t)
	// The marker carries no player in production, but even a malformed one
	// with an id must not create a ranking row.
	must(t, s.Ingest(Record{ID: "ghost", Site: "MLA", Nick: "ghost", Map: "de_dust2", MapEnd: true}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Global) != 0 || len(r.PerSite) != 0 {
		t.Fatalf("map_end created player rows: global=%d sites=%d", len(r.Global), len(r.PerSite))
	}
	if r.MatchesPlayed == nil || *r.MatchesPlayed != 1 {
		t.Fatalf("matches_played = %v, want 1", r.MatchesPlayed)
	}
}

func TestMapEndLogsSiteAndMap(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{Site: "OpenStrike-01", Map: "de_nuke", MapEnd: true}))
	var site, mapName string
	if err := s.db.QueryRow(`SELECT site, map FROM match_log`).Scan(&site, &mapName); err != nil {
		t.Fatal(err)
	}
	if site != "OpenStrike-01" || mapName != "de_nuke" {
		t.Fatalf("match_log row = %q/%q, want OpenStrike-01/de_nuke", site, mapName)
	}
}

func TestPlayerUpsertStillAccumulates(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 2, Deaths: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "lobo", Kills: 1, Deaths: 2, Match: 1}))
	r, err := s.Ranking(15)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.PerSite["MLA"]) != 1 {
		t.Fatalf("rows = %d, want 1 (upsert, not insert)", len(r.PerSite["MLA"]))
	}
	row := r.PerSite["MLA"][0]
	// kills 3, deaths 3 -> 2*3-3 = 3 points; matches 2.
	if row.Kills != 3 || row.Deaths != 3 || row.Matches != 2 || row.Points != 3 {
		t.Fatalf("row = %+v, want kills3 deaths3 matches2 points3", row)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestOpenErrorOnMissingDir(t *testing.T) {
	if _, err := Open(filepath.Join(t.TempDir(), "nope", "s.db"), func() int64 { return 1 }); err == nil {
		t.Fatal("open in a missing directory should error")
	}
}

func TestOperationsAfterCloseError(t *testing.T) {
	s, err := Open(filepath.Join(t.TempDir(), "s.db"), func() int64 { return 1 })
	if err != nil {
		t.Fatal(err)
	}
	_ = s.Close()
	if err := s.Ingest(Record{ID: "a", Site: "MLA", Match: 1}); err == nil {
		t.Fatal("ingest after close should error")
	}
	if _, err := s.Ranking(15); err == nil {
		t.Fatal("ranking after close should error")
	}
}

func TestNegativeMatchClamped(t *testing.T) {
	s := open(t)
	must(t, s.Ingest(Record{ID: "a", Site: "MLA", Nick: "x", Kills: 1, Match: -5}))
	r, _ := s.Ranking(15)
	if r.PerSite["MLA"][0].Matches != 0 {
		t.Fatalf("negative match not clamped: %d", r.PerSite["MLA"][0].Matches)
	}
}

func TestRankTiebreaks(t *testing.T) {
	s := open(t)
	// Same points (2), different kills: more kills ranks first.
	must(t, s.Ingest(Record{ID: "A", Site: "MLA", Nick: "zeta", Kills: 2, Deaths: 2, Match: 1}))
	must(t, s.Ingest(Record{ID: "B", Site: "MLA", Nick: "alfa", Kills: 1, Deaths: 0, Match: 1}))
	r, _ := s.Ranking(15)
	if r.PerSite["MLA"][0].Name != "zeta" {
		t.Fatalf("kills tiebreak: first = %q, want zeta", r.PerSite["MLA"][0].Name)
	}
	// Identical points and kills: name ascending.
	must(t, s.Ingest(Record{ID: "C", Site: "MLB", Nick: "bravo", Kills: 1, Deaths: 1, Match: 1}))
	must(t, s.Ingest(Record{ID: "D", Site: "MLB", Nick: "alpha", Kills: 1, Deaths: 1, Match: 1}))
	r2, _ := s.Ranking(15)
	if r2.PerSite["MLB"][0].Name != "alpha" {
		t.Fatalf("name tiebreak: first = %q, want alpha", r2.PerSite["MLB"][0].Name)
	}
}
