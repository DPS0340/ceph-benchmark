#!/bin/bash
# ceph-drift evaluation part 2: the stale scheduler limit (F8) and its control (C3). Based on stage V.
# Each repeat: C3 = set profile custom and recovery limit 0.1, remove the limit first, then the profile.
#              F8 = the same, but remove the profile first, then the limit (leaves the stale limit).
# Each probe starts a backfill of the test pool and runs ceph-drift (with the queue check) at 30 s and 60 s.
# Three repeats, then each OSD restarts one at a time to clear the stale limit.
# Usage: KUBE_CONTEXT=<ctx> ./eval-drift-2.sh <output directory>
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"; K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
OSD_IDS="0 1 2"; POOL=bench-mclock; D=$1; mkdir -p "$D"
LIM=osd_mclock_scheduler_background_recovery_lim
log(){ echo "$(date +%T) $(date +%s) $*" >> "$D/log"; }
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
restarts(){ for o in $OSD_IDS; do echo -n "osd.$o=$($K get pods -l "app=rook-ceph-osd,ceph-osd-id=$o" -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null) "; done; }
effective(){ for o in $OSD_IDS; do echo "osd.$o $(for k in osd_mclock_profile $LIM osd_max_backfills osd_recovery_max_active; do $T ceph tell osd.$o config get $k 2>/dev/null | tr -d '\n {}'; echo -n ' '; done)"; done > "$D/$1-effective.txt"; }
pq(){ for o in $OSD_IDS; do $T ceph tell osd.$o dump_op_pq_state > "$D/$1-osd$o-pq-$2.json" 2>/dev/null; done; }
drift(){ $T /tmp/ceph-drift -json > "$D/$1-$2.json" 2>/dev/null; }
probe(){
  wait_clean 1800 || { log "$1 skipped: not clean"; return 1; }
  effective "$1"; log "$1 begin: $(head -1 "$D/$1-effective.txt")"
  $T ceph osd pool set $POOL size 3 >/dev/null 2>&1
  sleep 30; drift "$1" 30; pq "$1" 30; sleep 20; drift "$1" 60; pq "$1" 60; log "$1 pgstat $($T ceph pg stat 2>/dev/null | cut -c1-150)"
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; log "$1 end restarts $(restarts)"
}
set_custom(){ $T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1; $T ceph config set osd $LIM 0.1 >> "$D/setup.txt" 2>&1; sleep 20; }
cleanup(){
  $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; $T ceph config rm osd $LIM >/dev/null 2>&1
  wait_clean 7200; $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 60; effective cleanup; log "cleanup: custom profile removed, pool size 2, scrub flags cleared, restarts $(restarts). $(head -1 "$D/cleanup-effective.txt")"; echo DONE >> "$D/log"; }
restart_all(){
  wait_clean 3600 || { log "restart: not clean at start"; return 1; }
  $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30
  for o in $OSD_IDS; do
    wait_clean 7200 || { log "restart: not clean before osd.$o"; return 1; }
    local t=0; until $T ceph osd ok-to-stop $o >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 600 ] && { log "restart: osd.$o is not ok to stop"; return 1; }; done
    log "restart osd.$o"; $K delete pod -l "app=rook-ceph-osd,ceph-osd-id=$o" --wait=true >> "$D/setup.txt" 2>&1
    t=0; until $T ceph tell osd.$o config get osd_op_queue >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 900 ] && { log "restart: osd.$o did not come back"; return 1; }; done
    sleep 30; wait_clean 7200 || { log "restart: not clean after osd.$o"; return 1; }
    log "osd.$o is up"
  done; }
trap cleanup EXIT
log "start restarts $(restarts)"
$T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
for r in 1 2 3; do
  set_custom; $T ceph config rm osd $LIM >> "$D/setup.txt" 2>&1; sleep 10; $T ceph config rm osd osd_mclock_profile >> "$D/setup.txt" 2>&1; sleep 20
  probe C3-$r
  set_custom; $T ceph config rm osd osd_mclock_profile >> "$D/setup.txt" 2>&1; sleep 10; $T ceph config rm osd $LIM >> "$D/setup.txt" 2>&1; sleep 20
  probe F8-$r
done
restart_all
probe END
