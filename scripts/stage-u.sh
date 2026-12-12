#!/bin/bash
# Stage U. Client service for the whole backfill, not for its first 120 s.
# fio starts first and runs until the backfill ends. The backfill of the third copy starts 30 s after fio.
# When all PGs are clean, the script waits 30 s more and stops fio with SIGINT.
# fio writes one value each second for the rate and the latency (files *_iops.*.log, *_clat.*.log).
#   U-1, U-2  the recovery limits that the OSDs have (1 backfill, 1 active recovery operation)
#   U-3, U-4  mClock profile custom and osd_mclock_scheduler_background_recovery_lim 0.1
# At the end the script removes the profile and restarts each OSD, because stage R showed that the
# effect of the profile stays in a running OSD.
# Usage: KUBE_CONTEXT=<ctx> [WAIT_FOR=<log file>] ./stage-u.sh <output directory>
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"; K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"; F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock; D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
restarts(){ for o in $OSD_IDS; do echo -n "osd.$o=$($K get pods -l "app=rook-ceph-osd,ceph-osd-id=$o" -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null) "; done; }
rm_custom(){ $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; $T ceph config rm osd osd_mclock_scheduler_background_recovery_lim >/dev/null 2>&1; }
effective(){ for o in $OSD_IDS; do echo "osd.$o $(for k in osd_op_queue osd_mclock_profile osd_max_backfills osd_recovery_max_active osd_mclock_override_recovery_settings osd_mclock_scheduler_background_recovery_lim osd_mclock_max_capacity_iops_ssd; do $T ceph tell osd.$o config get $k 2>/dev/null | tr -d '\n {}'; echo -n ' '; done)"; done > "$D/$1-effective.txt"; }
cleanup(){
  $K exec bench-fio -- pkill fio >/dev/null 2>&1; rm_custom
  wait_clean 7200; $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 60; effective cleanup; log "cleanup: custom profile removed, pool size 2, scrub flags cleared, restarts $(restarts). $(head -1 "$D/cleanup-effective.txt")"; echo DONE >> "$D/log"; }
restart_all(){ # $1 = gentle: limit the backfill to one at a time while the pool goes to size 3
  wait_clean 3600 || { log "restart: not clean at start"; return 1; }
  if [ "$1" = gentle ]; then for o in $OSD_IDS; do $T ceph tell osd.$o config set osd_mclock_override_recovery_settings true >/dev/null 2>&1; $T ceph tell osd.$o config set osd_max_backfills 1 >/dev/null 2>&1; $T ceph tell osd.$o config set osd_recovery_max_active 0 >/dev/null 2>&1; done; fi
  $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30
  for o in $OSD_IDS; do
    wait_clean 7200 || { log "restart: not clean before osd.$o"; return 1; }
    local t=0; until $T ceph osd ok-to-stop $o >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 600 ] && { log "restart: osd.$o is not ok to stop"; return 1; }; done
    log "restart osd.$o"; $K delete pod -l "app=rook-ceph-osd,ceph-osd-id=$o" --wait=true >> "$D/setup.txt" 2>&1
    t=0; until $T ceph tell osd.$o config get osd_op_queue >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 900 ] && { log "restart: osd.$o did not come back"; return 1; }; done
    sleep 30; wait_clean 7200 || { log "restart: not clean after osd.$o"; return 1; }
    log "osd.$o is up: $($T ceph tell osd.$o config get osd_max_backfills 2>/dev/null | tr -d '\n {}') $($T ceph tell osd.$o config get osd_recovery_max_active 2>/dev/null | tr -d '\n {}')"
  done; sleep 60; }
pq(){ for o in $OSD_IDS; do $T ceph tell osd.$o dump_op_pq_state > "$D/$1-osd$o-pq-$2.json" 2>/dev/null; done; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
run(){ # $1 name, $2 yes|no backfill
  local t0
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  if ! wait_clean 1800; then log "$1 skipped: cluster not clean"; return 1; fi
  effective "$1"; log "$1 begin restarts $(restarts)"; perf "$1" pre
  if [ $2 = yes ]; then $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10; fi
  pq "$1" pre; ( sleep 70; pq "$1" mid ) &
  ( for k in $(seq 1 18); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 7; done > "$D/$1-pgstat.txt" 2>&1 ) &
  $F fio --name=r --ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G $MIX --ramp_time=15 --runtime=120 > "$D/$1-fio.json" 2>"$D/$1-fio.err"
  rc=$?; perf "$1" post; log "$1 end rc=$rc"
  if [ $2 = yes ]; then wait_clean 14400; log "$1 backfill took $(( $(date +%s) - t0 )) s (time to all clean) restarts $(restarts)"; fi
  wait; sleep 30
}
run_full(){ # $1 name
  local t0 t1
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  if ! wait_clean 1800; then log "$1 skipped: cluster not clean"; return 1; fi
  effective "$1"; log "$1 begin restarts $(restarts)"; perf "$1" pre; pq "$1" pre
  $F sh -c "rm -f /tmp/$1_*.log"
  $F fio --name=r --ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G $MIX --runtime=10800 \
     --write_iops_log=/tmp/$1 --write_lat_log=/tmp/$1 --log_avg_msec=1000 --log_max_value=1 > "$D/$1-fio.json" 2>"$D/$1-fio.err" &
  local fp=$!
  sleep 30; $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); log "$1 backfill start (fio started 30 s before)"
  ( while kill -0 $fp 2>/dev/null; do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 10; done > "$D/$1-pgstat.txt" 2>&1 ) &
  sleep 20; wait_clean 14400; t1=$(date +%s); log "$1 all clean after $((t1 - t0)) s, restarts $(restarts)"
  sleep 30; $F pkill -INT fio >/dev/null 2>&1; wait $fp; log "$1 fio end rc=$?"
  perf "$1" post; $F sh -c "cd /tmp && tar cz $1_*.log" > "$D/$1-fio-logs.tar.gz" 2>/dev/null
  echo "$t0 $t1" > "$D/$1-backfill-epoch.txt"; wait; sleep 30
}
if [ -n "$WAIT_FOR" ]; then w=0; until grep -q DONE "$WAIT_FOR" 2>/dev/null || [ $w -ge 21600 ]; do sleep 60; w=$((w+60)); done; fi
trap cleanup EXIT
log "start U restarts $(restarts)"
$T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
for i in 1 2; do run_full U-$i-default; done
$T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1; $T ceph config set osd osd_mclock_scheduler_background_recovery_lim 0.1 >> "$D/setup.txt" 2>&1; sleep 30
for i in 3 4; do run_full U-$i-lim10; done
rm_custom; sleep 30; log "custom profile removed"
restart_all || exit 1
log "all stages done"
