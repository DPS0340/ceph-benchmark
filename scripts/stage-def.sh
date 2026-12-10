#!/bin/bash
# Stages D, E, F. Run after stage 1b.
#   D: one volume from each storage class, same load on each (cost of file system and encryption layers)
#   E: three pools, each pinned to one pair of OSDs (cost of a slow drive in the replica set)
#   F: kernel I/O scheduler none or mq-deadline, with or with no backfill (set SKIP_F=1 to stop after E)
# Usage: KUBE_CONTEXT=<ctx> LOAD_NODE=<node> OSD_DEVS="host1:dev host2:dev host3:dev" \
#        STORAGE_CLASSES="sc1 sc2 ..." ./stage-def.sh <output directory> [directory of a stage to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
set_sched(){ for hd in $OSD_DEVS; do h=${hd%%:*}; d=${hd##*:}; ssh -o BatchMode=yes -o ConnectTimeout=10 "$h" "echo $1 | sudo -n tee /sys/block/$d/queue/scheduler >/dev/null; cat /sys/block/$d/queue/scheduler" 2>&1 | sed "s/^/$h $d: /" >> "$D/sched.txt"; done; }
cleanup(){
  set_sched none
  $T ceph balancer on >/dev/null 2>&1
  $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1
  log "cleanup: scheduler none, balancer on, scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
wait_clean(){ # $1 = max seconds
  local t=0; while [ $t -lt "$1" ]; do s=$($T ceph pg stat 2>/dev/null); echo "$s" | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
perf(){ for o in 0 1 2; do $T ceph tell osd.$o perf dump > "$D/$1-osd$o-$2.json" 2>/dev/null; done; }
MIX="--rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --norandommap --randrepeat=0 --time_based --percentile_list=50:90:99:99.9 --output-format=json"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf'

########## D: storage classes
log "D setup"
$KC create namespace ceph-bench >> "$D/D-setup.txt" 2>&1
OKSC=""
for sc in $STORAGE_CLASSES; do
cat <<YAML | $KC apply -f - >> "$D/D-setup.txt" 2>&1
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: d-$sc, namespace: ceph-bench}
spec: {accessModes: [ReadWriteOnce], storageClassName: $sc, resources: {requests: {storage: 20Gi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: d-$sc, namespace: ceph-bench}
spec:
  nodeSelector: {kubernetes.io/hostname: ${LOAD_NODE}}
  restartPolicy: Never
  containers:
  - name: fio
    image: quay.io/ceph/ceph:v20.2.1
    command: ["/bin/sh","-c","trap : TERM INT; sleep infinity & wait"]
    volumeMounts: [{mountPath: /mnt/v, name: v}]
  volumes: [{name: v, persistentVolumeClaim: {claimName: d-$sc}}]
YAML
done
for sc in $STORAGE_CLASSES; do
  if $KC -n ceph-bench wait --for=condition=Ready pod/d-$sc --timeout=300s >> "$D/D-setup.txt" 2>&1; then
    S="$KC -n ceph-bench exec d-$sc --"
    $S sh -c "dnf -q -y install fio fio-engine-libaio >/dev/null 2>&1; fio --version; findmnt -no SOURCE,FSTYPE,OPTIONS /mnt/v; lsblk -o NAME,TYPE,SIZE 2>/dev/null | grep -E 'rbd|crypt' " >> "$D/D-setup.txt" 2>&1
    log "D layout $sc begin"
    $S fio --name=layout --filename=/mnt/v/f --rw=write --bs=4M --size=10G --ioengine=libaio --direct=1 --iodepth=8 --rate=200m --output-format=json > "$D/D-layout-$sc.json" 2>"$D/D-layout-$sc.err"
    log "D layout $sc end rc=$?"; OKSC="$OKSC $sc"
  else log "D skip $sc (pod not ready)"; $KC -n ceph-bench describe pod d-$sc 2>&1 | tail -8 >> "$D/D-setup.txt"; fi
done
sleep 90
for i in 1 2; do
  order="$OKSC"; [ $i = 2 ] && order=$(echo $OKSC | tr ' ' '\n' | awk '{a[NR]=$0} END{for(i=NR;i>0;i--)print a[i]}' | tr '\n' ' ')
  for sc in $order; do
    S="$KC -n ceph-bench exec d-$sc --"
    log "D mix $sc $i begin"; perf "D-mix-$sc-$i" pre
    $S fio --name=mix --filename=/mnt/v/f --size=10G --ioengine=libaio --direct=1 $MIX --ramp_time=30 --runtime=180 > "$D/D-mix-$sc-$i-fio.json" 2>"$D/D-mix-$sc-$i-fio.err"
    rc=$?; perf "D-mix-$sc-$i" post; log "D mix $sc $i end rc=$rc"; sleep 20
    log "D fsync $sc $i begin"
    $S fio --name=fsync --directory=/mnt/v --rw=write --ioengine=sync --fdatasync=1 --bs=2300 --size=100m --runtime=60 --time_based --percentile_list=50:90:99:99.9 --output-format=json > "$D/D-fsync-$sc-$i.json" 2>"$D/D-fsync-$sc-$i.err"
    log "D fsync $sc $i end rc=$?"; sleep 20
  done
done
$KC delete namespace ceph-bench --wait=true >> "$D/D-setup.txt" 2>&1
log "D volumes removed"

########## E: pools pinned to one pair of OSDs
log "E setup"; $T ceph balancer off >/dev/null 2>&1
PAIRS="02 01 12"; OKP=""
for p in $PAIRS; do
  pool=bench-pair$p
  $T ceph osd pool create $pool 8 8 replicated replicated_rule --autoscale-mode=off >> "$D/E-setup.txt" 2>&1
  $T ceph osd pool set $pool size 2 >> "$D/E-setup.txt" 2>&1; $T ceph osd pool set $pool min_size 1 >> "$D/E-setup.txt" 2>&1
  $T ceph osd pool application enable $pool rbd >> "$D/E-setup.txt" 2>&1
  sleep 15
  $T ceph pg ls-by-pool $pool -f json 2>/dev/null > "$D/E-pgs-$pool-before.json"
  python3 - "$D/E-pgs-$pool-before.json" "$p" > "$D/E-upmap-$pool.txt" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); want={int(c) for c in sys.argv[2]}
for pg in j.get("pg_stats", j if isinstance(j,list) else []):
    up=set(pg["up"])
    if up!=want and len(up)==2:
        w=list(up-want); m=list(want-up)
        if len(w)==1 and len(m)==1: print(pg["pgid"], w[0], m[0])
PY
  while read pgid w m; do [ -n "$pgid" ] && $T ceph osd pg-upmap-items $pgid $w $m >> "$D/E-setup.txt" 2>&1; done < "$D/E-upmap-$pool.txt"
  sleep 20; wait_clean 300
  $T ceph pg ls-by-pool $pool -f json 2>/dev/null > "$D/E-pgs-$pool-after.json"
  ok=$(python3 - "$D/E-pgs-$pool-after.json" "$p" <<'PY'
import json,sys
j=json.load(open(sys.argv[1])); want={int(c) for c in sys.argv[2]}
pgs=j.get("pg_stats", j if isinstance(j,list) else [])
print("yes" if pgs and all(set(pg["acting"])==want for pg in pgs) else "no", " ".join(str(pg["acting_primary"]) for pg in pgs))
PY
)
  log "E pool $pool pinned: $ok"
  case "$ok" in yes*) 
    $T rbd create $pool/img --size 20G >> "$D/E-setup.txt" 2>&1
    log "E fill $pool begin"
    $F fio --name=fill --ioengine=rbd --clientname=admin --pool=$pool --rbdname=img --rw=write --bs=4M --iodepth=8 --size=15G --rate=200m --output-format=json > "$D/E-fill-$pool.json" 2>"$D/E-fill-$pool.err"
    log "E fill $pool end rc=$?"; OKP="$OKP $p";;
  esac
done
wait_clean 300; sleep 90
for i in 1 2; do
  order="$OKP"; [ $i = 2 ] && order=$(echo $OKP | tr ' ' '\n' | awk '{a[NR]=$0} END{for(i=NR;i>0;i--)print a[i]}' | tr '\n' ' ')
  for p in $order; do
    log "E pair$p $i begin"; perf "E-pair$p-$i" pre
    $F fio --name=pair --ioengine=rbd --clientname=admin --pool=bench-pair$p --rbdname=img --size=15G $MIX --ramp_time=60 --runtime=240 > "$D/E-pair$p-$i-fio.json" 2>"$D/E-pair$p-$i-fio.err"
    rc=$?; perf "E-pair$p-$i" post; log "E pair$p $i end rc=$rc"; sleep 45
  done
done
for p in $PAIRS; do $T ceph osd pool delete bench-pair$p bench-pair$p --yes-i-really-really-mean-it >> "$D/E-setup.txt" 2>&1; done
$T ceph osd dump 2>/dev/null | grep -c pg_upmap_items > "$D/E-upmap-left.txt"
$T ceph balancer on >/dev/null 2>&1
log "E pools removed, balancer on"; wait_clean 600; sleep 120

########## F: kernel scheduler and backfill
[ -n "$SKIP_F" ] && { log "F skipped"; exit 0; }
RBD="--ioengine=rbd --clientname=admin --pool=bench-mclock --rbdname=bench0 --size=50G"
frun(){ # $1 name, $2 scheduler, $3 backfill yes|no
  set_sched $2; sleep 20
  if ! wait_clean 1800; then log "F $1 skipped: cluster not clean"; return 1; fi
  log "F $1 begin sched=$2 backfill=$3"; perf "F-$1" pre
  if [ $3 = yes ]; then $T ceph osd pool set bench-mclock size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 20; fi
  $F fio --name=f $RBD $MIX --ramp_time=60 --runtime=240 > "$D/F-$1-fio.json" 2>"$D/F-$1-fio.err"
  rc=$?; perf "F-$1" post; $T ceph pg stat > "$D/F-$1-pgstat-at-end.txt" 2>&1
  log "F $1 end rc=$rc"
  if [ $3 = yes ]; then
    wait_clean 3600; log "F $1 backfill took $(( $(date +%s) - t0 )) s (time to all clean)"
    $T ceph osd pool set bench-mclock size 2 >/dev/null 2>&1; sleep 30; wait_clean 1800; sleep 120
  else sleep 60; fi
}
i=0
for c in "none no" "none yes" "mq-deadline no" "mq-deadline yes" "mq-deadline yes" "mq-deadline no" "none yes" "none no"; do
  i=$((i+1)); set -- $c; frun "$i-$1-bf$2" $1 $2
done
log "all stages done"
