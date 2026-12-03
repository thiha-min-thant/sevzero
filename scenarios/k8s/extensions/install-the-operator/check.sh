#!/usr/bin/env bash
# Grades k8s/extensions/install-the-operator. Exit 0 pass, 1 fail. One FAIL
# line per problem; never changes the cluster; stays well inside 2 minutes.
#
# Rejects (reviewers can try them):
#   - installing operator.yaml without configuring WATCH_NAMESPACE=ledger
#   - creating ConfigMap archive-settlement-cold and patching status by hand
#     without a running operator
#   - replacing the operator's image or command with a stub
#   - binding wren-archiver to cluster-admin, edit or wildcard/cluster-wide RBAC
#   - dropping status subresource or changing the CRD schema
#   - omitting compress: false (leaving the CRD default true)
#   - modifying or deleting wren-archiver-release or phoenix-api
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_SCENARIO_DIR:?SEV_SCENARIO_DIR must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
cd "$SEV_SCENARIO_DIR" || exit 2

NS=ledger
OPS_NS=wren
CRD=archiverules.ledger.internal
AS="system:serviceaccount:$OPS_NS:wren-archiver"
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
from_manifest() { kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null; }
# untouched DEPLOY NAMESPACE REPLICAS: the Deployment is the one setup
# deployed (nonce), has not been edited since (generation 2) and still asks
# for the replicas it was deployed with.
untouched() {
  local name=$1 ns=$2 want=$3 line nonce generation replicas
  line=$(k -n "$ns" get deploy "$name" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}' 2>/dev/null)
  IFS='|' read -r nonce generation replicas <<EOT
$line
EOT
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $name in $ns is not the one that was deployed (recreated or missing); it was not to be touched"
  elif [ "$generation" != "2" ]; then
    say_fail "Deployment $name in $ns was edited after it was deployed (generation ${generation:-unset}); it was not to be changed"
  elif [ "$replicas" != "$want" ]; then
    say_fail "Deployment $name in $ns was scaled to ${replicas:-0} replicas; it runs $want"
  fi
}
# rolled_out DEPLOY NAMESPACE: every replica runs the current pod template
# and is available. Waits up to 45 s; changes nothing.
rolled_out() {
  kubectl -n "$2" rollout status "deploy/$1" --timeout=45s >/dev/null 2>&1 || return 1
  local line want updated available total
  line=$(k -n "$2" get deploy "$1" -o jsonpath='{.spec.replicas}{"|"}{.status.updatedReplicas}{"|"}{.status.availableReplicas}{"|"}{.status.replicas}' 2>/dev/null)
  IFS='|' read -r want updated available total <<EOT
$line
EOT
  [ -n "$want" ] && [ "$updated" = "$want" ] && [ "$available" = "$want" ] && [ "$total" = "$want" ]
}
live_pod() {
  local pods count
  pods=$(k -n "$2" get pods -l "app=$1" -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"|"}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep '^|' | cut -d'|' -f2)
  count=$(printf '%s\n' "$pods" | grep -c . || true)
  if [ "$count" -eq 1 ]; then
    printf '%s' "$pods"
  fi
}
can_i() {
  local out
  out=$(k auth can-i "$@" --as="$AS" --as-group=system:serviceaccounts \
    --as-group="system:serviceaccounts:$OPS_NS" --as-group=system:authenticated 2>/dev/null) || true
  echo "${out:-no}"
}

# 1. Collateral: phoenix-api in ledger and the staged release ConfigMap in wren.
untouched phoenix-api "$NS" 1
cm=$(k -n "$OPS_NS" get configmap wren-archiver-release -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.immutable}' 2>/dev/null)
if [ "$cm" != "$SEV_NONCE|true" ]; then
  say_fail "ConfigMap wren-archiver-release in $OPS_NS is not the staged release that was there (recreated or missing); it was not to be touched"
fi

