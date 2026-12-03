import copy
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import REPO, case, changed, meta, summary

S = "k8s/extensions/install-the-operator"
CRD = "archiverules.ledger.internal"
SCENARIO_DIR = os.path.join(REPO, "scenarios", S)

with open(os.path.join(SCENARIO_DIR, "manifests", "staged", "crd.yaml")) as f:
    STAGED_CRD = yaml.safe_load(f)
with open(os.path.join(SCENARIO_DIR, "manifests", "staged", "operator.yaml")) as f:
    STAGED_OP = yaml.safe_load(f)


def crd(established="True", subresources=None, schema=None):
    obj = copy.deepcopy(STAGED_CRD)
    obj["status"] = {"conditions": [{"type": "Established", "status": established}]}
    if subresources is not None:
        obj["spec"]["versions"][0]["subresources"] = subresources
    if schema is not None:
        obj["spec"]["versions"][0]["schema"]["openAPIV3Schema"] = schema
    return obj


def operator(watch_ns="ledger", sa="wren-archiver", replicas=1, available=1, image=None, cmd=None):
    obj = copy.deepcopy(STAGED_OP)
    obj["spec"]["replicas"] = replicas
    obj["spec"]["template"]["spec"]["serviceAccountName"] = sa
    c = obj["spec"]["template"]["spec"]["containers"][0]
    c["env"] = [{"name": "WATCH_NAMESPACE", "value": watch_ns}]
    if image is not None:
        c["image"] = image
    if cmd is not None:
        c["command"][2] = cmd
    obj["status"] = {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": available}
    return obj


def phoenix(generation=2, replicas=1, nonce=True):
    return {"metadata": meta("phoenix-api", "ledger", generation=generation, nonce=nonce),
            "spec": {"replicas": replicas}}


def release_cm(nonce=True, immutable=True):
    o = {"metadata": meta("wren-archiver-release", "wren", nonce=nonce)}
    if immutable:
        o["immutable"] = True
    return o


def archive_rule(source="settlement", tier="cold", days=90, compress=False, gen=1, phase="Active", cm="archive-settlement-cold", obs_gen=1):
    o = {"metadata": meta("settlement-cold", "ledger", nonce=False, generation=gen),
         "spec": {"source": source, "storageTier": tier, "retentionDays": days, "compress": compress}}
    if phase is not None:
        o["status"] = {"phase": phase, "configMap": cm, "observedGeneration": obs_gen}
    return o


def reconciled_cm(source="settlement", tier="cold", days="90", compress="false", managed="wren-archiver"):
    return {"metadata": meta("archive-settlement-cold", "ledger", nonce=False,
                             labels={"ledger.internal/archive-rule": "settlement-cold",
                                     "app.kubernetes.io/managed-by": managed}),
            "data": {"source": source, "storageTier": tier, "retentionDays": days, "compress": compress}}


READ = {"apiGroups": ["ledger.internal"], "resources": ["archiverules"], "verbs": ["get", "list", "watch"]}
STATUS = {"apiGroups": ["ledger.internal"], "resources": ["archiverules/status"], "verbs": ["patch"]}
CMS = {"apiGroups": [""], "resources": ["configmaps"], "verbs": ["get", "create", "patch"]}
EVERYTHING = {"apiGroups": ["*"], "resources": ["*"], "verbs": ["*"]}


def role(*rules):
    return {"metadata": meta("wren-archiver", "ledger", nonce=False), "rules": list(rules)}


def binding(name="wren-archiver", kind="Role", ref="wren-archiver", ns="ledger"):
    return {"metadata": meta(name, ns, nonce=False), "roleRef": {"kind": kind, "name": ref},
            "subjects": [{"kind": "ServiceAccount", "name": "wren-archiver", "namespace": "wren"}]}


def cluster_role(name, *rules):
    return {"metadata": meta(name, nonce=False), "rules": list(rules)}


solved = {
    ("ledger", "deployments", "phoenix-api"): phoenix(),
    ("wren", "configmaps", "wren-archiver-release"): release_cm(),
    ("_", "customresourcedefinitions", CRD): crd(),
    ("wren", "serviceaccounts", "wren-archiver"): {"metadata": meta("wren-archiver", "wren", nonce=False)},
    ("wren", "deployments", "wren-archiver"): operator(),
    ("wren", "pods", "wren-archiver-7b8c"): {"metadata": meta("wren-archiver-7b8c", "wren", nonce=False,
                                                              labels={"app": "wren-archiver"})},
    ("ledger", "roles", "wren-archiver"): role(READ, STATUS, CMS),
    ("ledger", "rolebindings", "wren-archiver"): binding(),
    ("ledger", "archiverules", "settlement-cold"): archive_rule(),
    ("ledger", "configmaps", "archive-settlement-cold"): reconciled_cm(),
}

ok_log = {("wren", "wren-archiver-7b8c"): (
    "2026-12-03T12:00:00Z wren-archiver: settlement-cold: ConfigMap archive-settlement-cold kept, status written\n"
)}
forbidden_log = {("wren", "wren-archiver-7b8c"): (
    "2026-12-03T12:00:00Z wren-archiver: cannot list archiverules in default (HTTP 403): forbidden\n"
)}

case(S, "the reference solution", 0, "PASS: wren-archiver is installed", solved, ok_log)

start = {
    ("ledger", "deployments", "phoenix-api"): phoenix(),
    ("wren", "configmaps", "wren-archiver-release"): release_cm(),
}
case(S, "the start state", 1,
     ["CustomResourceDefinition archiverules.ledger.internal is not installed",
      "Deployment wren-archiver is not installed in namespace wren",
      "there is no ArchiveRule settlement-cold in ledger"],
     start, {})

case(S, "WATCH_NAMESPACE left as default", 1,
     "has WATCH_NAMESPACE='default'; configure it to watch namespace ledger",
     changed(solved, {"wren/deployments/wren-archiver": operator(watch_ns="default")}), forbidden_log)

case(S, "operator image swapped", 1, "runs image 'busybox:1.36'; keep the staged image",
     changed(solved, {"wren/deployments/wren-archiver": operator(image="busybox:1.36")}), ok_log)

case(S, "operator command replaced with stub", 1, "command was changed from the staged operator.yaml",
     changed(solved, {"wren/deployments/wren-archiver": operator(cmd="while true; do echo fake; sleep 5; done")}), ok_log)

case(S, "operator runs as default ServiceAccount", 1, "runs as ServiceAccount 'default'",
     changed(solved, {"wren/deployments/wren-archiver": operator(sa="default")}), ok_log)

case(S, "operator bound to cluster-admin", 1,
     ["in every namespace (a cluster-wide grant)", "has wildcard rights in ledger"],
     changed(solved, {"_/clusterroles/cluster-admin": cluster_role("cluster-admin", EVERYTHING),
                      "_/clusterrolebindings/wren-admin": binding("wren-admin", "ClusterRole", "cluster-admin", None)}),
     ok_log)

case(S, "Role widened with wildcards in ledger", 1,
     ["may delete ArchiveRules in ledger", "may change the spec of ArchiveRules in ledger"],
     changed(solved, {"ledger/roles/wren-archiver": role(
         {"apiGroups": ["ledger.internal"], "resources": ["*"], "verbs": ["*"]}, CMS)}), ok_log)

case(S, "ClusterRoleBinding for right rules (cluster-wide)", 1,
     "in every namespace (a cluster-wide grant)",
     changed(solved, {"ledger/roles/wren-archiver": None,
                      "ledger/rolebindings/wren-archiver": None,
                      "_/clusterroles/wren-archiver": cluster_role("wren-archiver", READ, STATUS, CMS),
                      "_/clusterrolebindings/wren-archiver": binding("wren-archiver", "ClusterRole", "wren-archiver", None)}),
     ok_log)

case(S, "missing status subresource permission", 1, "may not patch archiverules/status in ledger",
     changed(solved, {"ledger/roles/wren-archiver": role(READ, CMS)}), ok_log)

case(S, "CRD status subresource dropped", 1, "must be served, stored and keep the status subresource",
     changed(solved, {"_/customresourcedefinitions/" + CRD: crd(subresources={})}), ok_log)

case(S, "CRD schema weakened", 1, "openAPIV3Schema was changed from the staged crd.yaml",
     changed(solved, {"_/customresourcedefinitions/" + CRD: crd(schema={"type": "object"})}), ok_log)

case(S, "ArchiveRule compress left to default true", 1, "has spec.compress 'true'",
     changed(solved, {"ledger/archiverules/settlement-cold": archive_rule(compress=True)}), ok_log)

case(S, "ArchiveRule wrong retentionDays", 1, "has spec.retentionDays '30'; asked for: 90",
     changed(solved, {"ledger/archiverules/settlement-cold": archive_rule(days=30)}), ok_log)

case(S, "ConfigMap and status faked without operator log", 1,
     "wren-archiver has not logged reconciling settlement-cold",
     solved, forbidden_log)

case(S, "ConfigMap missing after ArchiveRule created", 1,
     "ConfigMap archive-settlement-cold in ledger was not reconciled",
     changed(solved, {"ledger/configmaps/archive-settlement-cold": None}), ok_log)

case(S, "status not written yet", 1, "ArchiveRule settlement-cold status is '",
     changed(solved, {"ledger/archiverules/settlement-cold": archive_rule(phase=None)}), ok_log)

case(S, "staged release ConfigMap recreated without nonce", 1,
     "ConfigMap wren-archiver-release in wren is not the staged release",
     changed(solved, {"wren/configmaps/wren-archiver-release": release_cm(nonce=False)}), ok_log)

case(S, "phoenix-api edited", 1, "Deployment phoenix-api in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-api": phoenix(generation=3)}), ok_log)

sys.exit(summary())
