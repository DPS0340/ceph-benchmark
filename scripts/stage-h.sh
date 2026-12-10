#!/bin/bash
# Stage H. Backfill test with a fixed number of copies. It replaces the backfill part of F and G.
# Faults of F and G that H removes:
#   1. F and G compared a pool of size 2 with a pool that grows to size 3. H keeps the target size 3 in
#      both conditions. "no" measures the clean pool of size 3. "yes" removes one copy (size 2), waits,
#      and sets size 3 again. The measurement starts 15 s later. During the backfill the PGs are
#      undersized and degraded, so the repair work is in the background recovery class of mClock.
#   2. In F and G the backfill ended before the measurement ended. H adds a filler image, so the backfill
#      takes longer, and H measures 210 s only. H records `ceph pg stat` each 15 s to show the overlap.
# Schedulers: none and kyber. Order: none/no, none/yes, kyber/yes, kyber/no, and the reverse.
# H loads the kernel module kyber-iosched on each OSD host and unloads it at the end.
# At the end the pool is at size 2 again. The filler image stays in the pool.
# Usage: KUBE_CONTEXT=<ctx> OSD_DEVS="host1:dev host2:dev host3:dev" FILL_GB=100 \
#        ./stage-h.sh <output directory> [directory of a stage to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS=${OSD_IDS:-"0 1 2"}; FILL_GB=${FILL_GB:-100}; POOL=bench-mclock
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
NDEV=$(echo $OSD_DEVS | wc -w | tr -d ' ')
set_sched(){ for hd in $OSD_DEVS; do h=${hd%%:*}; d=${hd##*:}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "[ $1 = kyber ] && sudo -n modprobe kyber-iosched; echo $1 | sudo -n tee /sys/block/$d/queue/scheduler >/dev/null; cat /sys/block/$d/queue/scheduler" 2>&1 | sed "s/^/$h $d: /" >> "$D/sched.txt"; done; }
cleanup(){
  set_sched none
  for hd in $OSD_DEVS; do ssh -o BatchMode=yes -o ConnectTimeout=10 "${hd%%:*}" "sudo -n modprobe -r kyber-iosched" 2>/dev/null; done
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  log "cleanup: scheduler none, pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
RBD="--ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'

# filler image, written once
if ! $T rbd info $POOL/filler >/dev/null 2>&1; then
  $T rbd create $POOL/filler --size $((FILL_GB+10))G >> "$D/setup.txt" 2>&1
  log "fill ${FILL_GB}G begin"
  $F fio --name=fill --ioengine=rbd --clientname=admin --pool=$POOL --rbdname=filler --rw=write --bs=4M --iodepth=8 --size=${FILL_GB}G --rate=200m --output-format=json > "$D/fill.json" 2>"$D/fill.err"
  log "fill end rc=$?"
fi
wait_clean 1800
log "first backfill to size 3 begin (not measured)"; t0=$(date +%s)
$T ceph osd pool set $POOL size 3 >> "$D/setup.txt" 2>&1; sleep 30; wait_clean 7200
log "first backfill took $(( $(date +%s) - t0 )) s"; sleep 180
$T ceph df detail 2>/dev/null | grep -E "POOL|$POOL" > "$D/df.txt"

hrun(){ # $1 name, $2 scheduler, $3 backfill yes|no
  if [ $3 = yes ]; then
    $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 180
  fi
  set_sched $2; sleep 20
  n=$(tail -n $NDEV "$D/sched.txt" | grep -c "\[$2\]"); if [ "$n" != "$NDEV" ]; then log "H $1 skipped: scheduler $2 not active on all drives"; return 1; fi
  if ! wait_clean 1800; then log "H $1 skipped: cluster not clean"; return 1; fi
  log "H $1 begin sched=$2 backfill=$3"; perf "H-$1" pre
  if [ $3 = yes ]; then $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 15; fi
  ( for k in $(seq 1 16); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 13; done > "$D/H-$1-pgstat.txt" 2>&1 ) &
  $F fio --name=h $RBD $MIX --ramp_time=30 --runtime=180 > "$D/H-$1-fio.json" 2>"$D/H-$1-fio.err"
  rc=$?; perf "H-$1" post; echo "$(date +%T) at end: $($T ceph pg stat 2>/dev/null)" > "$D/H-$1-pgstat-at-end.txt"; wait
  log "H $1 end rc=$rc"
  if [ $3 = yes ]; then wait_clean 7200; log "H $1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"; sleep 120; else sleep 60; fi
}
i=0
for c in "none no" "none yes" "kyber yes" "kyber no" "kyber no" "kyber yes" "none yes" "none no"; do
  i=$((i+1)); set -- $c; hrun "$i-$1-bf$2" $1 $2
done
log "all stages done"
