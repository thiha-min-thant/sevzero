#!/usr/bin/env bash
# Plants the incident for k8s/observability/one-of-five: a cluster on Cilium,
# an archive whose policy drops the retired port, and five identical agents,
# one of which has the legacy export switched on inside the pod. Waits for
# the SYMPTOM as the trainee will meet it: Hubble shows dropped connections
# to port 9090. Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
DEADLINE=$(( $(date +%s) + 270 ))
budget() {
  local want=$1 left
  left=$(( DEADLINE - $(date +%s) ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$left" -lt "$want" ]; then echo "$left"; else echo "$want"; fi
}
k() { kubectl --request-timeout=60s "$@"; }
mark() { echo "setup: +$SECONDS""s $*"; }
die() {
  echo "setup: $*" >&2
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

# mark_of UID: a pod's identity as only the host can compute it. setup.sh
# stores the marks of the pods that must survive; a UID on its own would
# tell the trainee which pod is the odd one out.
mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

DB=ledger-db

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create the namespaces"
k apply -f manifests/10-phoenix-archive.yaml -f manifests/20-wren-agent.yaml -f manifests/30-archive-ports.yaml >/dev/null \
  || die "could not apply the workloads"
install_cilium "$ADDON"
kubectl -n "$DB" rollout status deploy/phoenix-archive --timeout="$(budget 120)s" >/dev/null || die "phoenix-archive did not roll out"
kubectl -n "$NS" rollout status deploy/wren-agent --timeout="$(budget 120)s" >/dev/null || die "wren-agent did not roll out"

# Five pods, sorted by name; the third gets the switch. The marks of the
# other four go on the Deployment, so that check.sh can tell whether they
# are still the same pods without the annotation naming the fifth.
pods=$(k -n "$NS" get pods -l app=wren-agent --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}{"\n"}{end}') \
  || die "could not list the agents"
[ "$(printf '%s\n' "$pods" | grep -c .)" -eq 5 ] || die "expected five wren-agent pods"
odd=$(printf '%s\n' "$pods" | sed -n 3p)
keep=""
while IFS='|' read -r name uid; do
  [ -n "$name" ] || continue
  if [ "$name" = "${odd%%|*}" ]; then continue; fi
  keep="$keep$(mark_of "$uid") "
done <<EOT
$pods
EOT
k -n "$NS" exec "${odd%%|*}" -c agent -- touch /var/run/wren/legacy-export >/dev/null || die "could not switch the legacy export on"
# One update each, so every metadata.generation that check.sh reads is 2.
k -n "$NS" annotate deploy wren-agent "ledger.internal/instance=$SEV_NONCE" "ledger.internal/keep=${keep% }" --overwrite >/dev/null \
  || die "could not tag wren-agent"
k -n "$DB" annotate deploy phoenix-archive "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag phoenix-archive"
k -n "$DB" annotate networkpolicy archive-ports "ledger.internal/instance=$SEV_NONCE" --overwrite >/dev/null || die "could not tag the policy"
mark "five agents report; one has the legacy export on"

for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if hubble observe --verdict DROPPED --to-port 9090 --last 5 2>/dev/null | grep 9090 >/dev/null; then
    mark "Hubble shows dropped connections to port 9090"
    exit 0
  fi
  sleep 3
done
hubble observe --last 10 >&2 || true
cilium_die "Hubble never showed a dropped connection to port 9090"
