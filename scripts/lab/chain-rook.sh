#!/bin/bash
cd /root/lab
for run in "L5 v19" "L6 v20" "L7 v20 override"; do
  set -- $run
  curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--disable traefik --disable metrics-server" sh - > k3s-$1.txt 2>&1
  for i in $(seq 1 60); do KUBECONFIG=/etc/rancher/k3s/k3s.yaml kubectl get nodes 2>/dev/null | grep -q ' Ready' && break; sleep 5; done
  ./lab-rook.sh "$@" > $1.out 2>&1
  ./teardown-rook.sh >> chain.log 2>&1
done
echo ROOK-DONE >> chain.log
