// Package store persists aggregate ranking points keyed on the stable
// openstrike_id token. It keeps only scores and the current display nick:
// no IP, no connection logs, no per-event history (the narrowed amnesia
// contract the ranking spec documents). SQLite via pure-Go modernc, so the
// API keeps its static, CGO-free build.
package store

import (
	"database/sql"
	"sort"

	_ "modernc.org/sqlite"
)

// Formula is the points rule, shown to players and applied on ingest.
const Formula = "points = 2·K + 1·A − 1·M (humans only; bots never count)"

const schema = `
CREATE TABLE IF NOT EXISTS player_stats (
  openstrike_id TEXT NOT NULL,
  site          TEXT NOT NULL,
  nick          TEXT NOT NULL,
  kills         INTEGER NOT NULL DEFAULT 0,
  assists       INTEGER NOT NULL DEFAULT 0,
  deaths        INTEGER NOT NULL DEFAULT 0,
  matches       INTEGER NOT NULL DEFAULT 0,
  points        INTEGER NOT NULL DEFAULT 0,
  updated_at    INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (openstrike_id, site)
);

CREATE TABLE IF NOT EXISTS match_log (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  site      TEXT NOT NULL,
  map       TEXT NOT NULL DEFAULT '',
  ended_at  INTEGER NOT NULL
);`

// Points is the scoring rule: 2 per kill, 1 per assist, -1 per death.
func Points(kills, assists, deaths int) int {
	return 2*kills + assists - deaths
}

// Record is one per-map aggregate for one player, as the stats plugin emits.
//
// MapEnd marks the map-end marker: one record per finished map, carrying the
// site and map name and no player. It is how "matches played" is counted;
// the per-player rows below are a separate sum and three humans on one map
// are one match, not three.
type Record struct {
	ID      string `json:"openstrike_id"`
	Site    string `json:"site"`
	Nick    string `json:"nick"`
	Kills   int    `json:"kills"`
	Assists int    `json:"assists"`
	Deaths  int    `json:"deaths"`
	Match   int    `json:"match"`
	MapEnd  bool   `json:"map_end,omitempty"`
	Map     string `json:"map"`
}

// Row is one leaderboard line in the shape the web consumes.
type Row struct {
	Rank    int    `json:"rank"`
	Name    string `json:"name"`
	Points  int    `json:"points"`
	Kills   int    `json:"kills"`
	Deaths  int    `json:"deaths"`
	Matches int    `json:"matches"`
}

// Ranking is the exact /ranking.json document.
type Ranking struct {
	Demo          bool             `json:"demo"`
	MatchesPlayed *int             `json:"matches_played"`
	Formula       string           `json:"formula"`
	Global        []Row            `json:"global"`
	PerSite       map[string][]Row `json:"per_site"`
}

// Store wraps the database.
type Store struct {
	db  *sql.DB
	now func() int64
}

// Open opens (and migrates) the store at path. Use ":memory:" in tests.
func Open(path string, now func() int64) (*Store, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	if _, err := db.Exec(schema); err != nil {
		_ = db.Close()
		return nil, err
	}
	return &Store{db: db, now: now}, nil
}

// Close releases the database.
func (s *Store) Close() error { return s.db.Close() }

// Ingest folds one match record into the per-(player,site) totals and
// recomputes points. A record with no id or site is ignored: without a
// stable key there is nothing to rank.
//
// A map-end marker is the other shape: it logs one finished match and does
// not touch player_stats.
func (s *Store) Ingest(r Record) error {
	if r.MapEnd {
		return s.recordMatch(r.Site, r.Map)
	}
	if r.ID == "" || r.Site == "" {
		return nil
	}
	matches := r.Match
	if matches < 0 {
		matches = 0
	}
	_, err := s.db.Exec(`
INSERT INTO player_stats (openstrike_id, site, nick, kills, assists, deaths, matches, points, updated_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(openstrike_id, site) DO UPDATE SET
  nick       = excluded.nick,
  kills      = player_stats.kills   + excluded.kills,
  assists    = player_stats.assists + excluded.assists,
  deaths     = player_stats.deaths  + excluded.deaths,
  matches    = player_stats.matches + excluded.matches,
  points     = 2*(player_stats.kills + excluded.kills)
             +   (player_stats.assists + excluded.assists)
             -   (player_stats.deaths + excluded.deaths),
  updated_at = excluded.updated_at`,
		r.ID, r.Site, r.Nick, r.Kills, r.Assists, r.Deaths, matches,
		Points(r.Kills, r.Assists, r.Deaths), s.now())
	return err
}

