#!/bin/bash
# Stage K. The same measurements with the KubeVirt virtual machines running and stopped.
# Question: is the slow OSD slow because of the drive, or because the virtual machine on its host
# takes memory, processor time, and I/O?
# Steps: pool to size 3. With the VMs on: two baseline runs, the capacity benchmark of each OSD.
#        Stop the VMs (runStrategy Halted), wait 300 s. With the VMs off: two baseline runs, the capacity
#        benchmark, two backfill runs (same as stage I, condition S). Start the VMs again (runStrategy Always).
# The backfill runs with the VMs on are the S runs of stage I.
# Usage: KUBE_CONTEXT=<ctx> OSD_DEVS="host0:dev host1:dev host2:dev" VMS="namespace/name namespace/name" \
#        ./stage-k.sh <output directory> [directory of a stage to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS="0 1 2"; POOL=bench-mclock
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
# START_AT=<epoch seconds>: do not start before this time.
if [ -n "$START_AT" ]; then while [ "$(date +%s)" -lt "$START_AT" ]; do sleep 30; done; fi
vm_set(){ for v in $VMS; do $KC -n ${v%%/*} patch vm ${v##*/} --type merge -p "{\"spec\":{\"runStrategy\":\"$1\"}}" >> "$D/vm.txt" 2>&1; done; }
vm_state(){ $KC get vmi -A --no-headers 2>/dev/null | awk '{print $2,$4,$5}' | tr '\n' ';'; }
mem(){ for hd in $OSD_DEVS; do h=${hd%%:*}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "free -m | sed -n 2,3p | tr '\n' ' '; ps -o rss= -C ceph-osd | tr '\n' ' '" 2>/dev/null | sed "s/^/$h: /"; echo; done > "$D/mem-$1.txt"; }
cleanup(){
  vm_set Always
  $T ceph config rm osd osd_bench_small_size_max_iops >/dev/null 2>&1
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  sleep 180; log "cleanup: VMs set to Always ($(vm_state)), pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
RBD="--ioengine=rbd --clientname=admin --pool=$POOL --rbdname=bench0 --size=50G"
base(){ # $1 name
  wait_clean 1800; log "K $1 begin"; perf "K-$1" pre
  $F fio --name=k $RBD $MIX --ramp_time=30 --runtime=180 > "$D/K-$1-fio.json" 2>"$D/K-$1-fio.err"
  rc=$?; perf "K-$1" post; log "K $1 end rc=$rc"; sleep 30; }
bench(){ # $1 label
  for size in 12288000 12288000 12288000 614400000; do for o in $OSD_IDS; do
    $T ceph tell osd.$o bench $size 4096 4194304 100 > "$D/K-bench-$1-osd$o-$size-$(date +%H%M%S).json" 2>> "$D/bench-err.txt"; sleep 20
  done; done; log "K bench $1 done"; }
bf(){ # $1 name
  $T ceph osd pool set $POOL size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 150
  log "K $1 begin (backfill)"; perf "K-$1" pre
  $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 10
  ( for k in $(seq 1 30); do echo "$(date +%T) $($T ceph pg stat 2>/dev/null)"; sleep 8; $T ceph pg stat 2>/dev/null | grep -q backfill || [ $k -lt 12 ] || break; done > "$D/K-$1-pgstat.txt" 2>&1 ) &
  $F fio --name=k $RBD $MIX --ramp_time=15 --runtime=120 > "$D/K-$1-fio.json" 2>"$D/K-$1-fio.err"
  rc=$?; perf "K-$1" post; log "K $1 end rc=$rc"; wait_clean 7200; log "K $1 backfill took $(( $(date +%s) - t0 )) s"; wait; sleep 30; }
log "start; VMs: $(vm_state)"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'
$T ceph config set osd osd_bench_small_size_max_iops 200000 >/dev/null 2>&1
wait_clean 1800; $T ceph osd pool set $POOL size 3 >/dev/null 2>&1; sleep 30; wait_clean 7200; sleep 180
mem vm-on; base 1-vmon-base; base 2-vmon-base; bench vmon
t0=$(date +%s); vm_set Halted; log "VMs set to Halted"
t=0; while [ -n "$($KC get vmi -A --no-headers 2>/dev/null)" ] && [ $t -lt 300 ]; do sleep 10; t=$((t+10)); done
log "VMs now: [$(vm_state)]"; sleep 300; mem vm-off
base 3-vmoff-base; base 4-vmoff-base; bench vmoff; bf 5-vmoff-bfyes; bf 6-vmoff-bfyes
vm_set Always; log "VMs set to Always after $(( $(date +%s) - t0 )) s"
t=0; while [ $t -lt 600 ]; do n=$($KC get vmi -A --no-headers 2>/dev/null | grep -c Running); [ "$n" -ge "$(echo $VMS | wc -w)" ] && break; sleep 15; t=$((t+15)); done
log "VMs now: [$(vm_state)]"; log "all stages done"
