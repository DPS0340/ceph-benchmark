# Raw files

One archive for each stage. Each archive has the output files of that stage with names removed.

| Archive | Stage |
|---|---|
| `stage1.tar.gz` | A: five identical runs, client cache on |
| `stage1b.tar.gz` | B: three runs with the client cache off |
| `stage-c.tar.gz` | C: small synchronous writes |
| `stage-def.tar.gz` | D, E, F: first round |
| `stage-de2.tar.gz` | D, E: two more rounds |
| `stage-g.tar.gz` | G: scheduler with backfill (not used), capacity benchmark |
| `stage-h.tar.gz` | H: backfill with a fixed pool size |
| `stage-ij.tar.gz` | I: mClock configurations during backfill. J: background writer |
| `stage-l12.tar.gz` | L1, L2: repeats, other loads, diagnosis |
| `stage-m.tar.gz` | M: sustained write of each OSD |
| `stage-n.tar.gz` | N1 (first try, pinning lost), N2: backfill with a limit on recovery |
| `stage-w.tar.gz` | W: WPQ scheduler |
| `stage-n1b.tar.gz` | N1 (second try): backfill in pools pinned to OSD pairs |
| `stage-o.tar.gz` | O: backfill with the default recovery limits |
| `stage-k.tar.gz` | K: virtual machines running and stopped, capacity benchmark |
| `stage-l3.tar.gz` | L3: OSD memory target 4 GiB |
| `stage-p.tar.gz` | P: one baseline run after the night |
| `stage-r.tar.gz` | R: default recovery limits, a limit on the recovery class, and its removal |
| `stage-s.tar.gz` | S: repeat of the removal test with scheduler queue dumps and three runs after restart |
| `stage-t.tar.gz` | T: three daytime runs with one backfill per OSD and no recovery class limit |
| `stage-u.tar.gz` | U: client service throughout four backfills, two without a recovery class limit and two with a limit of 0.1 |

Kinds of file:

- `*-fio.json`: the JSON output of fio for one run.
- `*-osdN-pre.json`, `*-osdN-post.json`: `ceph tell osd.N perf dump` before and after the run.
- `*-osdN-slowops.json`: the slowest operations of the OSD in the run, with the time of each step.
- `*-samples.jsonl`: queue lengths and latency counters of each OSD, one line each 3 s.
- `*-pgstat.txt`: `ceph pg stat` during the run.
- `*-blkstat-*.txt`: `/sys/block/<device>/stat` of each OSD drive.
- `*-effective.txt`: the scheduler and recovery values that each running OSD reported before the run.
- `*-pq-*.json`: `ceph tell osd.N dump_op_pq_state` before the run or during the load.
- `*-fio-logs.tar.gz`: one value each second from fio. The same values are in the [rates for each second](../stage-u/rate-per-second.csv).
- `*-backfill-epoch.txt`: start and end of the backfill.
- `log`: the times of each step of the stage.

`scripts/publish-raw.py` made these archives. It replaced host names and the names of virtual
machines, removed network addresses and client ids, and reduced each slow operation to its kind,
pool id, duration, and steps. It left out files that list the pools of other users. OSD A, B, C of
the paper are `osd.0`, `osd.1`, `osd.2`, on `host-a`, `host-b`, `host-c`.
