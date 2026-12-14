package main

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
)

// Source gives the raw outputs of ceph commands, keyed by a file name.
type Source interface {
	Get(name string, args ...string) ([]byte, error)
}

// CLISource runs the ceph command. It can save each output for a later run with -from.
type CLISource struct {
	Bin     string
	SaveDir string
}

func (c *CLISource) Get(name string, args ...string) ([]byte, error) {
	out, err := exec.Command(c.Bin, args...).Output()
	if err != nil {
		return nil, fmt.Errorf("%s %v: %w", c.Bin, args, err)
	}
	if c.SaveDir != "" {
		if err := os.MkdirAll(c.SaveDir, 0o755); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(c.SaveDir, name), out, 0o644); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// DirSource reads outputs that CLISource saved.
type DirSource struct{ Dir string }

func (d DirSource) Get(name string, _ ...string) ([]byte, error) {
	return os.ReadFile(filepath.Join(d.Dir, name))
}

// MonEntry is one row of "ceph config dump".
type MonEntry struct {
	Section            string `json:"section"`
	Name               string `json:"name"`
	Value              string `json:"value"`
	Mask               string `json:"mask"`
	CanUpdateAtRuntime bool   `json:"can_update_at_runtime"`
}

// ShowEntry is one row of "ceph config show osd.N".
type ShowEntry struct {
	Name   string `json:"name"`
	Value  string `json:"value"`
	Source string `json:"source"`
}

// OSD holds what one OSD reports.
type OSD struct {
	ID      int
	Show    map[string]ShowEntry
	Queued  []QueuedReq // requests waiting in the mClock queues
	PQRead  bool
	Version string
}

// Snapshot is everything the checks need.
type Snapshot struct {
	Mon      []MonEntry
	OSDs     []OSD
	Versions []string
}

func Collect(src Source, readPQ bool) (*Snapshot, error) {
	s := &Snapshot{}
	b, err := src.Get("config-dump.json", "config", "dump", "-f", "json")
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(b, &s.Mon); err != nil {
		return nil, fmt.Errorf("config dump: %w", err)
	}
	b, err = src.Get("osd-ls.json", "osd", "ls", "-f", "json")
	if err != nil {
		return nil, err
	}
	var ids []int
	if err := json.Unmarshal(b, &ids); err != nil {
		return nil, fmt.Errorf("osd ls: %w", err)
	}
	if b, err = src.Get("versions.json", "versions", "-f", "json"); err == nil {
		var v struct {
			OSD map[string]int `json:"osd"`
		}
		if json.Unmarshal(b, &v) == nil {
			for k := range v.OSD {
				s.Versions = append(s.Versions, k)
			}
		}
	}
	for _, id := range ids {
		o := OSD{ID: id, Show: map[string]ShowEntry{}}
		who := "osd." + strconv.Itoa(id)
		b, err := src.Get("config-show-"+who+".json", "config", "show", who, "-f", "json")
		if err != nil {
			return nil, err
		}
		var rows []ShowEntry
		if err := json.Unmarshal(b, &rows); err != nil {
			return nil, fmt.Errorf("config show %s: %w", who, err)
		}
		for _, r := range rows {
			o.Show[r.Name] = r
		}
		if readPQ {
			if b, err := src.Get("pq-"+who+".json", "tell", who, "dump_op_pq_state"); err == nil {
				o.Queued = ParseQueued(b)
				o.PQRead = true
			}
		}
		s.OSDs = append(s.OSDs, o)
	}
	return s, nil
}

// QueuedReq is the head request of one mClock client record.
// Count is the number of requests that wait in that record.
type QueuedReq struct {
	Class    int
	LimitTag float64
	Count    int
}

// The scheduler dump of Ceph 18 to 21 prints each client record as text.
// Ceph 21 adds the class name after the id, as in "class_id: 0 (background_recovery)".
// A record with waiting requests shows up as
// "record:{ ClientRec:: client:{ class_id: <n> ... } prev_tag:{ ... } req_count:<k> top_req:{ ClientReq:: tag:{ ... l:<tag> }".
// The dump repeats the same head request in its heap views (reservation_top, ready_top, limit_top and others),
// so the parser reads only the "record:" entries.
var recordRe = regexp.MustCompile(`record:\{ ClientRec:: client:\{ class_id: (\d+)[^}]*\} prev_tag:\{[^}]*\} req_count:(\d+) top_req:\{ ClientReq:: tag:\{ RequestTag:: [^}]*? l:([^ ]+) \}`)

func ParseQueued(b []byte) []QueuedReq {
	var out []QueuedReq
	for _, m := range recordRe.FindAllSubmatch(b, -1) {
		l, err := strconv.ParseFloat(string(m[3]), 64)
		if err != nil {
			l = 0 // "min" or "max" means no limit tag
		}
		c, _ := strconv.Atoi(string(m[1]))
		n, _ := strconv.Atoi(string(m[2]))
		out = append(out, QueuedReq{Class: c, LimitTag: l, Count: n})
	}
	return out
}
