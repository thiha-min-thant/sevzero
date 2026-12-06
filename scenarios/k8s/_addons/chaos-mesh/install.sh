#!/usr/bin/env bash
# shellcheck shell=bash
# The Chaos Mesh add-on: CRDs, controller-manager, chaos-daemon, and in-cluster
# admission webhook certificate Jobs (Chaos Mesh v2.8.4). Not a script to run:
# setup.sh of a scenario that needs Chaos Mesh sources this file and calls
#
#   install_chaos_mesh <this directory>
#
# after it has created the chaos-mesh namespace and defined k, budget, mark and
# die the way every k8s setup.sh does. Host side, bash 3.2, kubectl only.
# Versions and provenance of the manifests are in README.md next to this file.

# chaos_mesh_die MESSAGE: the caller's die, after showing the chaos-mesh
# namespace state (pods, jobs, events, controller-manager and certgen logs).
chaos_mesh_die() {
  {
    echo "--- chaos-mesh"
    kubectl --request-timeout=10s -n chaos-mesh get pods,jobs 2>&1 || true
    kubectl --request-timeout=10s -n chaos-mesh get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 || true
    kubectl --request-timeout=10s -n chaos-mesh describe pod -l app.kubernetes.io/component=controller-manager 2>/dev/null | tail -n 30 || true
    kubectl --request-timeout=10s -n chaos-mesh logs deploy/chaos-controller-manager --tail=20 2>&1 || true
    kubectl --request-timeout=10s -n chaos-mesh logs job/chaos-mesh-webhook-certgen-patch --all-containers --tail=5 2>&1 || true
  } >&2
  die "$1"
}

install_chaos_mesh() {
  local dir=$1

  # CRDs go in server-side: three of them exceed the 256 KiB client-side
  # last-applied annotation limit.
  mark "installing Chaos Mesh v2.8.4 from _addons/chaos-mesh/"
  k apply --server-side --force-conflicts -f "$dir/00-crd.yaml" >/dev/null \
    || chaos_mesh_die "could not apply the Chaos Mesh CRDs"
  kubectl wait --for=condition=Established crd --all --timeout="$(budget 90)s" >/dev/null \
    || chaos_mesh_die "the Chaos Mesh CRDs did not become Established"
  k apply -f "$dir/10-chaos-mesh.yaml" >/dev/null \
    || chaos_mesh_die "could not apply the Chaos Mesh manifests"
  k apply -f "$dir/20-webhook-certs.yaml" >/dev/null \
    || chaos_mesh_die "could not apply the webhook certificate Job"

  # The controller-manager pod was created a moment before the Secret it mounts
  # existed, and the kubelet retries a failed mount with a backoff that doubles
  # up to two minutes (and pulls the image only after the mount). Once the
  # Secret is there, a pod still Pending is replaced so the replacement mounts
  # at the first try and pulls at once.
  kubectl -n chaos-mesh wait --for=condition=complete job/chaos-mesh-webhook-certgen-create --timeout="$(budget 120)s" >/dev/null \
    || chaos_mesh_die "the webhook certificate Secret was not created"
  mark "webhook certificate issued"
  k -n chaos-mesh delete pod -l app.kubernetes.io/component=controller-manager --field-selector=status.phase=Pending \
    --ignore-not-found --wait=false >/dev/null \
    || chaos_mesh_die "could not replace the controller-manager pod"

  # The patch Job copies the CA into the three webhook configurations. Applied
  # only after the Secret exists so it cannot fail on a missing Secret and burn
  # its backoff.
  k apply -f "$dir/21-webhook-certs-patch.yaml" >/dev/null \
    || chaos_mesh_die "could not apply the webhook patch Job"
  kubectl -n chaos-mesh wait --for=condition=complete job/chaos-mesh-webhook-certgen-patch --timeout="$(budget 120)s" >/dev/null \
    || chaos_mesh_die "the webhook configurations were not patched with the CA"
  mark "webhook configurations patched"

  kubectl -n chaos-mesh rollout status deploy/chaos-controller-manager --timeout="$(budget 180)s" >/dev/null \
    || chaos_mesh_die "chaos-controller-manager did not roll out"
  kubectl -n chaos-mesh rollout status daemonset/chaos-daemon --timeout="$(budget 180)s" >/dev/null \
    || chaos_mesh_die "chaos-daemon did not roll out"
  mark "Chaos Mesh is ready"
}
