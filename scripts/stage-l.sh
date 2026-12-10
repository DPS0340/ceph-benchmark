#!/bin/bash
# Stage L. Run after stage K. All backfill runs use the method of stage I (pool size 3, one copy removed
# and rebuilt, 120 s of measurement inside the backfill, scheduler none).
#   L1: more repeats of the three conditions of stage I (S stored capacity, C measured capacity,
#       P measured capacity with profile high_client_ops), with diagnosis.
#   L2: three other loads, each with and with no backfill (condition S), two times.
#       rd: 4 KiB, 90% reads. wr: 4 KiB, 30% reads. big: 64 KiB, 70% reads.
#   L3: OSD memory target 4 GiB in place of MEM_OLD, with the virtual machines stopped. Compare with the
#       runs of stage K that had the virtual machines stopped.
# Diagnosis in each run: each 3 s the length of the mClock queues by class and the queue latency counters
# of each OSD. After each run the slowest operations of each OSD with the time of each step.
# L changes these settings and restores them at the end: capacity values, mClock profile, the history
# of slow operations (osd_op_history_*), osd_memory_target, the run strategy of the virtual machines.
# Usage: KUBE_CONTEXT=<ctx> OSD_DEVS="host0:dev host1:dev host2:dev" CAP_OLD="v0 v1 v2" CAP_NEW="v0 v1 v2" \
#        MEM_OLD=<bytes> VMS="namespace/name ..." ./stage-l.sh <output directory> [directory to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock
PARTS=${PARTS:-123}   # which parts to run, for example PARTS=12 or PARTS=3
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
# START_AT=<epoch seconds>: do not start before this time.
if [ -n "$START_AT" ]; then while [ "$(date +%s)" -lt "$START_AT" ]; do sleep 30; done; fi
set_cap(){ local i=0; for v in $1; do $T ceph config set osd.$i osd_mclock_max_capacity_iops_ssd $v >> "$D/setup.txt" 2>&1; i=$((i+1)); done; }
vm_set(){ for v in $VMS; do $KC -n ${v%%/*} patch vm ${v##*/} --type merge -p "{\"spec\":{\"runStrategy\":\"$1\"}}" >> "$D/vm.txt" 2>&1; done; }
vm_state(){ $KC get vmi -A --no-headers 2>/dev/null | awk '{print $2,$4,$5}' | tr '\n' ';'; }
mem(){ for hd in $OSD_DEVS; do h=${hd%%:*}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "free -m | sed -n 2,3p | tr '\n' ' '; ps -o rss= -C ceph-osd | tr '\n' ' '" 2>/dev/null | sed "s/^/$h: /"; echo; done > "$D/mem-$1.txt"; }
cleanup(){
  $K exec bench-fio -- pkill fio >/dev/null 2>&1
  vm_set Always
  set_cap "$CAP_OLD"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1
  for k in osd_op_history_size osd_op_history_duration osd_op_history_slow_op_size osd_op_history_slow_op_threshold; do $T ceph config rm osd $k >/dev/null 2>&1; done
  $T ceph config set osd osd_memory_target $MEM_OLD >/dev/null 2>&1
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 120; log "cleanup: VMs Always ($(vm_state)), capacity, profile, history, memory target restored, pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
sample(){ # $1 run name. One line of JSON for each OSD each 3 s, until the file "$D/$1.stop" exists.
  while [ ! -e "$D/$1.stop" ]; do for o in $OSD_IDS; do $T ceph tell osd.$o perf dump 2>/dev/null | python3 -c '
import json,sys,time
try: j=json.load(sys.stdin)
except Exception: sys.exit(0)
q={}
for k,v in j.items():
    if k.startswith("mclock-shard-queue"):
        for n,x in v.items(): q[n]=q.get(n,0)+x
o=j["osd"]; keep={k:o[k] for k in o if "queue" in k or k in ("op_r","op_w","subop_w","op_r_latency","op_w_latency","subop_w_latency","op_r_process_latency","op_w_process_latency")}
b=j.get("bluestore",{}); bs={k:b[k] for k in b if k in ("kv_flush_lat","kv_commit_lat","kv_sync_lat","commit_lat","throttle_lat","state_kv_queued_lat","state_aio_wait_lat","state_deferred_queued_lat")}
th=j.get("throttle-bluestore_throttle_bytes",{})
print(json.dumps({"t":time.time(),"osd":int(sys.argv[1]),"q":q,"o":keep,"bs":bs,"thr":{k:th.get(k) for k in ("val","max","get_or_fail_fail","wait")}}))' $o >> "$D/$1-samples.jsonl"; done; sleep 2; done; }
slowops(){ for o in $OSD_IDS; do $T ceph tell osd.$o dump_historic_ops_by_duration > "$D/$1-osd$o-slowops.json" 2>/dev/null; done; }
load(){ case $1 in
  mix) echo "--bs=4k --rwmixread=70 --rate_iops=1400,600";;
  rd)  echo "--bs=4k --rwmixread=90 --rate_iops=1800,200";;
  wr)  echo "--bs=4k --rwmixread=30 --rate_iops=600,1400";;
  big) echo "--bs=64k --rwmixread=70 --rate_iops=350,150";; esac; }
