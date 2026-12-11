#!/bin/bash
# Stage Q. Client service during backfill as a function of the backfill intensity.
# Method of stage I: the test pool goes from size 2 to size 3, the base load runs for 120 s
# from 10 s after the start of the backfill. Conditions, in a different order in each round:
#   base  no backfill
#   b1, b4, b16  osd_max_backfills 1, 4, 16 with osd_recovery_max_active 0 (the default) and
#                osd_mclock_override_recovery_settings true, set in each running OSD with "ceph tell"
#   b64   the limits of the test cluster (64 backfills, 200 active recoveries, from ceph.conf)
#   l10, l20, l50  the limits of the test cluster, mClock profile custom, and
#                osd_mclock_scheduler_background_recovery_lim 0.1, 0.2, 0.5
# The cleanup removes all these settings and returns the pool to size 2.
# Usage: KUBE_CONTEXT=<ctx> ROUNDS=5 ./stage-q.sh <output directory>
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"; K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"; F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock; ROUNDS=${ROUNDS:-5}
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
reset_limits(){
  for o in $OSD_IDS; do for k in osd_max_backfills osd_recovery_max_active osd_mclock_override_recovery_settings; do $T ceph tell osd.$o config unset $k >> "$D/setup.txt" 2>&1; done; done
  $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; $T ceph config rm osd osd_mclock_scheduler_background_recovery_lim >/dev/null 2>&1; }
cleanup(){
  $K exec bench-fio -- pkill fio >/dev/null 2>&1; reset_limits
  for k in osd_op_history_size osd_op_history_duration; do $T ceph config rm osd $k >/dev/null 2>&1; done
  wait_clean 3600; $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 60; effective cleanup; log "cleanup: limits removed, pool size 2, scrub flags cleared. $(head -1 "$D/cleanup-effective.txt")"; echo DONE >> "$D/log"; }
trap cleanup EXIT
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
effective(){ for o in $OSD_IDS; do echo "osd.$o $(for k in osd_op_queue osd_mclock_profile osd_max_backfills osd_recovery_max_active osd_mclock_override_recovery_settings osd_mclock_scheduler_background_recovery_lim osd_mclock_max_capacity_iops_ssd; do $T ceph tell osd.$o config get $k 2>/dev/null | tr -d '\n {}'; echo -n ' '; done)"; done > "$D/$1-effective.txt"; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
apply(){ reset_limits
  case $1 in
    b1|b4|b16) for o in $OSD_IDS; do $T ceph tell osd.$o config set osd_mclock_override_recovery_settings true >> "$D/setup.txt" 2>&1
        $T ceph tell osd.$o config set osd_max_backfills ${1#b} >> "$D/setup.txt" 2>&1; $T ceph tell osd.$o config set osd_recovery_max_active 0 >> "$D/setup.txt" 2>&1; done;;
    l10|l20|l50) $T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1
        $T ceph config set osd osd_mclock_scheduler_background_recovery_lim 0.${1#l} >> "$D/setup.txt" 2>&1;;
  esac; sleep 20; }
run(){ # $1 name, $2 condition
  local t0 bf=yes; [ $2 = base ] && bf=no
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  if ! wait_clean 1800; then log "$1 skipped: cluster not clean"; return 1; fi
  apply $2; effective "$1"; log "$1 begin"; perf "$1" pre
  if [ $bf = yes ]; then $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10; fi
  ( for k in $(seq 1 18); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 7; done > "$D/$1-pgstat.txt" 2>&1 ) &
  $F fio --name=q --ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G $MIX --ramp_time=15 --runtime=120 > "$D/$1-fio.json" 2>"$D/$1-fio.err"
  rc=$?; perf "$1" post; log "$1 end rc=$rc"
  if [ $bf = yes ]; then wait_clean 14400; log "$1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"; fi
  wait; reset_limits; sleep 30
}
log "start rounds=$ROUNDS"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
wait_clean 1800
ORDERS=("base b1 l20 b16 l10 b64 b4 l50" "l50 b4 base b64 l10 b16 l20 b1" "b16 l10 b1 l50 base b4 b64 l20" "b64 l20 b4 base b1 l50 l10 b16" "l10 b16 b64 l20 b4 b1 l50 base")
for r in $(seq 1 $ROUNDS); do
  for c in ${ORDERS[$(( (r-1) % 5 ))]}; do run "Q-$r-$c" $c; done
  log "round $r done"
done
log "all stages done"
