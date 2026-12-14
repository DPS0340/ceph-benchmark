package main

import (
	"os"
	"testing"
)

func load(t *testing.T, dir string) []Finding {
	t.Helper()
	s, err := Collect(DirSource{Dir: "testdata/" + dir}, true)
	if err != nil {
		t.Fatal(err)
	}
	return Check(s)
}

func has(fs []Finding, check, key string) bool {
	for _, f := range fs {
		if f.Check == check && f.Key == key {
			return true
		}
	}
	return false
}

func TestStaleCluster(t *testing.T) {
	fs := load(t, "stale")
	want := []struct{ check, key string }{
		{"stale-scheduler-limit", "osd_mclock_scheduler_background_recovery_lim"},
		{"local-overrides-mon", "osd_max_backfills"},
		{"outside-mon", "osd_recovery_op_priority"},
		{"runtime-only", "osd_heartbeat_grace"},
		{"qos-key-ignored", "osd_mclock_scheduler_client_res"},
		{"mclock-ignores", "osd_max_backfills"},
		{"mon-not-applied", "bluestore_cache_size"},
		{"mclock-forces-sleep", "osd_recovery_sleep"},
	}
	for _, w := range want {
		if !has(fs, w.check, w.key) {
			t.Errorf("missing %s for %s", w.check, w.key)
		}
	}
	if has(fs, "mon-not-applied", "osd_pool_default_size") {
		t.Error("an option the OSD does not read was reported")
	}
	for _, f := range fs {
		if f.Key == "daemonize" {
			t.Error("a start-up option was reported")
		}
	}
	if fs[0].Severity != Error || exitCode(fs) != 2 {
		t.Errorf("first finding %v, exit %d", fs[0], exitCode(fs))
	}
}

func TestCleanCluster(t *testing.T) {
	if fs := load(t, "clean"); len(fs) != 0 {
		t.Errorf("want no findings, got %v", fs)
	}
}

func TestParseQueued(t *testing.T) {
	b := []byte(`record:{ ClientRec:: client:{ class_id: 0 client_id: 0 profile_id: 0 } prev_tag:{ RequestTag:: ready:false r:1.0 p:2.0 l:80000.0 } req_count:3 top_req:{ ClientReq:: tag:{ RequestTag:: ready:false r:1.0 p:2.0 l:80456.1478 } client:{ class_id: 0 client_id: 0 profile_id: 0 } } } ` +
		`{ reservation_top:{ ClientRec:: client:{ class_id: 0 client_id: 0 profile_id: 0 } prev_tag:{ RequestTag:: ready:false r:1.0 p:2.0 l:80000.0 } req_count:3 top_req:{ ClientReq:: tag:{ RequestTag:: ready:false r:1.0 p:2.0 l:80456.1478 } client:{ class_id: 0 client_id: 0 profile_id: 0 } } } ` +
		`record:{ ClientRec:: client:{ class_id: 3 client_id: 0 profile_id: 0 } prev_tag:{ RequestTag:: ready:false r:1.0 p:2.0 l:0.0000 } req_count:1 top_req:{ ClientReq:: tag:{ RequestTag:: ready:true r:1.0 p:2.0 l:0.0000 } client:{ class_id: 3 `)
	q := ParseQueued(b)
	if len(q) != 2 || q[0].Class != 0 || q[0].LimitTag <= 0 || q[0].Count != 3 || q[1].Class != 3 || q[1].LimitTag != 0 || q[1].Count != 1 {
		t.Errorf("got %+v", q)
	}
}

// Ceph 21 adds the class name after the class id, for example
// "class_id: 0 (background_recovery)". Both dumps come from fresh Ceph 21.2.0
// clusters during backfill. The idle dump has no waiting request. The queued
// dump was taken with a recovery limit of 0.1 in place: one recovery request
// waits on osd.2 with a limit tag.
func TestParseQueuedCeph21(t *testing.T) {
	idle, err := os.ReadFile("testdata/pq-ceph21-idle.json")
	if err != nil {
		t.Fatal(err)
	}
	if q := ParseQueued(idle); len(q) != 0 {
		t.Errorf("idle dump: want no queued requests, got %+v", q)
	}
	queued, err := os.ReadFile("testdata/pq-ceph21-queued.txt")
	if err != nil {
		t.Fatal(err)
	}
	q := ParseQueued(queued)
	if len(q) != 1 || q[0].Class != 0 || q[0].LimitTag <= 0 || q[0].Count != 1 {
		t.Errorf("queued dump: got %+v", q)
	}
}
