package main

import (
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"
)

// Severity of a finding.
type Severity string

const (
	Info  Severity = "info"
	Warn  Severity = "warn"
	Error Severity = "error"
)

// Finding is one place where the declared and the used configuration differ.
type Finding struct {
	Severity Severity `json:"severity"`
	Check    string   `json:"check"`
	OSD      int      `json:"osd"`
	Key      string   `json:"key,omitempty"`
	Declared string   `json:"declared,omitempty"`
	Used     string   `json:"used,omitempty"`
	Source   string   `json:"source,omitempty"`
	Message  string   `json:"message"`
}

// Sources in "ceph config show" that do not come from the mon config database.
var localSources = map[string]string{
	"file":     "a local ceph.conf (with Rook: the rook-config-override ConfigMap)",
	"cmdline":  "the command line of the daemon",
	"env":      "the environment of the daemon",
	"override": "a runtime change (ceph tell or injectargs), lost on restart",
}

// Recovery options that mClock manages, with their Ceph defaults.
var mclockRecoveryKeys = map[string]string{
	"osd_max_backfills":           "1",
	"osd_recovery_max_active":     "0",
	"osd_recovery_max_active_hdd": "3",
	"osd_recovery_max_active_ssd": "10",
}

// QoS limit keys by scheduler class id (background_recovery=0, background_best_effort=1, client=3).
var limitKeyByClass = map[int]string{
	0: "osd_mclock_scheduler_background_recovery_lim",
	1: "osd_mclock_scheduler_background_best_effort_lim",
	3: "osd_mclock_scheduler_client_lim",
}

// Limits of the built-in profiles in Ceph 18 to 21 (0 means no limit).
var profileLimits = map[string]map[int]float64{
	"balanced":          {0: 0, 1: 0.9, 3: 0},
	"high_client_ops":   {0: 0, 1: 0.7, 3: 0},
	"high_recovery_ops": {0: 0, 1: 0, 3: 0},
}

// monValue gives the value that the mon config database declares for osd.N.
// It returns masked=true if a masked entry exists, because the tool cannot resolve masks.
func monValue(mon []MonEntry, id int, key string) (val string, found, masked, runtime bool) {
	rank := -1
	for _, e := range mon {
		if e.Name != key {
			continue
		}
		r, ok := map[string]int{"global": 0, "osd": 1, "osd." + strconv.Itoa(id): 2}[e.Section]
		if !ok {
			continue
		}
		if e.Mask != "" {
			masked = true
			continue
		}
		if r > rank {
			rank, val, found, runtime = r, e.Value, true, e.CanUpdateAtRuntime
		}
	}
	return
}

func sameValue(a, b string) bool {
	if a == b {
		return true
	}
	fa, ea := strconv.ParseFloat(a, 64)
	fb, eb := strconv.ParseFloat(b, 64)
	if ea == nil && eb == nil {
		return fa == fb
	}
	return strings.EqualFold(a, b)
}

func monKeys(mon []MonEntry) []string {
	seen := map[string]bool{}
	var keys []string
	for _, e := range mon {
		if !seen[e.Name] {
			seen[e.Name] = true
			keys = append(keys, e.Name)
		}
	}
	sort.Strings(keys)
	return keys
}

// Check runs every check on the snapshot.
func Check(s *Snapshot) []Finding {
	var out []Finding
	for _, o := range s.OSDs {
		out = append(out, checkSources(s, o)...)
		out = append(out, checkNotApplied(s, o)...)
		out = append(out, checkMclock(s, o)...)
		out = append(out, checkStaleLimit(s, o)...)
	}
	sort.SliceStable(out, func(i, j int) bool {
		order := map[Severity]int{Error: 0, Warn: 1, Info: 2}
		if order[out[i].Severity] != order[out[j].Severity] {
			return order[out[i].Severity] < order[out[j].Severity]
		}
		return out[i].OSD < out[j].OSD
	})
	return out
}

