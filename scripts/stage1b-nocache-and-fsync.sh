#!/bin/bash
# Stage 1b: repeat the noise runs with the client write cache off.
# Stage C: a write pattern like etcd (small writes, fdatasync after each write)
# on a Ceph RBD volume and on a local volume.
# Set SKIP_NOCACHE=1 to run the fsync test only.
# The pod uses a node selector and not nodeName, because a volume that binds at first use needs the scheduler.
# Usage: KUBE_CONTEXT=<context> LOAD_NODE=<node> ./stage1b-nocache-and-fsync.sh <output directory> [directory of a stage to wait for]
KC="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT}"
K="$KC -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
F="$K exec bench-fio --"
D=$1; mkdir -p "$D"
log(){ echo "$(date +%T) $*" >> "$D/log"; }
if [ -n "$2" ]; then while ! grep -q DONE "$2/log" 2>/dev/null; do sleep 15; done; sleep 60; fi
cleanup(){ $T ceph osd unset noscrub >/dev/null 2>&1; $T ceph osd unset nodeep-scrub >/dev/null 2>&1; log "scrub flags cleared"; echo DONE >> "$D/log"; }
trap cleanup EXIT
RBD="--ioengine=rbd --clientname=admin --pool=bench-mclock --rbdname=bench0"
log "start"; $T ceph osd set noscrub >/dev/null 2>&1; $T ceph osd set nodeep-scrub >/dev/null 2>&1
$F sh -c 'grep -q rbd_cache /etc/ceph/ceph.conf || printf "[client]\nrbd_cache = false\n" >> /etc/ceph/ceph.conf; cat /etc/ceph/ceph.conf' > "$D/client-conf.txt" 2>&1
[ -n "$SKIP_NOCACHE" ] || for i in 1 2 3; do
  log "nocache $i begin"
  for o in 0 1 2; do $T ceph tell osd.$o perf dump > "$D/nocache$i-osd$o-pre.json" 2>/dev/null; done
  $F fio --name=nocache$i $RBD --rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --rate_iops=1400,600 --size=50G --norandommap --randrepeat=0 --ramp_time=60 --runtime=300 --time_based --percentile_list=50:90:99:99.9 --output-format=json > "$D/nocache$i-fio.json" 2>"$D/nocache$i-fio.err"
  rc=$?
  for o in 0 1 2; do $T ceph tell osd.$o perf dump > "$D/nocache$i-osd$o-post.json" 2>/dev/null; done
  log "nocache $i end rc=$rc"
  sleep 60
done
log "fsync setup"
cat <<YAML | $KC apply -f - >> "$D/fsync-setup.txt" 2>&1
apiVersion: v1
kind: Namespace
metadata: {name: ceph-bench}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: fsync-rbd, namespace: ceph-bench}
spec: {accessModes: [ReadWriteOnce], storageClassName: rook-ceph-block, resources: {requests: {storage: 10Gi}}}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: fsync-local, namespace: ceph-bench}
spec: {accessModes: [ReadWriteOnce], storageClassName: local-path, resources: {requests: {storage: 10Gi}}}
---
apiVersion: v1
kind: Pod
metadata: {name: bench-fsync, namespace: ceph-bench}
spec:
  nodeSelector: {kubernetes.io/hostname: ${LOAD_NODE}}
  restartPolicy: Never
  containers:
  - name: fio
    image: quay.io/ceph/ceph:v20.2.1
    command: ["/bin/sh","-c","trap : TERM INT; sleep infinity & wait"]
    volumeMounts:
    - {mountPath: /mnt/rbd, name: rbd}
    - {mountPath: /mnt/local, name: local}
  volumes:
  - {name: rbd, persistentVolumeClaim: {claimName: fsync-rbd}}
  - {name: local, persistentVolumeClaim: {claimName: fsync-local}}
YAML
$KC -n ceph-bench wait --for=condition=Ready pod/bench-fsync --timeout=300s >> "$D/fsync-setup.txt" 2>&1
S="$KC -n ceph-bench exec bench-fsync --"
$S sh -c "dnf -q -y install fio >/dev/null 2>&1; fio --version; df -hT /mnt/rbd /mnt/local; findmnt -no SOURCE,FSTYPE,OPTIONS /mnt/rbd; findmnt -no SOURCE,FSTYPE,OPTIONS /mnt/local" >> "$D/fsync-setup.txt" 2>&1
for i in 1 2 3; do
  for v in rbd local; do
    log "fsync $v $i begin"
    $S fio --name=fsync-$v-$i --directory=/mnt/$v --rw=write --ioengine=sync --fdatasync=1 --bs=2300 --size=100m --runtime=120 --time_based --percentile_list=50:90:99:99.9 --output-format=json > "$D/fsync-$v-$i.json" 2>"$D/fsync-$v-$i.err"
    log "fsync $v $i end rc=$?"
    sleep 20
  done
done
$KC delete namespace ceph-bench --wait=true >> "$D/fsync-setup.txt" 2>&1
log "fsync volumes removed"
