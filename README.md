# ceph-benchmark

Measurements of client latency on a small Ceph cluster with NVMe drives.

The question: Ceph gives each kind of work (client requests, backfill, scrub) a share of an OSD with the mClock scheduler. Below mClock there are more queues: BlueStore, an encryption layer, the I/O scheduler of the Linux kernel, and the queue of the drive. How much do these lower queues change the latency that a client sees while a backfill runs?

Status: work in progress. Stage 1 (noise between identical runs) is complete, see `results/stage1-noise.txt`. All stages ran once, see `results/stages-c-to-g.txt` and the limits listed at its top. Stage G (`scripts/stage-g.sh`) adds the kyber scheduler and repeats the capacity benchmark of each OSD at three sizes.

## Contents

| Path | Content |
|---|---|
| `paper/` | Draft of the paper (LaTeX and PDF) |
| `scripts/` | Scripts that make the test pool and run each stage |
| `k8s/` | The load generator pod |
| `results/` | Summaries of each stage |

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
