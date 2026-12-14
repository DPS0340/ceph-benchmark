#!/bin/bash
# Lab deployment test with Rook v1.20.6 on k3s, run as root inside the lab VM.
# Usage: lab-rook.sh <name> <image tag: v19|v20> [override]
# The cluster is Rook's single-node example (cluster-test.yaml) on /dev/vdb, vdc, vdd.
# With "override", the rook-config-override ConfigMap gets the same [global] lines as our test cluster.
N=$1; TAG=$2; OV=$3; D=/root/lab/$N; mkdir -p $D; cd /root/lab
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml; K="kubectl -n rook-ceph"
U=https://raw.githubusercontent.com/rook/rook/v1.20.6/deploy/examples
log(){ echo "$(date +%T) $*" | tee -a $D/log; }
C(){ $K exec deploy/rook-ceph-tools -- ceph "$@" 2>/dev/null; }
drift(){ $K exec deploy/rook-ceph-tools -- /tmp/ceph-drift $2 -json > $D/$1.json 2>$D/$1.err; log "drift $1 exit $? findings $(grep -c '"check"' $D/$1.json)"; }
healthy(){ for i in $(seq 1 90); do C pg stat | grep -q -E '^[0-9]+ pgs: [0-9]+ active\+clean;' && return 0; sleep 10; done; return 1; }
log "rook $TAG $OV"
kubectl apply --server-side -f $U/crds.yaml -f $U/common.yaml -f $U/csi-operator.yaml > $D/setup.txt 2>&1
for t in rook ceph19 ceph20; do k3s ctr -n k8s.io images import /root/lab/img/$t.tar >> $D/setup.txt 2>&1; done
# Rook 1.20 needs the ceph-csi-operator CRDs (CephConnection): without them the mons never start.
curl -sL $U/operator.yaml > $D/operator.yaml
kubectl apply -f $D/operator.yaml >> $D/setup.txt 2>&1
$K rollout status deploy/rook-ceph-operator --timeout=600s >> $D/setup.txt 2>&1
if [ "$OV" = override ]; then
  printf '[global]\nosd_recovery_max_single_start = 1\nosd_recovery_op_priority = 32\nosd_client_op_priority = 63\nosd_backfill_retry_interval = 5\n' > $D/override.conf
  $K create configmap rook-config-override --from-file=config=$D/override.conf --dry-run=client -o yaml | kubectl apply -f - >> $D/setup.txt 2>&1
fi
curl -sL $U/cluster-test.yaml | sed "s#quay.io/ceph/ceph:v[0-9.]*#quay.io/ceph/ceph:$TAG#" > $D/cluster.yaml
kubectl apply -f $D/cluster.yaml -f $U/toolbox.yaml >> $D/setup.txt 2>&1
for i in $(seq 1 90); do [ "$(C osd stat -f json 2>/dev/null | jq .num_up_osds)" = 3 ] && break; sleep 10; done
$K rollout status deploy/rook-ceph-tools --timeout=300s >> $D/setup.txt 2>&1
log "$(C osd stat)"; [ "$(C osd stat -f json | jq .num_up_osds)" = 3 ] || { log "not 3 OSDs - stop"; $K get pods -o wide > $D/fail-pods.txt 2>&1; for p in $($K get pods -o name | grep -E "osd-prepare|operator"); do echo "== $p"; $K logs $p --all-containers --tail=80; done > $D/fail-logs.txt 2>&1; $K get events --sort-by=.lastTimestamp | tail -40 > $D/fail-events.txt 2>&1; lsblk > $D/fail-lsblk.txt; exit 1; }
$K cp /root/lab/ceph-drift/ceph-drift $($K get pod -l app=rook-ceph-tools -o name | cut -d/ -f2):/tmp/ceph-drift
C osd crush rule create-replicated by-osd default osd >/dev/null
C osd pool create lab 32 32 replicated by-osd >/dev/null; C osd pool set lab size 2 >/dev/null; C osd pool application enable lab rbd >/dev/null
healthy || log "not clean after setup"
C versions > $D/versions.json; C config dump > $D/dump-0.txt; $K get cm rook-config-override -o yaml > $D/configmap.yaml 2>&1
drift 0-fresh -no-pq
C config set osd osd_mclock_profile high_recovery_ops; sleep 15; C config rm osd osd_mclock_profile; sleep 15; drift 1-profile -no-pq
C config set osd osd_max_backfills 3; sleep 15; C config dump | grep osd_max_backfills > $D/2-dump.txt; C config rm osd osd_max_backfills; sleep 10; drift 2-backfills -no-pq
$K exec deploy/rook-ceph-tools -- ceph tell osd.0 config set osd_recovery_max_active 5 >/dev/null 2>&1; sleep 5; drift 3-tell -no-pq
C config set osd osd_mclock_profile custom; C config set osd osd_mclock_scheduler_background_recovery_lim 0.1; sleep 20
C config rm osd osd_mclock_profile; sleep 10; C config rm osd osd_mclock_scheduler_background_recovery_lim; sleep 20
C config dump > $D/dump-4.txt; drift 4-removed -no-pq
$K exec deploy/rook-ceph-tools -- bash -c 'head -c 4194304 /dev/urandom > /tmp/o; for i in $(seq 1 300); do rados -p lab put o$i /tmp/o; done' > $D/bench.txt 2>&1
log "data: $(C df | grep -E '^lab ')"
C osd pool set lab size 3 >/dev/null; sleep 20; drift 5-backfill-20s; $K exec deploy/rook-ceph-tools -- ceph tell osd.\* dump_op_pq_state > $D/5-pq.txt 2>/dev/null; sleep 20; drift 6-backfill-40s
log "pgstat: $(C pg stat | cut -c1-140)"; healthy; log "backfill done"