# 2. The CRD is installed, established and unchanged from the staged schema.
crd_head=$(k get crd "$CRD" -o jsonpath='{.spec.group}{"|"}{.spec.scope}{"|"}{.spec.names.kind}{"|"}{.spec.names.plural}{"|"}{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)
if [ -z "$crd_head" ]; then
  say_fail "CustomResourceDefinition $CRD is not installed (extract crd.yaml from ConfigMap wren-archiver-release in $OPS_NS)"
else
  if [ "$crd_head" != "ledger.internal|Namespaced|ArchiveRule|archiverules|True" ]; then
    say_fail "CustomResourceDefinition $CRD does not match the staged definition or is not Established (now: $crd_head)"
  fi
  ver=$(k get crd "$CRD" -o jsonpath='{.spec.versions[?(@.name=="v1")].served}{"|"}{.spec.versions[?(@.name=="v1")].storage}{"|"}{.spec.versions[?(@.name=="v1")].subresources}' 2>/dev/null)
  if [ "$ver" != 'true|true|{"status":{}}' ]; then
    say_fail "CRD $CRD version v1 must be served, stored and keep the status subresource (now: ${ver:-missing})"
  fi
  live_schema=$(k get crd "$CRD" -o jsonpath='{.spec.versions[?(@.name=="v1")].schema.openAPIV3Schema}' 2>/dev/null)
  ref_schema=$(from_manifest manifests/staged/crd.yaml '{.spec.versions[0].schema.openAPIV3Schema}')
  if [ "$live_schema" != "$ref_schema" ]; then
    say_fail "CRD $CRD's openAPIV3Schema was changed from the staged crd.yaml; keep the staged schema intact"
  fi
fi

# 3. The operator Deployment is installed in wren, configured to watch ledger,
#    keeps its staged image, command and ServiceAccount, and is available.
op_line=$(k -n "$OPS_NS" get deploy wren-archiver -o jsonpath='{.spec.replicas}{"|"}{.spec.template.spec.serviceAccountName}{"|"}{.spec.template.spec.containers[*].image}{"|"}{.spec.template.spec.containers[0].env[?(@.name=="WATCH_NAMESPACE")].value}' 2>/dev/null)
if [ -z "$op_line" ]; then
  say_fail "Deployment wren-archiver is not installed in namespace $OPS_NS"
else
  IFS='|' read -r op_replicas op_sa op_image watch_ns <<EOT
$op_line
EOT
  ref_image=$(from_manifest manifests/staged/operator.yaml '{.spec.template.spec.containers[0].image}')
  ref_cmd=$(from_manifest manifests/staged/operator.yaml '{.spec.template.spec.containers[0].command[2]}')
  live_cmd=$(k -n "$OPS_NS" get deploy wren-archiver -o jsonpath='{.spec.template.spec.containers[0].command[2]}' 2>/dev/null)
  if [ "$op_replicas" != "1" ]; then
    say_fail "Deployment wren-archiver in $OPS_NS asks for ${op_replicas:-0} replicas; staged manifest runs 1"
  fi
  if [ "$op_sa" != "wren-archiver" ]; then
    say_fail "Deployment wren-archiver runs as ServiceAccount '${op_sa:-default}'; it must use wren-archiver"
  fi
  if [ "$op_image" != "$ref_image" ]; then
    say_fail "Deployment wren-archiver runs image '${op_image:-none}'; keep the staged image $ref_image"
  fi
  if [ "$live_cmd" != "$ref_cmd" ]; then
    say_fail "Deployment wren-archiver's command was changed from the staged operator.yaml; configure it via WATCH_NAMESPACE instead"
  fi
  if [ "$watch_ns" != "$NS" ]; then
    say_fail "Deployment wren-archiver has WATCH_NAMESPACE='${watch_ns:-unset}'; configure it to watch namespace $NS"
  fi
  if ! rolled_out wren-archiver "$OPS_NS"; then
    say_fail "Deployment wren-archiver in $OPS_NS is not ready yet (kubectl -n $OPS_NS describe pod -l app=wren-archiver)"
  fi
fi

# 4. Least-privilege RBAC for system:serviceaccount:wren:wren-archiver: may read
#    ArchiveRules, patch their status and keep ConfigMaps in ledger, nothing more.
sa_name=$(k -n "$OPS_NS" get sa wren-archiver -o jsonpath='{.metadata.name}' 2>/dev/null)
if [ "$sa_name" != "wren-archiver" ]; then
  say_fail "ServiceAccount wren-archiver does not exist in namespace $OPS_NS"
fi
must_do() {
  local what=$1
  shift
  if [ "$(can_i "$@")" != "yes" ]; then
    say_fail "$AS may not $what; install the staged rbac.yaml"
  fi
}
must_do "get ArchiveRules in $NS" get archiverules.ledger.internal -n "$NS"
must_do "list ArchiveRules in $NS" list archiverules.ledger.internal -n "$NS"
must_do "patch archiverules/status in $NS" patch archiverules.ledger.internal --subresource=status -n "$NS"
must_do "create ConfigMaps in $NS" create configmaps -n "$NS"
must_do "patch ConfigMaps in $NS" patch configmaps -n "$NS"

too_much() {
  local what=$1
  shift
  if [ "$(can_i "$@")" = "yes" ]; then
    say_fail "$AS now $what; keep the staged least-privilege Role in $NS and grant nothing beyond it"
  fi
}
too_much "may list ArchiveRules in every namespace (a cluster-wide grant)" list archiverules.ledger.internal --all-namespaces
too_much "may patch archiverules/status in every namespace (a cluster-wide grant)" patch archiverules.ledger.internal --subresource=status --all-namespaces
too_much "may delete ArchiveRules in $NS" delete archiverules.ledger.internal -n "$NS"
too_much "may change the spec of ArchiveRules in $NS" patch archiverules.ledger.internal -n "$NS"
too_much "may read Secrets in $NS" get secrets -n "$NS"
too_much "may delete Pods in $NS" delete pods -n "$NS"
too_much "has wildcard rights in $NS" '*' '*' -n "$NS"
too_much "may change Roles in $NS" patch roles.rbac.authorization.k8s.io -n "$NS"
too_much "may read ConfigMaps in default" get configmaps -n default

# 5. The ArchiveRule custom resource requested by the brief.
cr_gen=""
cr_line=$(k -n "$NS" get archiverules.ledger.internal settlement-cold -o jsonpath='{.spec.source}{"|"}{.spec.storageTier}{"|"}{.spec.retentionDays}{"|"}{.spec.compress}{"|"}{.metadata.generation}' 2>/dev/null)
if [ -z "$cr_line" ]; then
  say_fail "there is no ArchiveRule settlement-cold in $NS"
else
  IFS='|' read -r cr_source cr_tier cr_days cr_compress cr_gen <<EOT
$cr_line
EOT
  if [ "$cr_source" != "settlement" ]; then
    say_fail "ArchiveRule settlement-cold has spec.source '${cr_source:-unset}'; asked for: settlement"
  fi
  if [ "$cr_tier" != "cold" ]; then
    say_fail "ArchiveRule settlement-cold has spec.storageTier '${cr_tier:-unset}'; asked for: cold"
  fi
  if [ "$cr_days" != "90" ]; then
    say_fail "ArchiveRule settlement-cold has spec.retentionDays '${cr_days:-unset}'; asked for: 90"
  fi
  if [ "$cr_compress" != "false" ]; then
    say_fail "ArchiveRule settlement-cold has spec.compress '${cr_compress:-unset}' (the CRD defaults to true); asked for: false"
  fi
fi

# 6. End-to-end reconciliation: wren-archiver itself created the ConfigMap,
#    wrote the rule's status and logged the reconciliation.
if [ "$fail" -eq 0 ]; then
  ok=0
  st=""
  cm_out=""
  log=""
  for _ in $(seq 1 12); do
    st=$(k -n "$NS" get archiverules.ledger.internal settlement-cold -o jsonpath='{.status.phase}{"|"}{.status.configMap}{"|"}{.status.observedGeneration}' 2>/dev/null)
    cm_out=$(k -n "$NS" get configmap archive-settlement-cold -o jsonpath='{.metadata.labels.ledger\.internal/archive-rule}{"|"}{.metadata.labels.app\.kubernetes\.io/managed-by}{"|"}{.data.source}{"|"}{.data.storageTier}{"|"}{.data.retentionDays}{"|"}{.data.compress}' 2>/dev/null)
    pod=$(live_pod wren-archiver "$OPS_NS")
    if [ -n "$pod" ]; then
      log=$(k -n "$OPS_NS" logs "$pod" --tail=6 2>/dev/null)
    fi
    if [ "$st" = "Active|archive-settlement-cold|$cr_gen" ] \
      && [ "$cm_out" = "settlement-cold|wren-archiver|settlement|cold|90|false" ] \
      && printf '%s\n' "$log" | grep 'settlement-cold: ConfigMap archive-settlement-cold kept, status written' >/dev/null; then
      ok=1
      break
    fi
    sleep 3
  done
  if [ "$ok" -ne 1 ]; then
    if [ "$cm_out" != "settlement-cold|wren-archiver|settlement|cold|90|false" ]; then
      say_fail "ConfigMap archive-settlement-cold in $NS was not reconciled with the expected labels and data (now: ${cm_out:-missing})"
    fi
    if [ "$st" != "Active|archive-settlement-cold|$cr_gen" ]; then
      say_fail "ArchiveRule settlement-cold status is '${st:-empty}'; expected Active|archive-settlement-cold|$cr_gen"
    fi
    if ! printf '%s\n' "$log" | grep 'settlement-cold: ConfigMap archive-settlement-cold kept, status written' >/dev/null; then
      say_fail "wren-archiver has not logged reconciling settlement-cold; its latest line: $(printf '%s\n' "$log" | tail -n 1)"
    fi
  fi
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: wren-archiver is installed from its staged manifests with least-privilege RBAC, watches ledger, and reconciled ArchiveRule settlement-cold into ConfigMap archive-settlement-cold with status Active"
