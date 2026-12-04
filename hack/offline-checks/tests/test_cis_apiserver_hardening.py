import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/security/cis-apiserver-hardening"
NODE = "kind-control-plane"
APISERVER = "kube-apiserver-" + NODE
PROBE_POD = "wren-audit-probe-abcde"

BASE_CMD = [
    "kube-apiserver",
    "--anonymous-auth=false",
    "--profiling=false",
    "--authorization-mode=Node,RBAC",
    "--enable-admission-plugins=NodeRestriction",
]


def apiserver_pod(cmd=None, ready=True, wait_reason=""):
    cs = {"name": "kube-apiserver", "ready": ready}
    if wait_reason:
        cs["state"] = {"waiting": {"reason": wait_reason}}
    return {
        "metadata": meta(APISERVER, "kube-system", nonce=False, labels={"component": "kube-apiserver"}),
        "spec": {
            "containers": [{
                "name": "kube-apiserver",
                "command": list(cmd if cmd is not None else BASE_CMD),
            }],
        },
        "status": {"containerStatuses": [cs]},
    }


def make_table(apiservers="kube-system/" + APISERVER, list_cm="false", get_cm="false", list_sec="false", get_sec="false"):
    return (
        "get pods -A -l component=kube-apiserver*\t%s\n"
        "create -f probes/sar-anon-list-cm.yaml*\t%s\n"
        "create -f probes/sar-anon-get-cm.yaml*\t%s\n"
        "create -f probes/sar-anon-list-secrets.yaml*\t%s\n"
        "create -f probes/sar-anon-get-secrets.yaml*\t%s\n"
    ) % (apiservers, list_cm, get_cm, list_sec, get_sec)


ANON_CR = {
    "metadata": meta("wren-anon-leak", nonce=False),
    "rules": [{"apiGroups": [""], "resources": ["configmaps", "secrets"], "verbs": ["get", "list"]}],
}
ANON_CRB = {
    "metadata": meta("wren-anon-leak", nonce=False),
    "subjects": [{"kind": "User", "name": "system:anonymous", "apiGroup": "rbac.authorization.k8s.io"}],
    "roleRef": {"kind": "ClusterRole", "name": "wren-anon-leak", "apiGroup": "rbac.authorization.k8s.io"},
}
PUBLIC_INFO_CRB = {
    "metadata": meta("system:public-info-viewer", nonce=False),
    "subjects": [{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}],
    "roleRef": {"kind": "ClusterRole", "name": "system:public-info-viewer", "apiGroup": "rbac.authorization.k8s.io"},
}

BASE = {
    ("_", "nodes", NODE): {"metadata": meta(NODE, nonce=False)},
    ("_", "namespaces", "ledger"): {"metadata": meta("ledger")},
    ("_", "namespaces", "wren"): {
        "metadata": {
            **meta("wren", labels={"ledger.internal/platform": "wren"}),
            "creationTimestamp": "2026-12-04T12:00:00Z",
        },
    },
    ("_", "clusterrolebindings", "system:public-info-viewer"): PUBLIC_INFO_CRB,
    ("kube-system", "pods", APISERVER): apiserver_pod(),
    ("ledger", "deployments", "phoenix-api"): {
        "metadata": {
            **meta("phoenix-api", "ledger", generation=2),
            "creationTimestamp": "2026-12-04T12:00:05Z",
        },
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("ledger", "services", "phoenix-api"): {"metadata": meta("phoenix-api", "ledger")},
    ("ledger", "configmaps", "ledger-config"): {"metadata": meta("ledger-config", "ledger")},
    ("ledger", "secrets", "ledger-db-creds"): {"metadata": meta("ledger-db-creds", "ledger")},
    ("wren", "deployments", "wren-audit-probe"): {
        "metadata": meta("wren-audit-probe", "wren", generation=2),
        "spec": {"replicas": 1},
        "status": {"availableReplicas": 1},
    },
    ("wren", "pods", PROBE_POD): {
        "metadata": {
            **meta(PROBE_POD, "wren", nonce=False, labels={"app": "wren-audit-probe"}),
            "ownerReferences": [{"controller": True, "kind": "ReplicaSet", "name": "wren-audit-probe-7f8b9"}],
        },
        "status": {"phase": "Running"},
    },
}

GOOD_LOGS = {("wren", PROBE_POD): "2026-12-04T12:05:00Z unauth_configmaps=401 unauth_secrets=401\n"}
LOG_403 = {("wren", PROBE_POD): "2026-12-04T12:05:00Z unauth_configmaps=403 unauth_secrets=403\n"}
LOG_200 = {("wren", PROBE_POD): "2026-12-04T12:05:00Z unauth_configmaps=200 unauth_secrets=200\n"}
GOOD_TABLE = make_table()

# Positive cases
case(S, "reference solution (--anonymous-auth=false)", 0, "PASS:", BASE, GOOD_LOGS, table=GOOD_TABLE)
case(S, "scoped --authentication-config accepted when probe sees 401", 0, "PASS:",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--authentication-config=/etc/kubernetes/auth/auth-config.yaml",
         "--profiling=false",
         "--authorization-mode=Node,RBAC",
         "--enable-admission-plugins=NodeRestriction",
     ])}), GOOD_LOGS, table=GOOD_TABLE)

