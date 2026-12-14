#!/bin/bash
# Removes every lab cluster, OSD volume, and loop file in the VM.
for f in $(ls /var/lib/ceph 2>/dev/null | grep -E '^[0-9a-f-]{36}$'); do cephadm rm-cluster --fsid $f --force --zap-osds >/dev/null 2>&1; done
for i in 0 1 2; do lvremove -q -f vgl$i >/dev/null 2>&1; vgremove -q -f vgl$i >/dev/null 2>&1; done
for l in $(losetup -a | grep /root/lab/osd | cut -d: -f1); do pvremove -q -f $l >/dev/null 2>&1; losetup -d $l; done
rm -f /root/lab/osd*.img; echo "left: $(ls /var/lib/ceph 2>/dev/null | wc -l) $(losetup -a | wc -l)"
for d in $DEVS; do wipefs -a -q $d 2>/dev/null; dd if=/dev/zero of=$d bs=1M count=100 status=none; done
