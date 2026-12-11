#!/bin/bash
# Time one backfill of the third copy of the test pool with the settings as they are. No client load.
T="kubectl --context $KUBE_CONTEXT -n rook-ceph exec deploy/rook-ceph-tools --"; L=$1
clean(){ local t=0; while [ $t -lt $1 ]; do $T ceph pg stat 2>/dev/null | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 10; t=$((t+10)); done; return 1; }
trap "clean 7200; $T ceph osd pool set bench-mclock size 2 >/dev/null 2>&1; echo DONE >> $L" EXIT
clean 1800; sleep ${IDLE:-60}; $T ceph osd pool set bench-mclock size 3 >/dev/null 2>&1; t0=$(date +%s); sleep 15; clean 7200
echo "$(date +%T) $2 backfill took $(( $(date +%s) - t0 )) s" >> $L
