#!/bin/bash
# Stage 1: fill the test image, then repeat one condition five times.
# The repeats give the run-to-run noise. Later stages compare against it.
# Usage: KUBE_CONTEXT=<context> ./stage1-noise.sh <output directory>
K="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT} -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
cleanup(){ $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1; log "scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
RBD="--ioengine=rbd --clientname=admin --pool=bench-mclock --rbdname=bench0"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
log "fill begin"
$F fio --name=fill $RBD --rw=write --bs=4M --iodepth=8 --size=50G --rate=200m --output-format=json > "$D/fill.json" 2>"$D/fill.err"
log "fill end rc=$?"
for i in $(seq 1 30); do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -v "active+clean;" || break; sleep 10; done
log "pg: $s"
sleep 120
for i in 1 2 3 4 5; do
  log "run $i begin"
  for o in 0 1 2; do $T ceph tell osd.$o perf dump > "$D/run$i-osd$o-pre.json" 2>/dev/null; done
  $F fio --name=noise$i $RBD --rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --size=50G --norandommap --randrepeat=0 --ramp_time=60 --runtime=300 --time_based --percentile_list=50:90:99:99.9 --output-format=json > "$D/run$i-fio.json" 2>"$D/run$i-fio.err"
  rc=$?
  for o in 0 1 2; do $T ceph tell osd.$o perf dump > "$D/run$i-osd$o-post.json" 2>/dev/null; done
  log "run $i end rc=$rc"
  sleep 60
done
log "all runs done"
