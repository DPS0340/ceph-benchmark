#!/bin/bash
# Runs inside "cephadm shell" in the test VM. Output directory: /mnt/out
O=/mnt/out; mkdir -p $O; P=t; LIM=osd_mclock_scheduler_background_recovery_lim
log(){ echo "$(date +%T) $*" | tee -a $O/log; }
clean(){ for i in $(seq 1 120); do ceph pg stat | grep -q -E "^[0-9]+ pgs: [0-9]+ active\+clean;" && return 0; sleep 5; done; return 1; }
degraded(){ ceph status -f json | python3 -c "import sys,json;d=json.load(sys.stdin)['pgmap'];print(d.get('degraded_objects',0))"; }
probe(){ # $1 name: size 3 for 20 s, count recovered objects, dump queues
  clean; ceph osd pool set $P size 3 >/dev/null; sleep 4; a=$(degraded); sleep 20; b=$(degraded)
  for o in 0 1 2; do ceph tell osd.$o dump_op_pq_state > $O/$1-osd$o-pq.json; done
  q=$(cat $O/$1-osd*-pq.json | grep -o "top_req:{ ClientReq:: tag:{ RequestTag:: ready:[a-z]* r:[0-9.]* p:[0-9.]* l:[0-9.minax]* } client:{ class_id: 0 " | wc -l)
  log "$1 recovered $((a-b)) objects in 20 s (degraded $a -> $b), queued recovery tags $q, effective lim $(ceph tell osd.0 config get $LIM | tr -d '\n {}') profile $(ceph tell osd.0 config get osd_mclock_profile | tr -d '\n {}')"
  ceph osd pool set $P size 2 >/dev/null; sleep 10; clean; }
setlim(){ ceph config set osd osd_mclock_profile custom; ceph config set osd $LIM 0.1; sleep 10; }
log "start $(ceph versions -f json | python3 -c 'import sys,json;print(list(json.load(sys.stdin)["overall"]))')"
for order in limit-first profile-first; do
  log "== order $order"
  probe $order-0-none
  setlim; probe $order-1-limit
  log "mark: removing in order $order"
  if [ $order = limit-first ]; then ceph config rm osd $LIM; sleep 5; ceph config rm osd osd_mclock_profile; else ceph config rm osd osd_mclock_profile; sleep 5; ceph config rm osd $LIM; fi
  sleep 10; probe $order-2-removed
  log "restart OSDs"; for o in 0 1 2; do ceph orch daemon restart osd.$o >/dev/null; done; sleep 40
  for i in $(seq 1 60); do [ "$(ceph osd stat -f json | python3 -c 'import sys,json;print(json.load(sys.stdin)["num_up_osds"])')" = 3 ] && break; sleep 5; done
  probe $order-3-restarted
done
log DONE
