#!/bin/bash
# Lab deployment test with cephadm, run as root inside the lab VM.
# Usage: lab-cephadm.sh <name> <cephadm release: reef|squid|tentacle> <image tag: v18|v19|v20|v21>
# Makes a one-host cluster with 3 OSDs on loop devices, runs ceph-drift after the bootstrap and after each
# operation, runs a backfill with queue checks, and removes the cluster.
N=$1; REL=$2; TAG=$3; D=/root/lab/$N; mkdir -p $D; cd /root/lab
log(){ echo "$(date +%T) $*" | tee -a $D/log; }
C(){ cephadm shell -- ceph "$@" 2>/dev/null; }
drift(){ cephadm shell --mount /root/lab/ceph-drift:/mnt/ceph-drift -- /mnt/ceph-drift/ceph-drift $2 -json > $D/$1.json 2>$D/$1.err; log "drift $1 exit $? findings $(grep -c '"check"' $D/$1.json)"; }
healthy(){ for i in $(seq 1 90); do C pg stat | grep -q -E '^[0-9]+ pgs: [0-9]+ active\+clean;' && return 0; sleep 10; done; return 1; }
[ -x /usr/sbin/cephadm-$REL ] || { curl -sL -o /usr/sbin/cephadm-$REL https://download.ceph.com/rpm-$REL/el9/noarch/cephadm && chmod +x /usr/sbin/cephadm-$REL; }
ln -sf /usr/sbin/cephadm-$REL /usr/sbin/cephadm
IP=$(hostname -I | awk '{print $1}')
log "bootstrap $REL $TAG"
cephadm --image quay.io/ceph/ceph:$TAG bootstrap --mon-ip $IP --single-host-defaults --skip-monitoring-stack \
  --skip-dashboard --allow-fqdn-hostname --skip-firewalld > $D/bootstrap.txt 2>&1 || { log "bootstrap failed"; tail -20 $D/bootstrap.txt; exit 1; }
for t in $(seq 1 30); do C orch status | grep -q Available && C orch host ls | grep -q $(hostname) && break; sleep 10; done; sleep 60
if [ -n "$DEVS" ]; then
  # Real disks, for example DEVS="/dev/vdb /dev/vdc /dev/vdd". Ceph 18 refuses LVs on loop devices.
  n=0; for dev in $DEVS; do n=$((n+1))
    for t in $(seq 1 5); do
      cephadm shell -- ceph orch daemon add osd $(hostname):$dev >> $D/setup.txt 2>&1
      sleep 20; [ "$(C osd stat -f json | jq .num_osds)" -ge $n ] && break
      log "osd on $dev not made, try $t"; sleep 30
    done
  done
else
for i in 0 1 2; do
    truncate -s 8G /root/lab/osd$i.img; L=$(losetup -f --show /root/lab/osd$i.img)
    pvcreate -q $L; vgcreate -q vgl$i $L; lvcreate -q -l 100%FREE -n osd vgl$i -y
    for t in $(seq 1 10); do
      cephadm shell -- ceph orch daemon add osd $(hostname):/dev/vgl$i/osd >> $D/setup.txt 2>&1
      sleep 20; lvs --noheadings -o lv_tags vgl$i/osd | grep -q ceph.osd_id= && break
      log "osd on vgl$i not made, try $t"; sleep 30
    done
  done
fi
for t in $(seq 1 60); do [ "$(C osd stat -f json | jq .num_up_osds)" = 3 ] && break; sleep 10; done
[ "$(C osd stat -f json | jq .num_up_osds)" = 3 ] || { log "only $(C osd stat) - stop"; exit 1; }
C osd pool create lab 32 32 >/dev/null; C osd pool set lab size 2 --yes-i-really-mean-it >/dev/null; C osd pool application enable lab rbd >/dev/null
healthy || log "not clean after setup"
C versions > $D/versions.json; C config dump > $D/dump-0.txt
log "$(C osd stat)"
drift 0-fresh -no-pq
C config set osd osd_mclock_profile high_recovery_ops; sleep 15; C config rm osd osd_mclock_profile; sleep 15; drift 1-profile -no-pq
C config set osd osd_max_backfills 3; sleep 15; C config dump | grep osd_max_backfills > $D/2-dump.txt; C config rm osd osd_max_backfills; sleep 10; drift 2-backfills -no-pq
C tell osd.0 config set osd_recovery_max_active 5 >/dev/null; sleep 5; drift 3-tell -no-pq
C config set osd osd_mclock_profile custom; C config set osd osd_mclock_scheduler_background_recovery_lim 0.1; sleep 20
C config rm osd osd_mclock_profile; sleep 10; C config rm osd osd_mclock_scheduler_background_recovery_lim; sleep 20
C config dump > $D/dump-4.txt; drift 4-removed -no-pq
cephadm shell -- bash -c 'head -c 4194304 /dev/urandom > /tmp/o; for i in $(seq 1 300); do rados -p lab put o$i /tmp/o; done' > $D/bench.txt 2>&1
log "data: $(C df | grep -E '^lab ' )"
C osd pool set lab size 3 >/dev/null; sleep 20; drift 5-backfill-20s; C tell osd.\* dump_op_pq_state > $D/5-pq.txt; sleep 20; drift 6-backfill-40s
log "pgstat during backfill: $(C pg stat | cut -c1-140)"
healthy; log "backfill done"
FSID=$(C fsid); cephadm rm-cluster --fsid $FSID --force --zap-osds > $D/rm.txt 2>&1
for i in 0 1 2; do lvremove -q -f vgl$i >/dev/null 2>&1; vgremove -q -f vgl$i >/dev/null 2>&1; done
for l in $(losetup -j /root/lab/osd0.img -O NAME --noheadings) $(losetup -j /root/lab/osd1.img -O NAME --noheadings) $(losetup -j /root/lab/osd2.img -O NAME --noheadings); do pvremove -q -f $l >/dev/null 2>&1; losetup -d $l; done
rm -f /root/lab/osd*.img; podman image prune -a -f > /dev/null 2>&1
log "removed $FSID. DONE"
