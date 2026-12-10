#!/bin/bash
# Stages N and W. Control experiments for the cause of the client stalls during backfill.
#   N1 (part N): backfill in pools that are pinned to one pair of OSDs (as in stage E). One pair has no osd.1.
#       Each pool has size 2 and min_size 1. Backfill: set size 1, wait, set size 2. This is not the
#       method of stage H (there two copies stay and the third is rebuilt). Compare the pairs with each other.
#   N2 (part T): backfill in the test pool (method of stage I) with the backfill throttled.
#       T: osd_mclock_override_recovery_settings true, so that the configured limits apply
#          (osd_max_backfills 1, osd_recovery_max_active 1).
#       U: mClock profile custom with osd_mclock_scheduler_background_recovery_lim 0.1.
#   W (part W): the same backfill with the WPQ scheduler in place of mClock. This restarts each OSD two
#      times (one at a time, only when "ceph osd ok-to-stop" allows it).
#      W1: recovery settings as configured (they apply under WPQ). W2: osd_recovery_sleep 0,
#      osd_max_backfills 64, osd_recovery_max_active 10 (close to what mClock uses).
#       Ceph removes a part of the pinning when a pool has size 1, so the script pins the PGs again
#       before each backfill, with the backfill held by the flags nobackfill and norecover.
# The cleanup restores all settings, and restores mClock if the queue was changed.
# Usage: KUBE_CONTEXT=<ctx> CAP_OLD="v0 v1 v2" REC_OLD="<max_backfills> <max_active> <sleep>" PARTS=NT \
#        ./stage-nw.sh <output directory> [directory of a stage to wait for]
#        PARTS selects the parts. The default is NT. Part W runs only when PARTS contains W.
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock; PAIRS="02 01 12"
PARTS=${PARTS:-NT}
PAIR_PGS=${PAIR_PGS:-8}; PAIR_GB=${PAIR_GB:-40}   # PGs and filled GiB of each pinned pool
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
WAITDIR=$2; set -- $REC_OLD; BF_OLD=$1; RA_OLD=$2; SL_OLD=$3
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
restart_all(){ # restart each OSD, one at a time
  for o in $OSD_IDS; do
    wait_clean 3600 || { log "restart: cluster not clean before osd.$o"; return 1; }
    local t=0; until $T ceph osd ok-to-stop $o >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 600 ] && { log "restart: osd.$o is not ok to stop"; return 1; }; done
    log "restart osd.$o"; $K delete pod -l "app=rook-ceph-osd,ceph-osd-id=$o" --wait=true >> "$D/setup.txt" 2>&1
    t=0; until $T ceph tell osd.$o config get osd_op_queue >/dev/null 2>&1; do sleep 10; t=$((t+10)); [ $t -ge 900 ] && { log "restart: osd.$o did not come back"; return 1; }; done
    sleep 30; wait_clean 3600 || { log "restart: cluster not clean after osd.$o"; return 1; }
    log "osd.$o is up with $($T ceph tell osd.$o config get osd_op_queue 2>/dev/null | tr -d '\n {}')"
  done; }
rec_default(){ $T ceph config set osd osd_max_backfills $BF_OLD >/dev/null 2>&1; $T ceph config set osd osd_recovery_max_active $RA_OLD >/dev/null 2>&1; $T ceph config set osd osd_recovery_sleep $SL_OLD >/dev/null 2>&1
  $T ceph config rm osd osd_mclock_override_recovery_settings >/dev/null 2>&1; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1; $T ceph config rm osd osd_mclock_scheduler_background_recovery_lim >/dev/null 2>&1; }
