package metrics

import (
	"testing"
	"time"
)

func TestBeaconCountsVisitsOnNavOnly(t *testing.T) {
	s := New()
	s.Beacon("tab1", true)  // page load -> visit
	s.Beacon("tab1", false) // heartbeat -> not a visit
	s.Beacon("tab2", true)  // another load -> visit
	snap := s.Snapshot(0)
	if snap.VisitsTotal != 2 {
		t.Fatalf("visits total = %d, want 2", snap.VisitsTotal)
	}
	if snap.VisitsToday != 2 {
		t.Fatalf("visits today = %d, want 2", snap.VisitsToday)
	}
}

func TestActiveCountsDistinctTabsInWindow(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	s := New()
	s.now = func() time.Time { return now }
	s.Beacon("a", true)
	s.Beacon("b", true)
	s.Beacon("a", false) // same tab, still one
	if got := s.Snapshot(0).Active; got != 2 {
		t.Fatalf("active = %d, want 2", got)
	}
	// Advance past the window: both go stale.
	now = now.Add(Window + time.Second)
	if got := s.Snapshot(0).Active; got != 0 {
		t.Fatalf("active after window = %d, want 0", got)
	}
}

func TestSnapshotPassesPlayingThrough(t *testing.T) {
	s := New()
	if got := s.Snapshot(7).Playing; got != 7 {
		t.Fatalf("playing = %d, want 7", got)
	}
}

func TestEmptyTabIDCountsVisitNotActive(t *testing.T) {
	s := New()
	s.Beacon("", true)
	snap := s.Snapshot(0)
	if snap.VisitsTotal != 1 || snap.Active != 0 {
		t.Fatalf("got visits=%d active=%d, want 1/0", snap.VisitsTotal, snap.Active)
	}
}

func TestVisitsBucketByDay(t *testing.T) {
	now := time.Date(2026, 12, 9, 23, 59, 0, 0, time.UTC)
	s := New()
	s.now = func() time.Time { return now }
	s.Beacon("x", true) // counts for the 9th
	now = now.Add(2 * time.Minute) // crosses to the 10th
	s.Beacon("y", true)            // counts for the 10th
	snap := s.Snapshot(0)
	if snap.VisitsToday != 1 {
		t.Fatalf("visits today (10th) = %d, want 1", snap.VisitsToday)
	}
	if snap.VisitsTotal != 2 {
		t.Fatalf("visits total = %d, want 2", snap.VisitsTotal)
	}
}
