#!/bin/bash
# Stages I and J. Run after stage H (the filler image must exist in the test pool).
#   I: does the capacity value of mClock change the client latency during backfill?
#      Same backfill as stage H (pool size 3, one copy removed and rebuilt), scheduler none.
#      Conditions: S = capacity values as stored by Ceph, C = capacity values measured again (CAP_NEW),
#                  P = C with the mClock profile high_client_ops.
#      The measurement is 120 s and starts 10 s after the backfill starts, so the backfill covers all of it.
#      I restores the stored capacity values and the profile at the end.
#   J: does the kernel I/O scheduler matter when the drives are saturated?
#      A background job writes 4 KiB blocks to the filler image with no rate limit (4 jobs, depth 64).
#      A foreground job runs the usual fixed-rate load on the test image. Schedulers none, kyber, mq-deadline.
# Usage: KUBE_CONTEXT=<ctx> OSD_DEVS="host0:dev host1:dev host2:dev" CAP_OLD="v0 v1 v2" CAP_NEW="v0 v1 v2" \
#        ./stage-ij.sh <output directory> [directory of a stage to wait for]
#        OSD_DEVS, CAP_OLD, CAP_NEW are in the order of the OSD ids 0 1 2.
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
NDEV=$(echo $OSD_DEVS | wc -w | tr -d ' ')
set_sched(){ for hd in $OSD_DEVS; do h=${hd%%:*}; d=${hd##*:}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "[ $1 = kyber ] && sudo -n modprobe kyber-iosched; echo $1 | sudo -n tee /sys/block/$d/queue/scheduler >/dev/null; cat /sys/block/$d/queue/scheduler" 2>&1 | sed "s/^/$h $d: /" >> "$D/sched.txt"; done; }
blkstat(){ for hd in $OSD_DEVS; do h=${hd%%:*}; d=${hd##*:}; echo "$d $(date +%s) $(ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "cat /sys/block/$d/stat" 2>/dev/null)"; done > "$D/$1-blkstat-$2.txt"; }
set_cap(){ local i=0; for v in $1; do $T ceph config set osd.$i osd_mclock_max_capacity_iops_ssd $v >> "$D/setup.txt" 2>&1; i=$((i+1)); done; }
show_cap(){ for o in $OSD_IDS; do echo "osd.$o $($T ceph tell osd.$o config get osd_mclock_max_capacity_iops_ssd 2>/dev/null | tr -d '\n {}') $($T ceph tell osd.$o config get osd_mclock_profile 2>/dev/null | tr -d '\n {}')"; done > "$D/$1-effective.txt"; }
cleanup(){
  $K exec bench-fio -- pkill fio >/dev/null 2>&1
  set_sched none
  for hd in $OSD_DEVS; do ssh -o BatchMode=yes -o ConnectTimeout=10 "${hd%%:*}" "sudo -n modprobe -r kyber-iosched" 2>/dev/null; done
  set_cap "$CAP_OLD"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  log "cleanup: scheduler none, stored capacity values and default profile restored, pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
RBD="--ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
$T ceph config dump 2>/dev/null | grep -i -E "mclock|backfill|recovery" > "$D/config-before.txt"
wait_clean 1800
log "first backfill to size 3 begin (not measured)"; t0=$(date +%s)
$T ceph osd pool set $POOL size 3 >> "$D/setup.txt" 2>&1; sleep 30; wait_clean 7200
log "first backfill took $(( $(date +%s) - t0 )) s"; sleep 180

########## I: capacity values and backfill
irun(){ # $1 name, $2 condition S|C|P
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800
  case $2 in
    S) set_cap "$CAP_OLD"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1;;
    C) set_cap "$CAP_NEW"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1;;
    P) set_cap "$CAP_NEW"; $T ceph config set osd osd_mclock_profile high_client_ops >/dev/null 2>&1;;
  esac
  sleep 180; show_cap "I-$1"
  if ! wait_clean 1800; then log "I $1 skipped: cluster not clean"; return 1; fi
  log "I $1 begin cond=$2"; perf "I-$1" pre; blkstat "I-$1" pre
  $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10
  ( for k in $(seq 1 30); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 8; $T ceph pg stat 2>/dev/null | grep -q backfill || [ $k -lt 12 ] || break; done > "$D/I-$1-pgstat.txt" 2>&1 ) &
  $F fio --name=i $RBD $MIX --ramp_time=15 --runtime=120 > "$D/I-$1-fio.json" 2>"$D/I-$1-fio.err"
  rc=$?; perf "I-$1" post; blkstat "I-$1" post; echo "$(date +%T) at end: $($T ceph pg stat 2>/dev/null)" > "$D/I-$1-pgstat-at-end.txt"
  log "I $1 end rc=$rc"; wait_clean 7200; log "I $1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"; wait; sleep 60
}
i=0
for c in S C P P C S S C P; do i=$((i+1)); irun "$i-$c" $c; done
set_cap "$CAP_OLD"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; sleep 60
log "I done, stored capacity values restored"

########## J: kernel scheduler with saturated drives
wait_clean 3600; sleep 120
AGG="--ioengine=rbd --clientname=admin --pool=$POOL --rbdname=filler --size=100G --rw=randwrite --bs=4k --iodepth=64 --numjobs=4 --group_reporting --norandommap --randrepeat=0 --time_based --output-format=json"
jrun(){ # $1 name, $2 scheduler
  set_sched $2; sleep 20
  n=$(tail -n $NDEV "$D/sched.txt" | grep -c "\[$2\]"); if [ "$n" != "$NDEV" ]; then log "J $1 skipped: scheduler $2 not active on all drives"; return 1; fi
  wait_clean 1800
  log "J $1 begin sched=$2"; perf "J-$1" pre
  $F fio --name=agg $AGG --runtime=280 > "$D/J-$1-agg.json" 2>"$D/J-$1-agg.err" &
  sleep 30; blkstat "J-$1" pre
  $F fio --name=j $RBD $MIX --ramp_time=30 --runtime=180 > "$D/J-$1-fio.json" 2>"$D/J-$1-fio.err"
  rc=$?; blkstat "J-$1" post; perf "J-$1" post; wait
  log "J $1 end rc=$rc"; sleep 120
}
i=0
for c in none kyber mq-deadline mq-deadline kyber none; do i=$((i+1)); jrun "$i-$c" $c; done
log "all stages done"