tell_unset(){ for o in $OSD_IDS; do for k in osd_max_backfills osd_recovery_max_active osd_mclock_override_recovery_settings; do $T ceph tell osd.$o config unset $k >> "$D/setup.txt" 2>&1; done; done; }
cleanup(){
  if echo $PARTS | grep -q O; then tell_unset; fi
  $K exec bench-fio -- pkill fio >/dev/null 2>&1
  rec_default
  $T ceph osd unset nobackfill >/dev/null 2>&1; $T ceph osd unset norecover >/dev/null 2>&1
  for k in osd_op_history_size osd_op_history_duration; do $T ceph config rm osd $k >/dev/null 2>&1; done
  if echo $PARTS | grep -q N; then for p in $PAIRS; do $T ceph osd pool delete bench-pair$p bench-pair$p --yes-i-really-really-mean-it >/dev/null 2>&1; done; $T ceph balancer on >/dev/null 2>&1; fi
  if [ -e "$D/queue-changed" ]; then $T ceph config rm osd osd_op_queue >> "$D/setup.txt" 2>&1; restart_all && rm -f "$D/queue-changed"; fi
  local i=0; for v in $CAP_OLD; do $T ceph config set osd.$i osd_mclock_max_capacity_iops_ssd $v >/dev/null 2>&1; i=$((i+1)); done
  wait_clean 3600; $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 60; log "cleanup: queue $($T ceph tell osd.0 config get osd_op_queue 2>/dev/null | tr -d '\n {}'), recovery settings and capacity restored, pair pools $($T ceph osd pool ls 2>/dev/null | grep -c bench-pair), upmap left $($T ceph osd dump 2>/dev/null | grep -c pg_upmap_items), pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
slowops(){ for o in $OSD_IDS; do $T ceph tell osd.$o dump_historic_ops_by_duration > "$D/$1-osd$o-slowops.json" 2>/dev/null; done; }
effective(){ for o in $OSD_IDS; do echo "osd.$o $(for k in osd_op_queue osd_mclock_profile osd_max_backfills osd_recovery_max_active osd_recovery_sleep osd_mclock_override_recovery_settings osd_mclock_scheduler_background_recovery_lim osd_mclock_max_capacity_iops_ssd; do $T ceph tell osd.$o config get $k 2>/dev/null | tr -d '\n {}'; echo -n ' '; done)"; done > "$D/$1-effective.txt"; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
repin(){ # $1 pool, $2 pair: move each PG whose up set is not the pair back to the pair
  $T ceph pg ls-by-pool $1 -f json 2>/dev/null | python3 -c '
import json,sys
j=json.load(sys.stdin); want={int(c) for c in sys.argv[1]}
for pg in j.get("pg_stats", j if isinstance(j,list) else []):
    up=set(pg["up"])
    if up!=want and len(up)==2:
        w=list(up-want); m=list(want-up)
        if len(w)==1 and len(m)==1: print(pg["pgid"], w[0], m[0])' $2 | while read pgid w m; do [ -n "$pgid" ] && $T ceph osd pg-upmap-items $pgid $w $m >> "$D/setup.txt" 2>&1; done; }
upsets(){ $T ceph pg ls-by-pool $1 -f json 2>/dev/null | python3 -c '
import json,sys
j=json.load(sys.stdin); want={int(c) for c in sys.argv[1]}
pgs=j.get("pg_stats", j if isinstance(j,list) else [])
print("yes" if pgs and all(set(pg["up"])==want for pg in pgs) else "no", " ".join(",".join(map(str,pg["up"]))+"/"+",".join(map(str,pg["acting"])) for pg in pgs))' $2; }
run(){ # $1 name, $2 pool, $3 image, $4 size, $5 low size, $6 high size, $7 backfill yes|no
  local t0
  if [ $7 = yes ]; then $T ceph osd pool set $2 size $5 --yes-i-really-mean-it >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120; fi
  if ! wait_clean 1800; then log "$1 skipped: cluster not clean"; return 1; fi
  effective "$1"; log "$1 begin backfill=$7"; perf "$1" pre
  if [ $7 = yes ] && [ -n "$8" ]; then
    # Pinned pool. Ceph removes the upmap entries of the second copy when the pool has size 1.
    # Hold the backfill, raise the size, pin the PGs again, then let the backfill start.
    $T ceph osd set nobackfill >/dev/null 2>&1; $T ceph osd set norecover >/dev/null 2>&1
    $T ceph osd pool set $2 size $6 >/dev/null 2>&1; sleep 8; repin $2 $8; sleep 8
    log "$1 up sets before backfill: $(upsets $2 $8)"
    $T ceph osd unset nobackfill >/dev/null 2>&1; $T ceph osd unset norecover >/dev/null 2>&1; t0=$(date +%s); sleep 10
  elif [ $7 = yes ]; then $T ceph osd pool set $2 size $6 >/dev/null 2>&1; t0=$(date +%s); sleep 10; fi
  ( for k in $(seq 1 18); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 7; done > "$D/$1-pgstat.txt" 2>&1 ) &
  $F fio --name=n --ioengine=rbd --clientname=admin --pool=$2 --rbdname=$3 --size=$4 $MIX --ramp_time=15 --runtime=120 > "$D/$1-fio.json" 2>"$D/$1-fio.err"
  rc=$?; perf "$1" post; slowops "$1"; log "$1 end rc=$rc"
  if [ $7 = yes ]; then wait_clean 14400; log "$1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"; fi
  wait; sleep 45
}
log "start parts=$PARTS"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
$T ceph config set osd osd_op_history_size 300 >/dev/null 2>&1; $T ceph config set osd osd_op_history_duration 200 >/dev/null 2>&1
wait_clean 1800

########## N1: backfill in pools pinned to one pair of OSDs
if echo $PARTS | grep -q N; then
log "N1 setup"; $T ceph balancer off >/dev/null 2>&1
for p in $PAIRS; do
  pool=bench-pair$p
  $T ceph osd pool create $pool $PAIR_PGS $PAIR_PGS replicated replicated_rule --autoscale-mode=off >> "$D/setup.txt" 2>&1
  $T ceph osd pool set $pool size 2 >> "$D/setup.txt" 2>&1; $T ceph osd pool set $pool min_size 1 >> "$D/setup.txt" 2>&1
  $T ceph osd pool application enable $pool rbd >> "$D/setup.txt" 2>&1
  sleep 15
  $T ceph pg ls-by-pool $pool -f json 2>/dev/null > "$D/N-pgs-$pool-before.json"
  python3 - "$D/N-pgs-$pool-before.json" "$p" > "$D/N-upmap-$pool.txt" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); want={int(c) for c in sys.argv[2]}
for pg in j.get("pg_stats", j if isinstance(j,list) else []):
    up=set(pg["up"])
    if up!=want and len(up)==2:
        w=list(up-want); m=list(want-up)
        if len(w)==1 and len(m)==1: print(pg["pgid"], w[0], m[0])
PY
  while read pgid w m; do [ -n "$pgid" ] && $T ceph osd pg-upmap-items $pgid $w $m >> "$D/setup.txt" 2>&1; done < "$D/N-upmap-$pool.txt"
  sleep 20; wait_clean 300
  $T rbd create $pool/img --size $((PAIR_GB+5))G >> "$D/setup.txt" 2>&1
  log "N1 fill $pool begin"
  $F fio --name=fill --ioengine=rbd --clientname=admin --pool=$pool --rbdname=img --rw=write --bs=4M --iodepth=8 --size=${PAIR_GB}G --rate=300m --output-format=json > "$D/N-fill-$pool.json" 2>"$D/N-fill-$pool.err"
  log "N1 fill $pool end rc=$?"
done
pinned(){ $T ceph pg ls-by-pool bench-pair$1 -f json 2>/dev/null | python3 -c '
import json,sys
j=json.load(sys.stdin); want={int(c) for c in sys.argv[1]}
pgs=j.get("pg_stats", j if isinstance(j,list) else [])
print("yes" if pgs and all(set(pg["acting"])<=want for pg in pgs) else "no", " ".join(",".join(map(str,pg["acting"])) for pg in pgs))' $1; }
wait_clean 600; sleep 120; i=0
for p in 02 01 12 12 01 02; do i=$((i+1))
  log "N1 pair$p placement before: $(pinned $p)"
  run "N1-$i-pair$p-bfyes" bench-pair$p img ${PAIR_GB}G 1 2 yes $p
  log "N1 pair$p placement after: $(pinned $p)"
done
for p in $PAIRS; do $T ceph osd pool delete bench-pair$p bench-pair$p --yes-i-really-really-mean-it >> "$D/setup.txt" 2>&1; done
$T ceph balancer on >/dev/null 2>&1; log "N1 done, pair pools removed, upmap left $($T ceph osd dump 2>/dev/null | grep -c pg_upmap_items)"; wait_clean 600; sleep 60
fi

########## N2: throttled backfill in the test pool
if echo $PARTS | grep -q T; then
$T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30; wait_clean 7200; sleep 120; i=0
for c in T U U T; do i=$((i+1)); rec_default
  case $c in
    T) $T ceph config set osd osd_mclock_override_recovery_settings true >> "$D/setup.txt" 2>&1;;
    U) $T ceph config set osd osd_mclock_profile custom >> "$D/setup.txt" 2>&1; $T ceph config set osd osd_mclock_scheduler_background_recovery_lim 0.1 >> "$D/setup.txt" 2>&1;;
  esac
  sleep 30; run "N2-$i-$c-bfyes" $POOL bench0 50G 2 3 yes
done
rec_default; log "N2 done, recovery settings restored"; sleep 60
fi

########## W: WPQ in place of mClock
if echo $PARTS | grep -q W; then
$T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30; wait_clean 7200
touch "$D/queue-changed"; $T ceph config set osd osd_op_queue wpq >> "$D/setup.txt" 2>&1
if restart_all; then
  run "W-1-wpq-bfno" $POOL bench0 50G 2 3 no
  run "W-2-wpq-asconfigured-bfyes" $POOL bench0 50G 2 3 yes
  run "W-3-wpq-asconfigured-bfyes" $POOL bench0 50G 2 3 yes
  $T ceph config set osd osd_recovery_sleep 0 >/dev/null 2>&1; $T ceph config set osd osd_max_backfills 64 >/dev/null 2>&1; $T ceph config set osd osd_recovery_max_active 10 >/dev/null 2>&1
  run "W-4-wpq-open-bfyes" $POOL bench0 50G 2 3 yes
  run "W-5-wpq-open-bfyes" $POOL bench0 50G 2 3 yes
  rec_default
  run "W-6-wpq-bfno" $POOL bench0 50G 2 3 no
else log "W skipped: restart failed"; fi
log "W done"
fi
########## O: backfill with the recovery limits of a default Ceph installation
# On the test cluster the file ceph.conf of the OSDs sets osd_max_backfills 64 and
# osd_recovery_max_active 200. A value in ceph.conf wins over "ceph config set". This part sets
# the defaults (1 and 0) in each running OSD with "ceph tell", and removes them at the end.
if echo $PARTS | grep -q O; then
$T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30; wait_clean 7200; sleep 60
tell_defaults(){ for o in $OSD_IDS; do $T ceph tell osd.$o config set osd_mclock_override_recovery_settings true >> "$D/setup.txt" 2>&1; $T ceph tell osd.$o config set osd_max_backfills 1 >> "$D/setup.txt" 2>&1; $T ceph tell osd.$o config set osd_recovery_max_active 0 >> "$D/setup.txt" 2>&1; done; }
for i in 1 2 3; do tell_defaults; run "O-$i-backfills1-bfyes" $POOL bench0 50G 2 3 yes; done
tell_unset; log "O done"
fi
log "all stages done"
