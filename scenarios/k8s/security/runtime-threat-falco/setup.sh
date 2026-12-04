#!/usr/bin/env bash
# Plants the incident for k8s/security/runtime-threat-falco: Falco running
# with modern_ebpf and a custom rule watching /etc/shadow in namespace ledger,
# alongside four identical-looking phoenix-worker Deployments where one
# triggers the rule every few seconds. Waits for the SYMPTOM as the trainee
# will meet it: Falco logs a Ledger shadow access warning naming the pod.
# Runs on the host with kubectl only, written for bash 3.2.
set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR"

NS=ledger
FALCO_NS=falco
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
  kubectl --request-timeout=10s -n "$FALCO_NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$FALCO_NS" describe pod -l app=falco >&2 || true
  kubectl --request-timeout=10s -n "$FALCO_NS" logs ds/falco --tail=20 >&2 || true
  kubectl --request-timeout=10s -n "$FALCO_NS" logs ds/falco --previous --tail=40 >&2 || true
  kubectl --request-timeout=10s -n "$NS" get all >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

# mark_of VALUE: one-way identity token derived from SEV_NONCE so the nonce
# itself never appears in the cluster and healthy-workload hashes cannot be
# inverted or forged.
mark_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$1" | shasum -a 256)
  fi
  printf '%s' "${digest:0:16}"
}

k apply -f manifests/00-namespaces.yaml >/dev/null || die "could not create namespaces"
k apply -f manifests/10-falco-rules.yaml >/dev/null || die "could not apply falco-rules ConfigMap"
k apply -f manifests/20-falco-daemonset.yaml >/dev/null || die "could not apply Falco DaemonSet"
k apply -f manifests/30-phoenix-workers.yaml >/dev/null || die "could not apply phoenix-worker Deployments"

kubectl -n "$FALCO_NS" rollout status ds/falco --timeout="$(budget 180)s" >/dev/null || die "Falco DaemonSet did not roll out"
for d in phoenix-worker-alpha phoenix-worker-beta phoenix-worker-gamma phoenix-worker-delta; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
mark "Falco and all four phoenix-worker Deployments are ready"

# Four Deployments sorted by name; the third is switched on at runtime so all
# four manifests remain identical. Only hashed identities of the other three
# are recorded on the namespace.
deploys=$(k -n "$NS" get deploy -l app.kubernetes.io/part-of=phoenix-workers --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}{"\n"}{end}') \
  || die "could not list phoenix-worker Deployments"
[ "$(printf '%s\n' "$deploys" | grep -c .)" -eq 4 ] || die "expected four phoenix-worker Deployments"
rogue_line=$(printf '%s\n' "$deploys" | sed -n 3p)
rogue_deploy=${rogue_line%%|*}

nl='
'
keep_deploys_raw=""
keep_pods_raw=""
rogue_pod=""
while IFS='|' read -r dname duid; do
  [ -n "$dname" ] || continue
  dmark=$(mark_of "deploy:$dname:$duid")
  # Tag every worker Deployment uniformly so none stands out; each moves to
  # generation 2.
  k -n "$NS" annotate deploy "$dname" "ledger.internal/instance=$dmark" --overwrite >/dev/null \
    || die "could not annotate $dname"
  pline=$(k -n "$NS" get pods -l "app=$dname" -o jsonpath='{.items[0].metadata.name}|{.items[0].metadata.uid}') \
    || die "could not read pod for $dname"
  pname=${pline%%|*}
  puid=${pline#*|}
  [ -n "$pname" ] && [ -n "$puid" ] || die "missing pod identity for $dname"
  if [ "$dname" = "$rogue_deploy" ]; then
    rogue_pod=$pname
  else
    keep_deploys_raw="${keep_deploys_raw}${dmark}${nl}"
    keep_pods_raw="${keep_pods_raw}$(mark_of "pod:$puid")${nl}"
  fi
done <<EOT
$deploys
EOT

[ -n "$rogue_pod" ] || die "could not identify the compromised worker pod"
keep_deploys=$(printf '%s\n' "$keep_deploys_raw" | grep . | sort | tr '\n' ' ')
keep_deploys=${keep_deploys% }
keep_pods=$(printf '%s\n' "$keep_pods_raw" | grep . | sort | tr '\n' ' ')
keep_pods=${keep_pods% }

# Plant the runtime trigger inside the one worker pod.
k -n "$NS" exec "$rogue_pod" -c worker -- touch /var/run/phoenix/shadow-probe >/dev/null \
  || die "could not activate the runtime trigger"

# Record unforgeable UID-bound marks for Falco and both namespaces.
ledger_ns_uid=$(k get ns "$NS" -o jsonpath='{.metadata.uid}') || die "could not read namespace $NS uid"
falco_ns_uid=$(k get ns "$FALCO_NS" -o jsonpath='{.metadata.uid}') || die "could not read namespace $FALCO_NS uid"
falco_ds_uid=$(k -n "$FALCO_NS" get ds falco -o jsonpath='{.metadata.uid}') || die "could not read ds/falco uid"
falco_cm_uid=$(k -n "$FALCO_NS" get cm falco-rules -o jsonpath='{.metadata.uid}') || die "could not read cm/falco-rules uid"

falco_ns_mark=$(mark_of "ns:$FALCO_NS:$falco_ns_uid")
falco_ds_mark=$(mark_of "ds:$falco_ds_uid")
falco_cm_mark=$(mark_of "cm:$falco_cm_uid")
ledger_ns_mark=$(mark_of "ns:$NS:$ledger_ns_uid")
seal=$(mark_of "seal:$keep_deploys|$keep_pods|$falco_ns_mark|$falco_ds_mark|$falco_cm_mark")

k annotate ns "$FALCO_NS" "ledger.internal/instance=$falco_ns_mark" --overwrite >/dev/null || die "could not tag namespace $FALCO_NS"
k -n "$FALCO_NS" annotate ds falco "ledger.internal/instance=$falco_ds_mark" --overwrite >/dev/null || die "could not tag ds/falco"
k -n "$FALCO_NS" annotate cm falco-rules "ledger.internal/instance=$falco_cm_mark" --overwrite >/dev/null || die "could not tag cm/falco-rules"
ds_gen=$(k -n "$FALCO_NS" get ds falco -o jsonpath='{.metadata.generation}')
[ "$ds_gen" = "1" ] || die "expected ds/falco generation 1 after annotating, got ${ds_gen:-unset}"

k annotate ns "$NS" \
  "ledger.internal/instance=$ledger_ns_mark" \
  "ledger.internal/keep-deploys=$keep_deploys" \
  "ledger.internal/keep-pods=$keep_pods" \
  "ledger.internal/falco-ns=$falco_ns_mark" \
  "ledger.internal/falco-ds=$falco_ds_mark" \
  "ledger.internal/falco-cm=$falco_cm_mark" \
  "ledger.internal/seal=$seal" \
  --overwrite >/dev/null || die "could not seal scenario marks on namespace $NS"

mark "waiting for Falco to log the shadow access alert"
for _ in $(seq 1 30); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  if k -n "$FALCO_NS" logs ds/falco --tail=40 2>/dev/null | grep 'Ledger shadow access' | grep "pod=$rogue_pod" >/dev/null; then
    mark "Falco is logging Ledger shadow access warnings for the compromised worker"
    exit 0
  fi
  sleep 3
done
die "Falco never logged a Ledger shadow access alert for the compromised worker"
