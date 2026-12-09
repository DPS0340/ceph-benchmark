#!/bin/bash
# Stage G. Run after stage F.
#   G1: kernel I/O scheduler kyber against none, with and with no backfill (same method as F).
#       mq-deadline does not put reads before writes. Kyber does. So kyber is the stronger test.
#   G2: the capacity benchmark of the OSD (`ceph tell osd.N bench`) at three sizes.
#       Ceph measures the mClock capacity with 3000 writes of 4 KiB (about 12 MiB).
#       G2 repeats that size and then writes 10 and 50 times more, to see if the rate holds.
#       G2 raises osd_bench_small_size_max_iops for the test and removes the setting at the end.
#       G2 does not change the stored mClock capacity.
#   G1 loads the kernel module kyber-iosched on each OSD host and unloads it at the end.
# Usage: KUBE_CONTEXT=<ctx> OSD_DEVS="host1:dev host2:dev host3:dev" OSD_IDS="0 1 2" \
#        ./stage-g.sh <output directory> [directory of a stage to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
OSD_IDS=${OSD_IDS:-"0 1 2"}
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
set_sched(){ for hd in $OSD_DEVS; do h=${hd%%:*}; d=${hd##*:}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "[ $1 = kyber ] && sudo -n modprobe kyber-iosched; echo $1 | sudo -n tee /sys/block/$d/queue/scheduler >/dev/null; cat /sys/block/$d/queue/scheduler" 2>&1 | sed "s/^/$h $d: /" >> "$D/sched.txt"; done; }
cleanup(){
  set_sched none
  for hd in $OSD_DEVS; do ssh -o BatchMode=yes -o ConnectTimeout=10 "${hd%%:*}" "sudo -n modprobe -r kyber-iosched" 2>/dev/null; done
  $T ceph config rm osd osd_bench_small_size_max_iops >/dev/null 2>&1
  $T ceph osd pool set bench-mclock size 2 >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  log "cleanup: scheduler none, bench setting removed, pool size 2, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in $OSD_IDS; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
RBD="--ioengine=rbd --clientname=admin --pool=bench-mclock --rbdname=bench0 --size=50G"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'

########## G1: kyber and backfill
grun(){ # $1 name, $2 scheduler, $3 backfill yes|no
  set_sched $2; sleep 20
  n=$(tail -n $(echo $OSD_DEVS | wc -w) "$D/sched.txt" | grep -c "\[$2\]"); if [ "$n" != "$(echo $OSD_DEVS | wc -w | tr -d " ")" ]; then log "G $1 skipped: scheduler $2 not active on all drives"; return 1; fi
  if ! wait_clean 1800; then log "G $1 skipped: cluster not clean"; return 1; fi
  log "G $1 begin sched=$2 backfill=$3"; perf "G-$1" pre
  if [ $3 = yes ]; then $T ceph osd pool set bench-mclock size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 20; fi
  ( sleep 150; $T ceph pg stat > "$D/G-$1-pgstat-mid.txt" 2>&1; $T ceph pg ls-by-pool bench-mclock 2>/dev/null | awk '{print $11}' | sort | uniq -c > "$D/G-$1-pgstates-mid.txt" ) &
  $F fio --name=g $RBD $MIX --ramp_time=60 --runtime=240 > "$D/G-$1-fio.json" 2>"$D/G-$1-fio.err"
  rc=$?; perf "G-$1" post; wait; $T ceph pg stat > "$D/G-$1-pgstat-at-end.txt" 2>&1
  log "G $1 end rc=$rc"
  if [ $3 = yes ]; then
    wait_clean 3600; log "G $1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"
    $T ceph osd pool set bench-mclock size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  else sleep 60; fi
}
i=0
for c in "kyber no" "kyber yes" "none yes" "none no" "none no" "none yes" "kyber yes" "kyber no"; do
  i=$((i+1)); set -- $c; grun "$i-$1-bf$2" $1 $2
done
set_sched none; log "G1 done"

########## G2: capacity benchmark at three sizes
wait_clean 1800; sleep 120
$T ceph config dump 2>/dev/null | grep osd_mclock_max_capacity > "$D/G2-stored-capacity.txt"
$T ceph config set osd osd_bench_small_size_max_iops 200000 >> "$D/G2-setup.txt" 2>&1; sleep 10
for size in 12288000 12288000 12288000 122880000 614400000 12288000; do
  for o in $OSD_IDS; do
    log "G2 osd.$o bench $size begin"
    $T ceph tell osd.$o bench $size 4096 4194304 100 > "$D/G2-osd$o-$size-$(date +%H%M%S).json" 2>> "$D/G2-err.txt"
    log "G2 osd.$o bench $size end rc=$?"; sleep 45
  done
done
$T ceph config rm osd osd_bench_small_size_max_iops >> "$D/G2-setup.txt" 2>&1
log "all stages done"
