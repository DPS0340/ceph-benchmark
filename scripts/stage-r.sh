#!/bin/bash
# Stage R. Measurements from a clean OSD state, after the recovery limits left the OSD configuration file.
# Step 1 (only with FIX_OVERRIDE=1): remove osd_max_backfills and osd_recovery_max_active from the Rook
#   config override (a copy of the old ConfigMap is saved in the output directory), then restart each OSD.
# Step 2: base load during the backfill of the third copy of the test pool (method of stage I):
#   A  5 runs with the recovery limits that the OSDs now have (the defaults of Ceph)
#   B  3 runs with mClock profile custom and osd_mclock_scheduler_background_recovery_lim 0.1
#   C  2 runs after these two settings were removed again (is the backfill still slow?)
#   Then each OSD is restarted again, and D is 1 run as A (does a restart clear it?).
# Each OSD is restarted alone, with the test pool at size 3, only when "ceph osd ok-to-stop" allows it.
# The restart count of each OSD container is logged before and after each run.
# The ConfigMap text must end with a newline. Without it Ceph cannot read ceph.conf and an OSD pod
# does not start. The first run of this script made that mistake, and osd.0 was down for 20 minutes.
# Usage: KUBE_CONTEXT=<ctx> [FIX_OVERRIDE=1 | RESTART_FIRST=1] ./stage-r.sh <output directory>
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
trap cleanup EXIT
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
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
run(){ # $1 name, $2 yes|no backfill
  local t0
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  if ! wait_clean 1800; then log "$1 skipped: cluster not clean"; return 1; fi
  effective "$1"; log "$1 begin restarts $(restarts)"; perf "$1" pre
  if [ $2 = yes ]; then $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10; fi
  ( for k in $(seq 1 18); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 7; done > "$D/$1-pgstat.txt" 2>&1 ) &
  $F fio --name=r --ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G $MIX --ramp_time=15 --runtime=120 > "$D/$1-fio.json" 2>"$D/$1-fio.err"
  rc=$?; perf "$1" post; log "$1 end rc=$rc"
  if [ $2 = yes ]; then wait_clean 14400; log "$1 backfill took $(( $(date +%s) - t0 )) s (time to all clean) restarts $(restarts)"; fi
  wait; sleep 30
}
log "start restarts $(restarts)"
if [ "$FIX_OVERRIDE" = 1 ]; then
  $K get cm rook-config-override -o yaml > "$D/rook-config-override-before.yaml"
  NEW=$($K get cm rook-config-override -o jsonpath='{.data.config}' | grep -v -E '^\s*(osd_max_backfills|osd_recovery_max_active)\s*=')
  $K create cm rook-config-override --from-literal=config="$NEW"$'\n' --dry-run=client -o yaml | $K apply -f - >> "$D/setup.txt" 2>&1
  log "override now: $($K get cm rook-config-override -o jsonpath='{.data.config}' | tr '\n' ';')"
  restart_all gentle || exit 1
fi
# RESTART_FIRST=1: only restart each OSD (the override was changed before).
if [ "$RESTART_FIRST" = 1 ]; then restart_all gentle || exit 1; fi
$T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
run R-A0-base no
for i in 1 2 3 4 5; do run R-A$i-default yes; done
$T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1; $T ceph config set osd osd_mclock_scheduler_background_recovery_lim 0.1 >> "$D/setup.txt" 2>&1; sleep 30
for i in 1 2 3; do run R-B$i-lim10 yes; done
rm_custom; sleep 30; log "custom profile removed"
run R-C0-base no
for i in 1 2; do run R-C$i-after-removal yes; done
restart_all || exit 1
run R-D1-after-restart yes
log "all stages done"
