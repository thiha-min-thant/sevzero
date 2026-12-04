#!/usr/bin/env bash
# Plants the incident for k8s/observability/top-memory-consumer: metrics-server
# serving live pod metrics alongside four identical-spec phoenix-cache
# Deployments in namespace ledger, one of which holds ~96 MiB of resident memory
# via a runtime trigger while the other three stay under 15 MiB. Seals UID-bound
# SHA-256 marks on namespace ledger without placing SEV_NONCE or the rogue
# workload's name into the cluster. Waits until kubectl top reports >= 60Mi on
# the rogue pod and < 25Mi on the other three.
# Runs on the host with kubectl only, written for bash 3.2.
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
  kubectl --request-timeout=10s -n "$NS" top pods >&2 || true
  kubectl --request-timeout=10s -n "$NS" get events --sort-by=.lastTimestamp 2>/dev/null | tail -n 15 >&2 || true
  exit 1
}

ADDON="$SEV_SCENARIO_DIR/../../_addons/metrics-server"
[ -f "$ADDON/install.sh" ] || die "the metrics-server add-on is not at $ADDON; this scenario needs scenarios/k8s/_addons beside its topic directory"
# shellcheck source=/dev/null
. "$ADDON/install.sh"

# mark_of VALUE: one-way identity token derived from SEV_NONCE so the nonce
# itself never enters the cluster and healthy workload hashes cannot be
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

mem_to_mi() {
  local raw=$1 num
  case "$raw" in
    *Gi) num=${raw%Gi}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( num * 1024 ))" ;;
    *Mi) num=${raw%Mi}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$num" ;;
    *Ki) num=${raw%Ki}; case "$num" in ''|*[!0-9]*) return 1 ;; esac; printf '%s' "$(( num / 1024 ))" ;;
    ''|*[!0-9]*) return 1 ;;
    *) printf '%s' "$(( raw / 1048576 ))" ;;
  esac
}

k apply -f manifests/00-namespace.yaml >/dev/null || die "could not create namespace $NS"
k apply -f manifests/10-phoenix-caches.yaml >/dev/null || die "could not apply phoenix-cache Deployments"

install_metrics_server "$ADDON"

for d in phoenix-cache-alpha phoenix-cache-beta phoenix-cache-gamma phoenix-cache-delta; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout="$(budget 120)s" >/dev/null || die "$d did not roll out"
done
mark "all four phoenix-cache Deployments are ready"

# Four Deployments sorted by name; the third gets the runtime memory hold so
# all four manifests stay identical. Only hashed identities of the other three
# are recorded on the namespace.
deploys=$(k -n "$NS" get deploy -l app.kubernetes.io/part-of=phoenix-cache --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.uid}{"\n"}{end}') \
  || die "could not list phoenix-cache Deployments"
[ "$(printf '%s\n' "$deploys" | grep -c .)" -eq 4 ] || die "expected four phoenix-cache Deployments"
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
  # Tag every cache Deployment uniformly so none stands out; each moves to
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

[ -n "$rogue_pod" ] || die "could not identify the runaway cache pod"
keep_deploys=$(printf '%s\n' "$keep_deploys_raw" | grep . | sort | tr '\n' ' ')
keep_deploys=${keep_deploys% }
keep_pods=$(printf '%s\n' "$keep_pods_raw" | grep . | sort | tr '\n' ' ')
keep_pods=${keep_pods% }

# Activate the ~96 MiB resident memory hold inside the single rogue pod.
k -n "$NS" exec "$rogue_pod" -c cache -- touch /var/run/phoenix/cache-leak >/dev/null \
  || die "could not activate the runtime memory hold"

# Seal UID-bound marks for namespace ledger and metrics-server collateral.
ledger_ns_uid=$(k get ns "$NS" -o jsonpath='{.metadata.uid}') || die "could not read namespace $NS uid"
ms_uid=$(k -n kube-system get deploy metrics-server -o jsonpath='{.metadata.uid}') || die "could not read deploy/metrics-server uid"
ms_gen=$(k -n kube-system get deploy metrics-server -o jsonpath='{.metadata.generation}') || die "could not read deploy/metrics-server generation"
[ "$ms_gen" = "2" ] || die "expected deploy/metrics-server generation 2 after install, got ${ms_gen:-unset}"
api_uid=$(k get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.metadata.uid}') || die "could not read apiservice v1beta1.metrics.k8s.io uid"

ledger_ns_mark=$(mark_of "ns:$NS:$ledger_ns_uid")
ms_deploy_mark=$(mark_of "deploy:metrics-server:$ms_uid")
ms_api_mark=$(mark_of "apiservice:v1beta1.metrics.k8s.io:$api_uid")
seal=$(mark_of "seal:$keep_deploys|$keep_pods|$ms_deploy_mark|$ms_api_mark")

k annotate ns "$NS" \
  "ledger.internal/instance=$ledger_ns_mark" \
  "ledger.internal/keep-deploys=$keep_deploys" \
  "ledger.internal/keep-pods=$keep_pods" \
  "ledger.internal/metrics-deploy=$ms_deploy_mark" \
  "ledger.internal/metrics-api=$ms_api_mark" \
  "ledger.internal/seal=$seal" \
  --overwrite >/dev/null || die "could not seal scenario marks on namespace $NS"

mark "waiting for kubectl top to report >= 60Mi on the runaway pod and < 25Mi on the other three"
for _ in $(seq 1 35); do
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  top_out=$(k -n "$NS" top pods --no-headers 2>/dev/null || true)
  if [ -n "$top_out" ]; then
    rogue_ok=0
    healthy_ok=0
    bad_metric=0
    while read -r pname _ pmem _; do
      [ -n "$pname" ] || continue
      if ! mi=$(mem_to_mi "$pmem"); then
        bad_metric=1
        break
      fi
      if [ "$pname" = "$rogue_pod" ]; then
        if [ "$mi" -ge 60 ]; then
          rogue_ok=1
        fi
      else
        if [ "$mi" -lt 25 ]; then
          healthy_ok=$(( healthy_ok + 1 ))
        else
          bad_metric=1
        fi
      fi
    done <<EOT
$top_out
EOT
    if [ "$bad_metric" -eq 0 ] && [ "$rogue_ok" -eq 1 ] && [ "$healthy_ok" -eq 3 ]; then
      mark "symptom confirmed: kubectl top reports >= 60Mi on the runaway pod and < 25Mi on the three healthy pods"
      exit 0
    fi
  fi
  sleep 3
done

die "kubectl top never showed the expected memory separation (last top: ${top_out:-none})"
