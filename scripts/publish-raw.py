#!/usr/bin/env python3
"""Copy the raw files of one stage to a public directory with names removed.

Usage: publish-raw.py <stage directory> <output directory> <map file>
The map file is JSON: {"real name": "public name", ...}. It stays out of the repository.

What the script does with each file:
  *slowops.json     keeps kind, pool id, read or write, duration, start time, and the steps of each
                    operation. Drops the description (object names, client ids) and the client address.
  other JSON files  replaces the names of the map, IPv4 addresses, client ids, and UUIDs in all strings.
  text files, log   the same replacements.
  skipped           *.err, *.stop, *setup.txt, vm.txt, env.txt, df-*.txt (they list other pools),
                    pgs-*.json, upmap-*.txt
The script then searches the output for the names of the map and for patterns of addresses,
object names, and client ids. It prints each hit and exits with status 1 if a hit exists.
"""
import json, os, re, sys

src, dst, mapfile = sys.argv[1], sys.argv[2], sys.argv[3]
names = json.load(open(mapfile))
order = sorted(names, key=len, reverse=True)
IP = re.compile(r"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b")
CLIENT = re.compile(r"client\.\d{3,}")
UUID = re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b")
SKIP = re.compile(r"(\.err|\.stop|setup\.txt|vm\.txt|upmap-left\.txt|env\.txt)$|pgs-.*\.json$|upmap-.*\.txt$|^df-.*\.txt$")

def scrub(text):
    for real in order:
        text = re.sub(re.escape(real), names[real], text, flags=re.I)
    return UUID.sub("UUID", CLIENT.sub("client.N", IP.sub("ADDR", text)))

def walk(x):
    if isinstance(x, str): return scrub(x)
    if isinstance(x, list): return [walk(v) for v in x]
    if isinstance(x, dict): return {scrub(k): walk(v) for k, v in x.items()}
    return x

def slowops(j):
    out = {k: v for k, v in j.items() if k != "ops"}
    out["ops"] = []
    for op in j.get("ops", []):
        d = op.get("description", "")
        m = re.search(r" (\d+)\.[0-9a-f]+ ", d)
        td = op.get("type_data", {})
        out["ops"].append({
            "kind": d.split("(")[0].split(" ")[0],
            "from_client": d.startswith("osd_op(client"),
            "pool_id": int(m.group(1)) if m else None,
            "rw": "write" if "+write" in d else ("read" if "+read" in d else None),
            "initiated_at": op.get("initiated_at"), "duration": op.get("duration"),
            "flag_point": scrub(str(td.get("flag_point", ""))),
            "events": [{"event": scrub(e.get("event", "")), "time": e.get("time")} for e in td.get("events", [])]})
    return out

def loads_many(text):
    dec, i, out = json.JSONDecoder(), 0, []
    while i < len(text):
        while i < len(text) and text[i].isspace(): i += 1
        if i >= len(text): break
        obj, i = dec.raw_decode(text, i); out.append(obj)
    return out

os.makedirs(dst, exist_ok=True)
kept, skipped = [], []
for f in sorted(os.listdir(src)):
    p = os.path.join(src, f)
    if not os.path.isfile(p) or SKIP.search(f) or os.path.getsize(p) == 0:
        skipped.append(f); continue
    text = open(p, errors="replace").read()
    try:
        if f.endswith("slowops.json"):
            body = json.dumps(slowops(json.loads(text)))
        elif f.endswith(".json") or f.endswith(".jsonl"):
            body = "\n".join(json.dumps(walk(o)) for o in loads_many(text))
        else:
            body = scrub(text)
    except ValueError:
        skipped.append(f); continue
    open(os.path.join(dst, scrub(f)), "w").write(body + ("" if body.endswith("\n") else "\n")); kept.append(f)

bad = [re.compile(re.escape(n), re.I) for n in order] + [IP, CLIENT, UUID, re.compile(r"rbd_data|rbd_header|/Users/|/home/|[\w.]+@[\w.]+\.\w+")]
hits = 0
for f in sorted(os.listdir(dst)):
    for n, line in enumerate(open(os.path.join(dst, f), errors="replace"), 1):
        for b in bad:
            m = b.search(line)
            if m: hits += 1; print("HIT %s:%d %s" % (f, n, line[max(0, m.start() - 30):m.end() + 30].strip()))
print("%s: kept %d files, skipped %d, hits %d" % (os.path.basename(src.rstrip("/")), len(kept), len(skipped), hits))
sys.exit(1 if hits else 0)
