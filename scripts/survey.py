#!/usr/bin/env python3
"""Summarize ceph-drift reports from many clusters.

Layout: one directory for each cluster under the survey directory.
  survey/A/drift.json   output of "ceph-drift -json" (required)
  survey/A/meta.json    answers of the operator (optional), for example
                        {"version": "19.2.2", "deploy": "rook", "osds": 24,
                         "media": "nvme", "profile": "balanced",
                         "changed": "yes", "backfill": "no"}

Usage: python3 scripts/survey.py <survey directory> [--latex]
The script prints three tables in Markdown (or LaTeX with --latex):
  1. clusters, with the number of findings by severity
  2. checks, with the number of clusters that have the check and the number of findings
  3. keys, with the number of clusters that have a warning or error on the key
"""
import json
import os
import sys
from collections import Counter, defaultdict

SEVERITIES = ["error", "warn", "info"]
CHECKS = ["stale-scheduler-limit", "local-overrides-mon", "mclock-forces-sleep", "qos-key-ignored",
          "mon-not-applied", "runtime-only", "outside-mon", "mclock-ignores"]
META = ["version", "deploy", "osds", "media", "profile", "changed", "backfill"]


def load(root):
    clusters = []
    for name in sorted(os.listdir(root)):
        d = os.path.join(root, name)
        path = os.path.join(d, "drift.json")
        if not os.path.isfile(path):
            continue
        with open(path) as f:
            findings = json.load(f) or []
        if not isinstance(findings, list):
            sys.exit(f"{path}: expected a JSON list of findings")
        meta = {}
        mpath = os.path.join(d, "meta.json")
        if os.path.isfile(mpath):
            with open(mpath) as f:
                meta = json.load(f)
        clusters.append({"name": name, "findings": findings, "meta": meta})
    return clusters


def table(header, rows, latex):
    if latex:
        out = ["\\begin{tabular}{" + "l" * len(header) + "}", "\\toprule",
               " & ".join(header) + " \\\\", "\\midrule"]
        out += [" & ".join(str(c).replace("_", "\\_") for c in r) + " \\\\" for r in rows]
        out += ["\\bottomrule", "\\end{tabular}"]
    else:
        out = ["| " + " | ".join(header) + " |", "|" + "---|" * len(header)]
        out += ["| " + " | ".join(str(c) for c in r) + " |" for r in rows]
    return "\n".join(out)


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    latex = "--latex" in sys.argv
    if len(args) != 1:
        sys.exit(__doc__)
    clusters = load(args[0])
    if not clusters:
        sys.exit("no drift.json found")
    n = len(clusters)

    rows = []
    for c in clusters:
        sev = Counter(x["severity"] for x in c["findings"])
        rows.append([c["name"]] + [c["meta"].get(k, "") for k in META] + [sev[s] for s in SEVERITIES])
    print(f"Clusters: {n}\n")
    print(table(["cluster"] + META + SEVERITIES, rows, latex))

    per_check = defaultdict(set)
    count = Counter()
    for c in clusters:
        for x in c["findings"]:
            per_check[x["check"]].add(c["name"])
            count[x["check"]] += 1
    order = CHECKS + sorted(set(per_check) - set(CHECKS))
    rows = [[k, f"{len(per_check[k])} of {n}", count[k]] for k in order]
    print("\n" + table(["check", "clusters", "findings"], rows, latex))

    per_key = defaultdict(set)
    for c in clusters:
        for x in c["findings"]:
            if x["severity"] in ("error", "warn"):
                per_key[(x["key"], x["check"])].add(c["name"])
    rows = [[k, chk, f"{len(v)} of {n}"] for (k, chk), v in
            sorted(per_key.items(), key=lambda i: (-len(i[1]), i[0]))]
    print("\n" + table(["key", "check", "clusters"], rows, latex))

    any_warn = sum(1 for c in clusters if any(x["severity"] in ("error", "warn") for x in c["findings"]))
    print(f"\nClusters with at least one warning or error: {any_warn} of {n}")


if __name__ == "__main__":
    main()