COMMON="--ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G --rw=randrw --iodepth=32 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
run(){ # $1 name, $2 condition S|C|P, $3 load, $4 backfill yes|no
  if [ $4 = yes ]; then $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; fi
  case $2 in
    S) set_cap "$CAP_OLD"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1;;
    C) set_cap "$CAP_NEW"; $T ceph config rm osd osd_mclock_profile >/dev/null 2>&1;;
    P) set_cap "$CAP_NEW"; $T ceph config set osd osd_mclock_profile high_client_ops >/dev/null 2>&1;;
  esac
  if [ $4 = yes ]; then sleep 150; else sleep 30; fi
  if ! wait_clean 1800; then log "L $1 skipped: cluster not clean"; return 1; fi
  log "L $1 begin cond=$2 load=$3 backfill=$4"; perf "L-$1" pre; rm -f "$D/L-$1.stop"
  if [ $4 = yes ]; then $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10; fi
  sample "L-$1" &
  ( for k in $(seq 1 18); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 7; done > "$D/L-$1-pgstat.txt" 2>&1 ) &
  $F fio --name=l $COMMON $(load $3) --ramp_time=15 --runtime=120 > "$D/L-$1-fio.json" 2>"$D/L-$1-fio.err"
  rc=$?; touch "$D/L-$1.stop"; perf "L-$1" post; slowops "L-$1"
  log "L $1 end rc=$rc"
  if [ $4 = yes ]; then wait_clean 7200; log "L $1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"; fi
  wait; sleep 45
}
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
$T ceph config set osd osd_op_history_size 300 >/dev/null 2>&1; $T ceph config set osd osd_op_history_duration 200 >/dev/null 2>&1
wait_clean 1800; $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30; wait_clean 7200; sleep 120

if echo $PARTS | grep -q 1; then
########## L1: repeats with diagnosis
i=0; for c in S C P P C S; do i=$((i+1)); run "1-$i-$c-mix-bfyes" $c mix yes; done
log "L1 done"
fi
if echo $PARTS | grep -q 2; then
########## L2: other loads, condition S
i=0; for c in "rd no" "rd yes" "wr yes" "wr no" "big no" "big yes" "big yes" "big no" "wr no" "wr yes" "rd yes" "rd no"; do i=$((i+1)); set -- $c; run "2-$i-S-$1-bf$2" S $1 $2; done
log "L2 done"
fi
if echo $PARTS | grep -q 3; then
########## L3: memory target 4 GiB, virtual machines stopped
t1=$(date +%s); vm_set Halted; log "VMs set to Halted"
t=0; while [ -n "$($KC get vmi -A --no-headers 2>/dev/null)" ] && [ $t -lt 300 ]; do sleep 10; t=$((t+10)); done
log "VMs now: [$(vm_state)]"; mem l3-before
$T ceph config set osd osd_memory_target 4294967296 >> "$D/setup.txt" 2>&1; log "memory target 4 GiB"
wait_clean 1800
$F fio --name=warm $COMMON $(load mix) --runtime=600 > "$D/L-3-warm-fio.json" 2>"$D/L-3-warm.err"; mem l3-warm
i=0; for c in "mix no" "mix yes" "mix yes" "mix no" "mix yes"; do i=$((i+1)); set -- $c; run "3-$i-S-$1-bf$2-mem4g" S $1 $2; done
mem l3-after
$T ceph config set osd osd_memory_target $MEM_OLD >> "$D/setup.txt" 2>&1; log "memory target restored"
vm_set Always; log "VMs set to Always after $(( $(date +%s) - t1 )) s"
t=0; while [ $t -lt 600 ]; do n=$($KC get vmi -A --no-headers 2>/dev/null | grep -c Running); [ "$n" -ge "$(echo $VMS | wc -w)" ] && break; sleep 15; t=$((t+15)); done
log "VMs now: [$(vm_state)]"
fi
log "all stages done"
