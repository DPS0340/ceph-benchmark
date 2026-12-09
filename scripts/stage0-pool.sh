#!/bin/bash
# Stage 0: make the test pool and the test image.
# The pool has two copies. Stage 2 raises it to three copies to start a backfill
# that touches this pool only.
set -eu
K="kubectl ${KUBE_CONTEXT:+--context $KUBE_CONTEXT} -n rook-ceph"
T="$K exec deploy/rook-ceph-tools --"
$T ceph osd pool create bench-mclock 16 16 replicated replicated_rule --autoscale-mode=off
$T ceph osd pool set bench-mclock size 2
$T ceph osd pool set bench-mclock min_size 1
$T ceph osd pool application enable bench-mclock rbd
$T rbd create bench-mclock/bench0 --size 60G
