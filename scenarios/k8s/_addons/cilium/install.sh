#!/usr/bin/env bash
# shellcheck shell=bash
# The Cilium add-on: Cilium as the cluster's CNI, with Hubble. Not a script
# to run: setup.sh of a scenario whose cluster.yaml sets
# networking.disableDefaultCNI sources this file and calls
#
#   install_cilium <this directory>
#
# before anything that needs a pod network, after it has defined k, budget,
# mark and die the way every k8s setup.sh does. Host side, bash 3.2, kubectl
# only. Versions and provenance are in README.md next to this file.

# cilium_die MESSAGE: the caller's die, after showing the state of the CNI
# (the caller's die only knows its own namespace).
cilium_die() {
  {
    echo "--- cilium"
    kubectl --request-timeout=10s get nodes -o wide 2>&1 || true
    kubectl --request-timeout=10s -n kube-system get pods -o wide 2>&1 || true
    kubectl --request-timeout=10s -n kube-system get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 20 || true
    kubectl --request-timeout=10s -n kube-system logs ds/cilium -c cilium-agent --tail=25 2>&1 || true
  } >&2
  die "$1"
}

# hubble ARGS...: the Hubble CLI that ships in the agent's image, reading the
# flows of this node from the agent's socket. Also what the trainee is
# pointed at.
hubble() {
  kubectl --request-timeout=30s -n kube-system exec ds/cilium -c cilium-agent -- hubble "$@"
}

install_cilium() {
  local dir=$1 i
  [ -f "$dir/10-cilium.yaml" ] || die "the Cilium add-on has no rendered manifest at $dir/10-cilium.yaml"

  k apply -f "$dir/10-cilium.yaml" >/dev/null || cilium_die "could not apply Cilium"
  # The agent is what makes the node Ready; everything else in the cluster,
  # CoreDNS included, has been Pending until now.
  kubectl -n kube-system rollout status ds/cilium --timeout="$(budget 200)s" >/dev/null \
    || cilium_die "the Cilium agent did not become ready"
  kubectl wait --for=condition=Ready node --all --timeout="$(budget 90)s" >/dev/null \
    || cilium_die "the node did not become Ready with Cilium installed"
  kubectl -n kube-system rollout status deploy/cilium-operator --timeout="$(budget 120)s" >/dev/null \
    || cilium_die "the Cilium operator did not become available"
  if k -n kube-system get ds cilium-envoy >/dev/null 2>&1; then
    kubectl -n kube-system rollout status ds/cilium-envoy --timeout="$(budget 120)s" >/dev/null \
      || cilium_die "the Cilium proxy did not become ready"
  fi
  kubectl -n kube-system rollout status deploy/coredns --timeout="$(budget 120)s" >/dev/null \
    || cilium_die "CoreDNS did not start on the Cilium pod network"

  # The policy kinds exist once the operator has registered them, and Hubble
  # answers once the agent serves its socket.
  kubectl wait --for=condition=Established --timeout="$(budget 60)s" \
    crd/ciliumnetworkpolicies.cilium.io >/dev/null || cilium_die "the CiliumNetworkPolicy kind was not registered"
  i=0
  while [ "$i" -lt 20 ] && [ "$(date +%s)" -lt "$DEADLINE" ]; do
    if hubble observe --last 1 >/dev/null 2>&1; then break; fi
    sleep 3
    i=$(( i + 1 ))
  done
  hubble observe --last 1 >/dev/null 2>&1 || cilium_die "Hubble does not answer on the agent's socket"
  mark "Cilium ready (CNI, policy, Hubble on the agent's socket)"
}
