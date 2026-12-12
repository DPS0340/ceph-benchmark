"""Count slow client requests in the extracted files of stage-l12.tar.gz.

For the paper, run where.py DIRECTORY L-1-4 L-2-11. Add --window to count
only requests that started in the estimated fio measurement interval.
"""
import argparse
import json
import re
from collections import Counter, defaultdict
from datetime import datetime, timedelta
from pathlib import Path


def longest_step(events):
    """Classify the longest gap between consecutive events, including retries."""
    first_pg = next((i for i, e in enumerate(events) if e["event"] == "reached_pg"),
                    len(events))
    best = timedelta()
    step = "other"
    for i, (a, b) in enumerate(zip(events, events[1:]), start=1):
        gap = datetime.fromisoformat(b["time"]) - datetime.fromisoformat(a["time"])
        if gap <= best:
            continue
        best = gap
        if i <= first_pg or (a["event"], b["event"]) == ("queued_for_pg", "reached_pg"):
            step = "wait before the PG"
        elif b["event"] == "sub_op_commit_rec":
            step = "commit on another OSD"
        elif b["event"] == "op_commit":
            step = "commit on the own drive"
        elif a["event"] == "waiting for peered":
            step = "wait for the PG to peer"
        elif a["event"] == "waiting for degraded object":
            step = "wait for a degraded object"
        else:
            step = "other"
    return step


def fio_window(path):
    fio = json.loads(path.read_text())
    end = fio["timestamp_ms"]
    return (end - fio["jobs"][0]["read"]["runtime"]) / 1000, end / 1000


def report(label, counts):
    total = sum(counts.values())
    steps = Counter()
    kinds = Counter()
    primary = Counter()
    for (step, kind, osd), count in counts.items():
        steps[step] += count
        kinds[kind] += count
        primary[step, osd] += count
    print(f"{label}, {total} requests, {kinds['read']} reads, {kinds['write']} writes")
    print(f"{'Longest step':28} {'Count':>5}  Share  Reads Writes  Primary A/B/C"
          "    Reads A/B/C   Writes A/B/C")
    for step, count in steps.most_common():
        reads = [counts[step, "read", i] for i in range(3)]
        writes = [counts[step, "write", i] for i in range(3)]
        by_osd = [primary[step, i] for i in range(3)]
        splits = "  ".join("/".join(map(str, row)).rjust(12) for row in (by_osd, reads, writes))
        print(f"{step:28} {count:5} {100 * count / total:5.1f}% "
              f"{sum(reads):6} {sum(writes):6}  {splits}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("skip", nargs="*", help="runs to omit, e.g. L-1-4 L-2-11")
    parser.add_argument("--pool", type=int, default=23, help="pool ID (default 23)")
    parser.add_argument("--window", action="store_true", help="use fio start and end estimates")
    parser.add_argument("--by-run", action="store_true", help="also show each run separately")
    args = parser.parse_intermixed_args()
    runs = defaultdict(Counter)
    for path in sorted(args.directory.glob("L-*-bfyes-osd*-slowops.json")):
        stem, suffix = path.name.rsplit("-osd", 1)
        match = re.match(r"L-\d+-\d+", stem)
        if not match or match[0] in args.skip:
            continue
        osd = int(suffix.split("-")[0])
        counts = runs[stem]
        if args.window:
            start, end = fio_window(path.with_name(stem + "-fio.json"))
        for op in json.loads(path.read_text())["ops"]:
            if not op["from_client"] or op["pool_id"] != args.pool or op["duration"] <= 1:
                continue
            if args.window:
                initiated = datetime.fromisoformat(op["initiated_at"]).timestamp()
                if not start <= initiated < end:
                    continue
            counts[longest_step(op["events"]), op["rw"], osd] += 1
    if not runs:
        parser.error("no matching stage L backfill files")
    total = Counter()
    for run, counts in runs.items():
        total.update(counts)
        if args.by_run:
            report(run, counts)
    report(f"{len(runs)} runs, pool {args.pool}", total)


if __name__ == "__main__":
    main()
