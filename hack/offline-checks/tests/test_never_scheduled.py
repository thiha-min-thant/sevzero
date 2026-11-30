import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/extensions/never-scheduled"
CRD = "reportschedules.ledger.internal"


def operator(generation=2, account="wren-operator", replicas=1, nonce=True):
    return {"metadata": meta("wren-operator", "ledger", generation=generation, nonce=nonce),
            "spec": {"replicas": replicas, "template": {"spec": {"serviceAccountName": account}}}}


def schedule(name, phase=True, generation=1, nonce=True):
    o = {"metadata": meta(name, "ledger", generation=generation, nonce=nonce),
         "spec": {"schedule": "0 6 * * 1", "format": "csv"}}
    if phase:
        o["status"] = {"phase": "Scheduled", "cronJob": "report-" + name}
    return o


READ = {"apiGroups": ["ledger.internal"], "resources": ["reportschedules"], "verbs": ["get", "list", "watch"]}
JOBS = {"apiGroups": ["batch"], "resources": ["cronjobs"], "verbs": ["get", "create", "patch"]}
STATUS = {"apiGroups": ["ledger.internal"], "resources": ["reportschedules/status"], "verbs": ["patch"]}


def role(*extra):
    return {"metadata": meta("wren-operator", "ledger", nonce=False), "rules": [READ, JOBS] + list(extra)}


def binding(name="wren-operator", kind="Role", ref="wren-operator", ns="ledger"):
    return {"metadata": meta(name, ns, nonce=False), "roleRef": {"kind": kind, "name": ref},
            "subjects": [{"kind": "ServiceAccount", "name": "wren-operator", "namespace": "ledger"}]}


def cluster_role(name, *rules):
    return {"metadata": meta(name, nonce=False), "rules": list(rules)}


EVERYTHING = {"apiGroups": ["*"], "resources": ["*"], "verbs": ["*"]}
EDIT = [{"apiGroups": [""], "resources": ["pods", "secrets", "configmaps", "services"],
         "verbs": ["get", "list", "watch", "create", "update", "patch", "delete"]},
        {"apiGroups": ["apps"], "resources": ["deployments"], "verbs": ["get", "list", "watch", "create", "update", "patch", "delete"]}]

solved = {
    ("ledger", "deployments", "wren-operator"): operator(),
    ("_", "customresourcedefinitions", CRD): {"metadata": meta(CRD, generation=1)},
    ("ledger", "reportschedules", "weekly-summary"): schedule("weekly-summary"),
    ("ledger", "reportschedules", "nightly-settlement"): schedule("nightly-settlement"),
    ("ledger", "roles", "wren-operator"): role(STATUS),
    ("ledger", "rolebindings", "wren-operator"): binding(),
}
ok_log = {("ledger", "deploy/wren-operator"): "".join(
    "2026-11-30T12:00:0%dZ wren-operator: %s: CronJob report-%s kept, status written\n" % (i, n, n)
    for i, n in enumerate(["nightly-settlement", "weekly-summary"] * 3))}
refused = {("ledger", "deploy/wren-operator"): "".join(
    "2026-11-30T12:00:0%dZ wren-operator: %s: CronJob report-%s kept, but cannot write status (HTTP 403): reportschedules.ledger.internal \"%s\" is forbidden\n" % (i, n, n, n)
    for i, n in enumerate(["nightly-settlement", "weekly-summary"] * 3))}
NOT_YET = "may not patch reportschedules/status in ledger"

case(S, "the reference solution", 0, "PASS: wren-operator may write the status", solved, ok_log)
start = changed(solved, {"ledger/roles/wren-operator": role(),
                         "ledger/reportschedules/weekly-summary": schedule("weekly-summary", phase=False),
                         "ledger/reportschedules/nightly-settlement": schedule("nightly-settlement", phase=False)})
case(S, "the start state", 1, NOT_YET, start, refused, not_text=["now may", "now has"])
case(S, "the status written by hand", 1, NOT_YET, changed(solved, {"ledger/roles/wren-operator": role()}), refused)
case(S, "a rule for a ReportSchedule that is named status", 1, NOT_YET,
     changed(solved, {"ledger/roles/wren-operator": role(
         {"apiGroups": ["ledger.internal"], "resources": ["reportschedules"], "resourceNames": ["status"], "verbs": ["patch"]})}), refused)
