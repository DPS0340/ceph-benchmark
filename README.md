# ceph-benchmark

Measurements and tools from a study of recovery on a small Ceph cluster with consumer NVMe drives.

The study has two drafts. Neither draft is peer reviewed.

| Draft | Question |
|---|---|
| `paper/backfill-starvation-draft.pdf`, "Client Starvation During Backfill" | How much service does a client lose during a backfill, and which recovery settings change that? |
| `paper/config-drift-draft.pdf`, "Configuration Drift in Ceph" | Do the running OSDs use the recovery settings that the cluster declares? |

The study started with a narrower question about the queues below the mClock scheduler of Ceph (BlueStore, encryption, the I/O scheduler of the Linux kernel, the drive). The kernel scheduler made no difference.

Summaries of all stages are in `results/`, and the raw files with host names removed are in `results/raw/`.

## Configuration drift

The cluster declared one set of recovery settings, but the OSDs used other values.

- A removed mClock recovery limit stayed in each running OSD until a restart. The order of removal decides this (stage V). It is reported as [tracker 84391](https://tracker.ceph.com/issues/84391), with fixes in [PR 75242](https://github.com/ceph/ceph/pull/75242) (tentacle) and [PR 75320](https://github.com/ceph/ceph/pull/75320) (squid). With the stale limit, a backfill took about 1600 s.
- The Rook ConfigMap set `osd_recovery_max_single_start` to 1, while the mon database declared 100. Stages X and X2 found no significant effect of the declared value on this cluster (14 runs, p = 0.10).
- mClock set `osd_recovery_sleep` to 0 although the mon database declared 0.1.

`tools/ceph-drift` finds this kind of drift. In a test with planted drift it found all 15 cases in which the drift stayed and gave no false alarms in 12 controls (`results/eval-drift-1.txt`).

If you run a Ceph cluster, please run `ceph-drift` once and send the result. The guide in Korean is `tools/ceph-drift/SHARE.ko.md`.

## Client starvation during backfill

Main results so far. The client is fio with a target rate of 2000 requests per second and at most 32 open requests. The backfill rebuilds one copy of a 150 GiB pool.

| Recovery limits | Rate of the client in a window of 120 s, as a share of the target | Backfill time |
|---|---|---|
| 64 backfills for each OSD (the earlier configuration of this cluster) | 7 to 10% (11 runs) | 171 to 196 s |
| 1 backfill for each OSD | 68 to 100% (13 day runs) | 457 to 584 s |
| 1 backfill and a limit of 0.1 on the recovery class of mClock | 100% (4 runs) | 1619 to 1735 s |

With the client measured for a whole backfill (1 backfill for each OSD), the mean rate equals the target, because fio sends faster after a slow period. The client is below half of its target in 10 to 14% of the seconds with no recovery class limit and in 2% with the limit.

An independent review of draft 5 found errors in the metric, in one control experiment, and in one table. Drafts 6 and 7 correct them. The corrections are in the result files with the date.

## Contents

| Path | Content |
|---|---|
| `paper/` | The two drafts (LaTeX and PDF) |
| `scripts/` | Scripts that make the test pool and run each stage |
| `k8s/` | The load generator pod |
| `results/` | Summaries of each stage |
| `tools/ceph-drift/` | The drift tool, its tests, and the sharing guide |

## Cluster

| Item | Value |
|---|---|
| Ceph | 20.2.4 (Tentacle), deployed with Rook on k3s |
| OSDs | 3, one on each of 3 hosts, BlueStore on dm-crypt on LVM on NVMe |
| Drives | Consumer NVMe drives, 2 TB each, three different models |
| OSD scheduler | mClock, profile `balanced` |
| Kernel | Linux 7.0, I/O scheduler `none` on the NVMe drives |
| Networks | Replication on 10 GbE. Client traffic on a WireGuard overlay |
| Load generator | A fourth host with no OSD, fio 3.35 with the rbd engine |

The cluster also serves other work during the measurements. The scripts do not lower the number of copies of any other pool.

## Method

1. Stage 0 makes a test pool with two copies and a 60 GiB RBD image.
2. Stage 1 writes 50 GiB to the image. Then it repeats one condition five times to measure the noise between runs.
3. Stage 2 compares four conditions: kernel scheduler `none` or `mq-deadline`, with or with no backfill. The backfill starts when the script raises the test pool from two copies to three.
4. Stage 3 adds more schedulers, mClock profiles, and loads. It runs only if stage 2 shows a difference that is larger than the noise.

The load is 4 KiB random I/O, 70% reads, at a fixed rate of 2000 requests per second. Each run has 60 s of warm-up and 300 s of measurement. The scripts record the latency at the client and the latency counters inside each OSD.

## Limits

One cluster, three OSDs, consumer drives of unequal speed, and an encryption layer under each OSD. The results do not show how a large cluster behaves.

## Tools

`tools/ceph-drift` compares the configuration that the cluster declares with the configuration that each OSD uses. See `tools/ceph-drift/README.md`. Its first run on the test cluster is in `results/drift-20261213.txt`. The planted drift test is in `results/eval-drift-1.txt`.
