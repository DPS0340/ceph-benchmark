#!/bin/bash
# ceph-drift evaluation part 1: plant one drift on osd.0, run ceph-drift, remove it. No load.
K="kubectl -n rook-ceph"; T="$K exec deploy/rook-ceph-tools --"; D=$1; mkdir -p "$D"
run(){ sleep 5; $T /tmp/ceph-drift -json -no-pq > "$D/$1.json" 2> "$D/$1.err"; echo "$(date +%T) $1 exit $?" >> "$D/log"; }
for r in 1 2 3; do
  run C1-$r
  $T ceph config set osd.0 osd_op_complaint_time 30; run C2-$r; $T ceph config rm osd.0 osd_op_complaint_time
  $T ceph tell osd.0 config set osd_op_complaint_time 31 >/dev/null; run F2-$r; $T ceph tell osd.0 config unset osd_op_complaint_time >/dev/null
  $T ceph config set osd.0 osd_op_complaint_time 32; sleep 3; $T ceph tell osd.0 config set osd_op_complaint_time 31 >/dev/null; run F3-$r
  $T ceph tell osd.0 config unset osd_op_complaint_time >/dev/null; $T ceph config rm osd.0 osd_op_complaint_time
  $T ceph config set osd.0 osd_op_num_shards_hdd 6; run F4-$r; $T ceph config rm osd.0 osd_op_num_shards_hdd
  $T ceph config set osd.0 osd_max_backfills 3; run F5-$r; $T ceph config rm osd.0 osd_max_backfills
  $T ceph config set osd.0 osd_mclock_scheduler_client_res 0.5; run F6-$r; $T ceph config rm osd.0 osd_mclock_scheduler_client_res
done
sleep 5; run END
$T ceph config dump > "$D/dump-end.txt"; $T ceph tell osd.0 config show > "$D/show0-end.json"
echo DONE >> "$D/log"