// recordMatch appends one finished map to match_log. That table is the only
// source of matches_played: one row per map, independent of how many players
// scored on it.
func (s *Store) recordMatch(site, mapName string) error {
	_, err := s.db.Exec(`
INSERT INTO match_log (site, map, ended_at) VALUES (?, ?, ?)`,
		site, mapName, s.now())
	return err
}

// Ranking builds the leaderboard document: each site's top n by points, and
// a global list that sums every site per player (newest nick wins), top n.
func (s *Store) Ranking(n int) (Ranking, error) {
	out := Ranking{
		Demo: false, MatchesPlayed: nil, Formula: Formula,
		Global: []Row{}, PerSite: map[string][]Row{},
	}
	rows, err := s.db.Query(`
SELECT openstrike_id, site, nick, kills, deaths, matches, points, updated_at
FROM player_stats`)
	if err != nil {
		return out, err
	}
	defer rows.Close()

	type agg struct {
		nick                           string
		kills, deaths, matches, points int
		updated                        int64
	}
	perSite := map[string][]Row{}
	global := map[string]*agg{}

	for rows.Next() {
		var id, site, nick string
		var kills, deaths, matches, points int
		var updated int64
		if err := rows.Scan(&id, &site, &nick, &kills, &deaths, &matches, &points, &updated); err != nil {
			return out, err
		}
		perSite[site] = append(perSite[site], Row{
			Name: nick, Points: points, Kills: kills, Deaths: deaths, Matches: matches,
		})
		g, ok := global[id]
		if !ok {
			g = &agg{}
			global[id] = g
		}
		g.kills += kills
		g.deaths += deaths
		g.matches += matches
		g.points += points
		if updated >= g.updated {
			g.updated = updated
			g.nick = nick
		}
	}
	if err := rows.Err(); err != nil {
		return out, err
	}
	// Release the read cursor before the count: the store should not depend
	// on the pool handing out a second connection for a nested query.
	_ = rows.Close()

	// matches_played is the real count of finished maps, not a sum of the
	// per-player match field. The store exists here, so the pointer is always
	// set (0 before the first map ends); nil is only "no store at all".
	var played int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM match_log`).Scan(&played); err != nil {
		return out, err
	}
	out.MatchesPlayed = &played

	for site, list := range perSite {
		out.PerSite[site] = rank(list, n)
	}
	gl := make([]Row, 0, len(global))
	for _, g := range global {
		gl = append(gl, Row{Name: g.nick, Points: g.points, Kills: g.kills, Deaths: g.deaths, Matches: g.matches})
	}
	out.Global = rank(gl, n)
	return out, nil
}

// rank sorts by points desc (kills as tiebreak, then name for stability),
// assigns 1-based ranks and keeps the top n.
func rank(list []Row, n int) []Row {
	sort.SliceStable(list, func(i, j int) bool {
		if list[i].Points != list[j].Points {
			return list[i].Points > list[j].Points
		}
		if list[i].Kills != list[j].Kills {
			return list[i].Kills > list[j].Kills
		}
		return list[i].Name < list[j].Name
	})
	if n > 0 && len(list) > n {
		list = list[:n]
	}
	for i := range list {
		list[i].Rank = i + 1
	}
	return list
}