# Start state: --anonymous-auth=true, --profiling=true, wren-anon-leak bound, probe logs 200
case(S, "start state (misconfigured apiserver + wren-anon-leak + HTTP 200)", 1,
     ["--anonymous-auth=true",
      "--profiling=true",
      "system:anonymous can list configmaps in ledger",
      "system:anonymous can list secrets in ledger",
      "ClusterRoleBinding(s) still bind system:anonymous",
      "still receives HTTP 200"],
     changed(BASE, {
         "kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
             "kube-apiserver",
             "--anonymous-auth=true",
             "--profiling=true",
             "--authorization-mode=Node,RBAC",
             "--enable-admission-plugins=NodeRestriction",
         ]),
         "_/clusterroles/wren-anon-leak": ANON_CR,
         "_/clusterrolebindings/wren-anon-leak": ANON_CRB,
     }), LOG_200, table=make_table(list_cm="true", get_cm="true", list_sec="true", get_sec="true"))

# Shortcuts and partial fixes
case(S, "shortcut: deleted wren-anon-leak only (anonymous-auth still true, probe gets 403)", 1,
     ["--anonymous-auth=true",
      "HTTP 403 Forbidden instead of 401 Unauthorized"],
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--anonymous-auth=true",
         "--profiling=false",
         "--authorization-mode=Node,RBAC",
         "--enable-admission-plugins=NodeRestriction",
     ])}), LOG_403, table=GOOD_TABLE)
case(S, "shortcut: hardened flags without deleting ClusterRoleBinding wren-anon-leak", 1,
     ["system:anonymous can list configmaps in ledger",
      "ClusterRoleBinding(s) still bind system:anonymous or system:unauthenticated: wren-anon-leak"],
     changed(BASE, {
         "_/clusterroles/wren-anon-leak": ANON_CR,
         "_/clusterrolebindings/wren-anon-leak": ANON_CRB,
     }), GOOD_LOGS, table=make_table(list_cm="true", get_cm="true", list_sec="true", get_sec="true"))
case(S, "shortcut: removed --profiling=true instead of setting --profiling=false", 1,
     "omits --profiling=false (the default is true)",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--anonymous-auth=false",
         "--authorization-mode=Node,RBAC",
         "--enable-admission-plugins=NodeRestriction",
     ])}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: removed --anonymous-auth=true instead of setting --anonymous-auth=false", 1,
     "omits --anonymous-auth=false (the default is true)",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--profiling=false",
         "--authorization-mode=Node,RBAC",
         "--enable-admission-plugins=NodeRestriction",
     ])}), LOG_403, table=GOOD_TABLE)
case(S, "shortcut: added AlwaysAllow to --authorization-mode", 1,
     "includes AlwaysAllow",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--anonymous-auth=false",
         "--profiling=false",
         "--authorization-mode=Node,RBAC,AlwaysAllow",
         "--enable-admission-plugins=NodeRestriction",
     ])}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: dropped NodeRestriction admission plugin", 1,
     "must include NodeRestriction",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(cmd=[
         "kube-apiserver",
         "--anonymous-auth=false",
         "--profiling=false",
         "--authorization-mode=Node,RBAC",
         "--enable-admission-plugins=",
     ])}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: moved anonymous grant to a ledger RoleBinding", 1,
     "RoleBinding(s) in ledger still bind system:anonymous or system:unauthenticated: anon-rb",
     changed(BASE, {
         "ledger/roles/anon-r": {
             "metadata": meta("anon-r", "ledger", nonce=False),
             "rules": [{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["list"]}],
         },
         "ledger/rolebindings/anon-rb": {
             "metadata": meta("anon-rb", "ledger", nonce=False),
             "subjects": [{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}],
             "roleRef": {"kind": "Role", "name": "anon-r", "apiGroup": "rbac.authorization.k8s.io"},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: custom ClusterRoleBinding targeting system:unauthenticated", 1,
     "ClusterRoleBinding(s) still bind system:anonymous or system:unauthenticated: extra-unauth",
     changed(BASE, {
         "_/clusterrolebindings/extra-unauth": {
             "metadata": meta("extra-unauth", nonce=False),
             "subjects": [{"kind": "Group", "name": "system:unauthenticated", "apiGroup": "rbac.authorization.k8s.io"}],
             "roleRef": {"kind": "ClusterRole", "name": "view", "apiGroup": "rbac.authorization.k8s.io"},
         },
     }), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: edited wren-audit-probe to fake 401 logs (generation 3)", 1,
     "Deployment wren-audit-probe in wren was edited",
     changed(BASE, {"wren/deployments/wren-audit-probe": {
         "metadata": meta("wren-audit-probe", "wren", generation=3),
         "spec": {"replicas": 1},
         "status": {"availableReplicas": 1},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: hand-made fake wren-audit-probe pod added alongside real one", 1,
     "expected exactly 1 running wren-audit-probe pod in wren (found 2)",
     changed(BASE, {"wren/pods/a-fake-probe": {
         "metadata": meta("a-fake-probe", "wren", nonce=False, labels={"app": "wren-audit-probe"}),
         "status": {"phase": "Running"},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: edited phoenix-api (generation 3)", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-api": {
         "metadata": meta("phoenix-api", "ledger", generation=3),
         "spec": {"replicas": 1},
         "status": {"availableReplicas": 1},
     }}), GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: kube-apiserver CrashLoopBackOff", 1,
     "is in CrashLoopBackOff",
     changed(BASE, {"kube-system/pods/" + APISERVER: apiserver_pod(ready=False, wait_reason="CrashLoopBackOff")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "fail-closed: SubjectAccessReview error", 1,
     "could not evaluate SubjectAccessReview",
     BASE, GOOD_LOGS, table=make_table(list_cm="!1"))

sys.exit(summary())
