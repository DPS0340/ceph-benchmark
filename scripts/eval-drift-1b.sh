#!/bin/bash
# ceph-drift evaluation part 1b: F5 and F6 at the section "osd" instead of osd.0. No load.
K="kubectl -n rook-ceph"; T="$K exec deploy/rook-ceph-tools --"; D=$1; mkdir -p "$D"
dump(){ $T ceph config dump | grep -E "^osd +.*($2)" > "$D/$1.dump"; }
run(){ sleep 5; dump $1 "$2"; $T /tmp/ceph-drift -json -no-pq > "$D/$1.json" 2>/dev/null; echo "$(date +%T) $1 kept: $(wc -l < "$D/$1.dump")" >> "$D/log"; }
$T ceph config dump > "$D/before.txt"
for r in 1 2 3; do
  $T ceph config set osd osd_max_backfills 3; run F5b-$r osd_max_backfills; $T ceph config set osd osd_max_backfills 1
  $T ceph config set osd osd_mclock_scheduler_client_res 0.4; run F6b-$r osd_mclock_scheduler_client_res; $T ceph config rm osd osd_mclock_scheduler_client_res
done
sleep 5; $T ceph config dump > "$D/after.txt"; diff "$D/before.txt" "$D/after.txt" > "$D/diff.txt"; echo "diff lines $(wc -l < "$D/diff.txt")" >> "$D/log"; echo DONE >> "$D/log"