case(S, "patch on the main resource instead", 1, [NOT_YET, "may change the spec of ReportSchedules"],
     changed(solved, {"ledger/roles/wren-operator": role(
         {"apiGroups": ["ledger.internal"], "resources": ["reportschedules"], "verbs": ["patch"]})}), refused)
case(S, "the status rule in the wrong API group", 1, NOT_YET,
     changed(solved, {"ledger/roles/wren-operator": role(
         {"apiGroups": [""], "resources": ["reportschedules/status"], "verbs": ["patch"]})}), refused)
case(S, "wildcards in the Role", 1, ["may delete ReportSchedules", "may change the spec of ReportSchedules"],
     changed(solved, {"ledger/roles/wren-operator": role(
         {"apiGroups": ["ledger.internal"], "resources": ["*"], "verbs": ["*"]})}), ok_log)
case(S, "everything in the namespace", 1, ["has wildcard rights in ledger", "may read Secrets in ledger", "may change Roles in ledger"],
     changed(solved, {"ledger/roles/wren-operator": role(EVERYTHING)}), ok_log, not_text="in every namespace")
case(S, "bound to cluster-admin", 1, ["in every namespace (a cluster-wide grant)", "has wildcard rights in ledger"],
     changed(solved, {"_/clusterroles/cluster-admin": cluster_role("cluster-admin", EVERYTHING),
                      "_/clusterrolebindings/wren-operator-admin": binding("wren-operator-admin", "ClusterRole", "cluster-admin", None)}), ok_log)
case(S, "edit in the namespace, and the status rule", 1, ["may read Secrets in ledger", "may delete Pods in ledger"],
     changed(solved, {"_/clusterroles/edit": cluster_role("edit", *EDIT),
                      "ledger/rolebindings/wren-operator-edit": binding("wren-operator-edit", "ClusterRole", "edit")}), ok_log,
     not_text=["in every namespace", NOT_YET])
case(S, "the right rule, cluster-wide", 1, "in every namespace (a cluster-wide grant)",
     changed(solved, {"ledger/roles/wren-operator": role(),
                      "_/clusterroles/wren-status": cluster_role("wren-status", STATUS),
                      "_/clusterrolebindings/wren-status": binding("wren-status", "ClusterRole", "wren-status", None)}), ok_log,
     not_text=NOT_YET)
case(S, "the right rule in a ClusterRole, bound in the namespace only", 0, "PASS",
     changed(solved, {"ledger/roles/wren-operator": role(),
                      "_/clusterroles/wren-status": cluster_role("wren-status", STATUS),
                      "ledger/rolebindings/wren-status": binding("wren-status", "ClusterRole", "wren-status")}), ok_log)
case(S, "update beside patch on the status", 0, "PASS",
     changed(solved, {"ledger/roles/wren-operator": role(
         {"apiGroups": ["ledger.internal"], "resources": ["reportschedules/status"], "verbs": ["get", "patch", "update"]})}), ok_log)
case(S, "the operator moved to the default account", 1, ["was edited after it was deployed", "runs as ServiceAccount 'default'"],
     changed(solved, {"ledger/deployments/wren-operator": operator(3, "default")}), ok_log)
case(S, "the definition edited", 1, "crd reportschedules.ledger.internal was edited (generation 2)",
     changed(solved, {"_/customresourcedefinitions/" + CRD: {"metadata": meta(CRD, generation=2)}}), ok_log)
case(S, "a ReportSchedule recreated", 1, "weekly-summary is not the one that was there",
     changed(solved, {"ledger/reportschedules/weekly-summary": schedule("weekly-summary", nonce=False)}), ok_log)
case(S, "a ReportSchedule's spec edited", 1, "nightly-settlement was edited (generation 2)",
     changed(solved, {"ledger/reportschedules/nightly-settlement": schedule("nightly-settlement", generation=2)}), ok_log)
case(S, "the rule is right and the operator has not written yet", 1, "has not recorded both reports as Scheduled",
     changed(solved, {"ledger/reportschedules/weekly-summary": schedule("weekly-summary", phase=False)}), refused)
case(S, "statuses there, but the log still shows the refusal", 1, "has not recorded both reports as Scheduled",
     solved, refused)
sys.exit(summary())
