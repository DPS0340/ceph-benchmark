#!/bin/bash
# Stages S and T. Both use the method of stage R (base load during the backfill of the third copy).
# PART=S  Does a removed recovery class limit stay in the OSD? Restart each OSD, then:
#           S-A1      1 run with the default limits
#           S-B1      1 run with mClock profile custom and osd_mclock_scheduler_background_recovery_lim 0.1
#           S-C1      1 run after the two settings were removed
#           restart of each OSD, then S-D1 to S-D3 as S-A1
#         Each run saves "ceph tell osd.N dump_op_pq_state" before the backfill and 70 s into the load.
# PART=T  Stage R gave other values than stage O for the same limits. T repeats part A of stage R at
#         night: 1 baseline and 3 runs with the default limits, with no restart before.
# PART=X  Effect of osd_recovery_max_single_start: the ConfigMap gives 1, the mon database declares 100.
#         6 runs that alternate 1 and 100 (set with "ceph tell ... config set", removed at the end).
# PART=X2 Repeat of X in the balanced order 100 1 1 100 100 1 1 100.
# START_AT=HH:MM waits until that time. WAIT_FOR=<log file> waits until that file has the line DONE.
# Usage: KUBE_CONTEXT=<ctx> PART=S|T [START_AT=HH:MM] [WAIT_FOR=<file>] ./stage-st.sh <output directory>
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"; K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"; F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock; D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
restarts(){ for o in $OSD_IDS; do echo -n "osd.$o=$($K get pods -l "app=rook-ceph-osd,ceph-osd-id=$o" -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null) "; done; }
rm_custom(){ $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; $T ceph config rm osd osd_mclock_scheduler_background_recovery_lim >/dev/null 2>&1; }
effective(){ for o in $OSD_IDS; do echo "osd.$o $(for k in osd_op_queue osd_mclock_profile osd_max_backfills osd_recovery_max_active osd_mclock_override_recovery_settings osd_mclock_scheduler_background_recovery_lim osd_mclock_max_capacity_iops_ssd osd_recovery_max_single_start; do $T ceph tell osd.$o config get $k 2>/dev/null | tr -d '\n {}'; echo -n ' '; done)"; done > "$D/$1-effective.txt"; }
cleanup(){
  $K exec bench-fio -- pkill fio >/dev/null 2>&1; rm_custom
  case "$PART" in X|X2) ;; *) false;; esac && for o in $OSD_IDS; do $T ceph tell osd.$o config unset osd_recovery_max_single_start >/dev/null 2>&1; done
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
if [ -n "$START_AT" ]; then sleep $(python3 -c "import datetime as d,sys; n=d.datetime.now(); h,m=map(int,sys.argv[1].split(':')); t=n.replace(hour=h,minute=m,second=0,microsecond=0); t+=d.timedelta(days=(t<=n)); print(int((t-n).total_seconds()))" "$START_AT"); fi
if [ -n "$WAIT_FOR" ]; then w=0; until grep -q DONE "$WAIT_FOR" 2>/dev/null || [ $w -ge 14400 ]; do sleep 60; w=$((w+60)); done; fi
trap cleanup EXIT
log "start $PART restarts $(restarts)"
$T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
if [ "$PART" = S ]; then
  restart_all || exit 1
  run S-A1-default yes
  $T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1; $T ceph config set osd osd_mclock_scheduler_background_recovery_lim 0.1 >> "$D/setup.txt" 2>&1; sleep 30
  run S-B1-lim10 yes
  rm_custom; sleep 30; log "custom profile removed"
  run S-C1-after-removal yes
  restart_all || exit 1
  for i in 1 2 3; do run S-D$i-after-restart yes; done
elif [ "$PART" = X ]; then
  setss(){ for o in $OSD_IDS; do $T ceph tell osd.$o config set osd_recovery_max_single_start $1 >/dev/null 2>&1; done; log "max_single_start set to $1"; }
  for i in 1 2 3; do setss 1; run X-$i-ss1 yes; setss 100; run X-$i-ss100 yes; done
elif [ "$PART" = X2 ]; then
  setss(){ for o in $OSD_IDS; do $T ceph tell osd.$o config set osd_recovery_max_single_start $1 >/dev/null 2>&1; done; log "max_single_start set to $1"; }
  n=0; for v in 100 1 1 100 100 1 1 100; do n=$((n+1)); setss $v; run X2-$n-ss$v yes; done
else
  run T-0-base no
  for i in 1 2 3; do run T-$i-default yes; done
fi
log "all stages done"