// Options that the daemon sets for itself at start-up. They are not operator settings.
var startupKeys = map[string]bool{
	"daemonize": true, "no_config_file": true, "mon_host": true, "setuser": true,
	"setgroup": true, "crush_location": true, "keyring": true, "log_to_stderr": true,
	"err_to_stderr": true, "log_to_file": true, "default_log_to_stderr": true,
	"default_err_to_stderr": true, "default_log_to_file": true, "id": true,
	"foreground": true, "public_addr": true, "cluster_addr": true, "osd_uuid": true,
}

// mClock sets the sleep options to 0 at the override level.
func mclockSleep(o OSD, key string) bool {
	isSleep := strings.HasSuffix(key, "_sleep") || strings.Contains(key, "_sleep_")
	return isSleep && used(o, "osd_op_queue", "mclock_scheduler") == "mclock_scheduler"
}

// checkSources finds values that come from outside the mon config database.
func checkSources(s *Snapshot, o OSD) []Finding {
	var out []Finding
	names := make([]string, 0, len(o.Show))
	for n := range o.Show {
		names = append(names, n)
	}
	sort.Strings(names)
	for _, n := range names {
		e := o.Show[n]
		where, local := localSources[e.Source]
		if !local || startupKeys[n] {
			continue
		}
		mv, found, _, _ := monValue(s.Mon, o.ID, n)
		f := Finding{OSD: o.ID, Key: n, Used: e.Value, Source: e.Source}
		switch {
		case e.Source == "override" && mclockSleep(o, n):
			if !found || sameValue(mv, e.Value) {
				continue
			}
			f.Severity, f.Check, f.Declared = Warn, "mclock-forces-sleep", mv
			f.Message = "mClock is in use and sets this sleep to 0, so the mon value has no effect"
		case (e.Source == "cmdline" || e.Source == "env") && !found:
			continue
		case found && !sameValue(mv, e.Value):
			f.Severity, f.Check, f.Declared = Warn, "local-overrides-mon", mv
			f.Message = "the mon config database declares another value, but the OSD uses the value from " + where
		case e.Source == "override":
			f.Severity, f.Check = Warn, "runtime-only"
			f.Message = "set by " + where
		default:
			f.Severity, f.Check = Info, "outside-mon"
			f.Message = "set in " + where + ". \"ceph config dump\" does not show it"
		}
		out = append(out, f)
	}
	return out
}

// checkNotApplied finds mon values that the OSD does not use.
func checkNotApplied(s *Snapshot, o OSD) []Finding {
	var out []Finding
	for _, k := range monKeys(s.Mon) {
		mv, found, masked, runtime := monValue(s.Mon, o.ID, k)
		if !found || masked {
			continue
		}
		e, shown := o.Show[k]
		if shown && sameValue(e.Value, mv) {
			continue
		}
		if shown && localSources[e.Source] != "" {
			continue // reported by checkSources
		}
		f := Finding{Severity: Warn, Check: "mon-not-applied", OSD: o.ID, Key: k, Declared: mv}
		if shown {
			f.Used, f.Source = e.Value, e.Source
		}
		if !runtime {
			f.Message = "declared in the mon config database but not in use. The option does not change at runtime, so the OSD needs a restart"
		} else {
			f.Message = "declared in the mon config database but not in use"
		}
		if !shown && runtime {
			continue // not every option in the database applies to an OSD
		}
		out = append(out, f)
	}
	return out
}

func used(o OSD, key, def string) string {
	if e, ok := o.Show[key]; ok {
		return e.Value
	}
	return def
}

