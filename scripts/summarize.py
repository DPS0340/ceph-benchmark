#!/usr/bin/env python3
"""Summarize runs of one stage. Usage: summarize.py <directory> [prefix]"""
import json, glob, os, statistics as st, sys
d = sys.argv[1]; prefix = sys.argv[2] if len(sys.argv) > 2 else "run"
KEYS = ("op_r_latency", "op_w_latency", "op_r_process_latency", "op_w_process_latency", "subop_w_latency")
PCT = ("50.000000", "90.000000", "99.000000", "99.900000")
rows = []
for f in sorted(glob.glob(os.path.join(d, prefix + "*-fio.json"))):
    name = os.path.basename(f)[:-9]
    try:
        j = json.load(open(f))["jobs"][0]
    except Exception as e:
        print(name, "unreadable", e); continue
    r = {}
    for rw in ("read", "write"):
        p = j[rw]["clat_ns"].get("percentile", {})
        r[rw] = [j[rw]["iops"]] + [p.get(k, float("nan")) / 1e6 for k in PCT]
    o = {}
    for n in (0, 1, 2):
        try:
            a = json.load(open(os.path.join(d, f"{name}-osd{n}-pre.json")))["osd"]
            b = json.load(open(os.path.join(d, f"{name}-osd{n}-post.json")))["osd"]
        except Exception:
            continue
        o[n] = {}
        for k in KEYS:
            if k not in a or k not in b:
                o[n][k] = (float("nan"), 0); continue
            dc = b[k]["avgcount"] - a[k]["avgcount"]; ds = b[k]["sum"] - a[k]["sum"]
            o[n][k] = (ds / dc * 1e3 if dc else float("nan"), dc)
    rows.append((name, r, o))
    R, W = r["read"], r["write"]
    print(f"{name}: read iops={R[0]:.0f} p50={R[1]:.2f} p90={R[2]:.2f} p99={R[3]:.2f} p99.9={R[4]:.2f} ms"
          f" | write iops={W[0]:.0f} p50={W[1]:.2f} p90={W[2]:.2f} p99={W[3]:.2f} p99.9={W[4]:.2f} ms")
    for n in sorted(o):
        x = o[n]
        print(f"   osd.{n}: read {x['op_r_latency'][0]:.3f} ms (n={x['op_r_latency'][1]}),"
              f" write {x['op_w_latency'][0]:.3f} ms (n={x['op_w_latency'][1]}),"
              f" read process {x['op_r_process_latency'][0]:.3f}, write process {x['op_w_process_latency'][0]:.3f},"
              f" replica write {x['subop_w_latency'][0]:.3f} ms (n={x['subop_w_latency'][1]})")
def spread(label, x):
    x = [v for v in x if v == v]
    if len(x) < 2: return
    m = st.mean(x)
    print(f"{label}: mean={m:.3f} min={min(x):.3f} max={max(x):.3f} cv={100*st.pstdev(x)/m:.1f}% range={100*(max(x)-min(x))/m:.1f}%")
if len(rows) >= 2:
    print("--- spread over", len(rows), "runs (ms)")
    for rw in ("read", "write"):
        for i, nm in ((1, "p50"), (2, "p90"), (3, "p99"), (4, "p99.9")):
            spread(f"client {rw} {nm}", [r[1][rw][i] for r in rows])
    for n in (0, 1, 2):
        for k in ("op_r_latency", "op_w_latency", "subop_w_latency"):
            spread(f"osd.{n} {k}", [r[2][n][k][0] for r in rows if n in r[2]])
