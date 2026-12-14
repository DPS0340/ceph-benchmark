#!/bin/bash
# Removes k3s, Rook data, and wipes the OSD disks.
/usr/local/bin/k3s-uninstall.sh >/dev/null 2>&1
rm -rf /var/lib/rook
for d in /dev/vdb /dev/vdc /dev/vdd; do
  for m in $(ls /dev/mapper | grep ceph--); do dmsetup remove /dev/mapper/$m 2>/dev/null; done
  wipefs -a -q $d 2>/dev/null; sgdisk --zap-all $d >/dev/null 2>&1; dd if=/dev/zero of=$d bs=1M count=100 status=none; dd if=/dev/zero of=$d bs=1M seek=1024 count=4 status=none
done
vgs --noheadings -o vg_name 2>/dev/null | grep ceph- | xargs -r vgremove -f -q
echo "rook gone: $(ls /var/lib/rook 2>/dev/null | wc -l) $(lsblk -n -o NAME /dev/vdb /dev/vdc /dev/vdd | wc -l)"
