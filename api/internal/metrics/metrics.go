// Package metrics holds privacy-first, aggregate-only usage counters for
// the web container: how many are playing now, how many are active on the
// site now, and how many visits happened (today and total).
//
// No cookies, no per-user profiles, no IP stored. "Active" is a count of
// distinct in-memory tab ids seen in a short sliding window; a tab id is a
// random value the browser holds in memory and never persists. Visits are a
// plain daily counter. Nothing here can single out a person.
package metrics

import (
	"sync"
	"time"
)

// Window is how long a tab counts as "active" after its last beacon.
const Window = 90 * time.Second

// maxTabs caps the active map so a flood cannot grow memory without bound.
// This is the rate limit: past the cap, new tab ids are dropped until the
// window sweeps old ones out. No IP is kept to do it.
const maxTabs = 50000

// Snapshot is the aggregate view returned to callers. Counts only.
type Snapshot struct {
	Playing     int `json:"playing"`
	Active      int `json:"active"`
	VisitsToday int `json:"visits_today"`
	VisitsTotal int `json:"visits_total"`
}

// Store is the in-memory counter set. The zero value is not ready; use New.
type Store struct {
	mu          sync.Mutex
	tabs        map[string]time.Time
	visitsByDay map[string]int
	visitsTotal int
	now         func() time.Time
}

// New builds an empty store.
func New() *Store {
	return &Store{
		tabs:        make(map[string]time.Time),
		visitsByDay: make(map[string]int),
		now:         time.Now,
	}
}

func day(t time.Time) string { return t.UTC().Format("2006-01-02") }

// Beacon records one heartbeat from a tab. nav marks a page load, which
// counts as a visit. An empty tab id still counts a visit but adds nothing
// to the active set.
func (s *Store) Beacon(tabID string, nav bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	s.sweep(now)
	if nav {
		s.visitsByDay[day(now)]++
		s.visitsTotal++
	}
	if tabID != "" && len(s.tabs) < maxTabs {
		s.tabs[tabID] = now
	} else if tabID != "" {
		// At the cap: only refresh a tab already counted, never grow.
		if _, ok := s.tabs[tabID]; ok {
			s.tabs[tabID] = now
		}
	}
}

// sweep drops tabs whose last beacon is older than the window. Caller holds
// the lock.
func (s *Store) sweep(now time.Time) {
	for id, seen := range s.tabs {
		if now.Sub(seen) > Window {
			delete(s.tabs, id)
		}
	}
}

// Snapshot returns the current aggregate counts. playing comes from the
// caller (the relay owns live session counts).
func (s *Store) Snapshot(playing int) Snapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	s.sweep(now)
	return Snapshot{
		Playing:     playing,
		Active:      len(s.tabs),
		VisitsToday: s.visitsByDay[day(now)],
		VisitsTotal: s.visitsTotal,
	}
}
