package main

import (
	"fmt"
	"testing"
	"time"
)

func mk(ns, name, cluster, phase string, age time.Duration, now time.Time) backup {
	var b backup
	b.Metadata.Namespace, b.Metadata.Name = ns, name
	b.Metadata.CreationTimestamp = now.Add(-age)
	b.Spec.Cluster.Name = cluster
	b.Status.Phase = phase
	return b
}

func names(bs []backup) []string {
	var out []string
	for _, b := range bs {
		out = append(out, b.Metadata.Namespace+"/"+b.Metadata.Name)
	}
	return out
}

func TestSelectForDeletion(t *testing.T) {
	now := time.Date(2026, 12, 15, 12, 0, 0, 0, time.UTC)
	day := 24 * time.Hour
	var items []backup
	// db/pg: 10 completed daily backups, 40..49 days old. All are past the
	// cutoff, so only the newest 7 (40..46) survive and 47..49 go.
	for i := 40; i < 50; i++ {
		items = append(items, mk("db", fmt.Sprintf("pg-%d", i), "pg", "completed", time.Duration(i)*day, now))
	}
	items = append(items,
		mk("db", "pg-running-old", "pg", "running", 90*day, now), // in progress: kept
		mk("db", "pg-empty-old", "pg", "", 90*day, now),          // not picked up: kept
		mk("db", "pg-failed-old", "pg", "failed", 60*day, now),   // failed and old: deleted
		mk("db", "pg-failed-new", "pg", "failed", 3*day, now),    // failed but young: kept
		mk("other", "pg-50", "pg", "completed", 50*day, now),     // same cluster name, other namespace: own quota, kept
		mk("db", "solo-old", "solo", "completed", 100*day, now),  // only backup of its cluster: kept
	)
	got := names(selectForDeletion(items, now, 35*day, 7))
	want := []string{"db/pg-failed-old", "db/pg-49", "db/pg-48", "db/pg-47"}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestNothingYoungIsDeleted(t *testing.T) {
	now := time.Now()
	items := []backup{mk("db", "a", "pg", "completed", time.Hour, now), mk("db", "b", "pg", "failed", 34*24*time.Hour, now)}
	if got := selectForDeletion(items, now, 35*24*time.Hour, 0); len(got) != 0 {
		t.Fatalf("deleted young backups: %v", names(got))
	}
}