// checkMclock finds settings that mClock ignores.
func checkMclock(s *Snapshot, o OSD) []Finding {
	if used(o, "osd_op_queue", "mclock_scheduler") != "mclock_scheduler" {
		return nil
	}
	var out []Finding
	profile := used(o, "osd_mclock_profile", "balanced")
	if used(o, "osd_mclock_override_recovery_settings", "false") != "true" {
		keys := make([]string, 0, len(mclockRecoveryKeys))
		for k := range mclockRecoveryKeys {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			mv, found, _, _ := monValue(s.Mon, o.ID, k)
			e, shown := o.Show[k]
			if !found && !(shown && localSources[e.Source] != "") {
				continue
			}
			d := mv
			if !found {
				d = e.Value
			}
			if sameValue(d, mclockRecoveryKeys[k]) {
				continue
			}
			out = append(out, Finding{Severity: Info, Check: "mclock-ignores", OSD: o.ID, Key: k, Declared: d,
				Used: used(o, k, ""), Message: "mClock is in use and osd_mclock_override_recovery_settings is false, so mClock manages this option"})
		}
	}
	if profile != "custom" {
		for _, k := range monKeys(s.Mon) {
			if !strings.HasPrefix(k, "osd_mclock_scheduler_") {
				continue
			}
			if mv, found, _, _ := monValue(s.Mon, o.ID, k); found {
				out = append(out, Finding{Severity: Warn, Check: "qos-key-ignored", OSD: o.ID, Key: k, Declared: mv,
					Message: "the profile is " + profile + ", so the OSD ignores this QoS option and removes it"})
			}
		}
	}
	return out
}

// checkStaleLimit finds queued requests that wait for a limit that the configuration no longer has
// (https://tracker.ceph.com/issues/84391).
func checkStaleLimit(s *Snapshot, o OSD) []Finding {
	if !o.PQRead {
		return nil
	}
	profile := used(o, "osd_mclock_profile", "balanced")
	count := map[int]int{}
	for _, q := range o.Queued {
		if q.LimitTag > 0 {
			count[q.Class] += q.Count
		}
	}
	var out []Finding
	classes := []int{0, 1, 3}
	for _, c := range classes {
		if count[c] == 0 {
			continue
		}
		key := limitKeyByClass[c]
		lim := 0.0
		if p, ok := profileLimits[profile]; ok {
			lim = p[c]
		} else if v, err := strconv.ParseFloat(used(o, key, "0"), 64); err == nil {
			lim = v
		}
		if lim > 0 {
			continue
		}
		out = append(out, Finding{Severity: Error, Check: "stale-scheduler-limit", OSD: o.ID, Key: key,
			Declared: "0 (no limit, profile " + profile + ")", Used: fmt.Sprintf("a limit tag at the head of %d queued requests", count[c]),
			Message: "the scheduler still applies a limit that the configuration removed. Restart the OSD (Ceph 18 to 20, tracker issue 84391)"})
	}
	return out
}

func exitCode(fs []Finding) int {
	code := 0
	for _, f := range fs {
		switch f.Severity {
		case Error:
			return 2
		case Warn:
			code = 1
		}
	}
	return code
}

func printText(w io.Writer, s *Snapshot, fs []Finding) {
	for _, v := range s.Versions {
		fmt.Fprintf(w, "OSD version: %s\n", v)
	}
	if len(fs) == 0 {
		fmt.Fprintln(w, "No drift found.")
		return
	}
	for _, f := range fs {
		fmt.Fprintf(w, "%-5s osd.%d %s %s\n", f.Severity, f.OSD, f.Check, f.Key)
		if f.Declared != "" {
			fmt.Fprintf(w, "      declared: %s\n", f.Declared)
		}
		if f.Used != "" {
			fmt.Fprintf(w, "      used:     %s (source %s)\n", f.Used, orDash(f.Source))
		}
		fmt.Fprintf(w, "      %s\n", f.Message)
	}
	n := map[Severity]int{}
	for _, f := range fs {
		n[f.Severity]++
	}
	fmt.Fprintf(w, "%d errors, %d warnings, %d notes\n", n[Error], n[Warn], n[Info])
}

func orDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}
