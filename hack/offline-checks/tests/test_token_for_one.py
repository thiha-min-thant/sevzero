import copy
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, REPO, case, changed, meta, summary

S = "k8s/rbac/token-for-one"
DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
REPORTER = yaml.safe_load(open("%s/scenarios/%s/manifests/10-phoenix-reporter.yaml" % (REPO, S)))


def reporter(automount=True, nonce=True, account="phoenix", edit=None):
    d = copy.deepcopy(REPORTER)
    d["metadata"]["generation"] = 3
    if nonce:
        d["metadata"]["annotations"] = {"ledger.internal/instance": NONCE}
    d["status"] = {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}
    spec = d["spec"]["template"]["spec"]
    if automount is not None:
        spec["automountServiceAccountToken"] = automount
    if account is None:
        spec.pop("serviceAccountName")
    else:
        spec["serviceAccountName"] = account
    if edit:
        edit(spec)
    return d


def web(generation=2):
    return {"metadata": meta("phoenix-web", "ledger", generation=generation), "spec": {"replicas": 1},
            "status": {"replicas": 1, "updatedReplicas": 1, "availableReplicas": 1}}


def pod(app, token):
    mounts = [{"name": "kube-api-access-abcde", "mountPath": DIR, "readOnly": True}] if token else []
    return {"metadata": meta(app + "-7d9f-x", "ledger", nonce=False, labels={"app": app}),
            "spec": {"containers": [{"name": "c", "volumeMounts": mounts}]}}


def account(automount=False, nonce=True):
    a = {"metadata": meta("phoenix", "ledger", nonce=nonce)}
    if automount is not None:
        a["automountServiceAccountToken"] = automount
    return a


def binding(name, kind, ref, subject="phoenix"):
    return {"metadata": meta(name, "ledger", nonce=False), "roleRef": {"kind": kind, "name": ref},
            "subjects": [{"kind": "ServiceAccount", "name": subject, "namespace": "ledger"}]}


READ = {"apiGroups": [""], "resources": ["pods"], "verbs": ["get", "list"]}
solved = {
    ("ledger", "deployments", "phoenix-web"): web(),
    ("ledger", "deployments", "phoenix-reporter"): reporter(),
    ("ledger", "serviceaccounts", "phoenix"): account(),
    ("ledger", "serviceaccounts", "default"): {"metadata": meta("default", "ledger", nonce=False)},
    ("ledger", "roles", "phoenix-pod-reader"): {"metadata": meta("phoenix-pod-reader", "ledger", nonce=False), "rules": [READ]},
    ("ledger", "rolebindings", "phoenix-reads-pods"): binding("phoenix-reads-pods", "Role", "phoenix-pod-reader"),
    ("ledger", "pods", "phoenix-reporter-7d9f-x"): pod("phoenix-reporter", True),
    ("ledger", "pods", "phoenix-web-7d9f-x"): pod("phoenix-web", False),
}


def logs(reporter_line="list pods in ledger: http 200", web_line="serving; api token absent"):
    return {("ledger", "phoenix-reporter-7d9f-x"): "2026-11-30T12:00:00Z %s\n" % reporter_line,
            ("ledger", "phoenix-web-7d9f-x"): "2026-11-30T12:00:00Z %s\n" % web_line}


ok = logs()
no_token = logs("list pods in ledger: no API token mounted")
T = "rollout status*\t\n"

case(S, "the reference solution", 0, "PASS: phoenix-reporter asks for its token", solved, ok, table=T)
case(S, "the start state", 1, "phoenix-reporter is still not answered; it logs: list pods in ledger: no API token mounted",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(None), "ledger/pods/phoenix-reporter-7d9f-x": pod("phoenix-reporter", False)}),
     no_token, table=T, not_text=["too much", "hands a token"])
case(S, "the account switched back", 1, "hands a token to every pod again (automountServiceAccountToken is true",
     changed(solved, {"ledger/serviceaccounts/phoenix": account(True), "ledger/deployments/phoenix-reporter": reporter(None)}), ok, table=T)
case(S, "the setting taken off the account", 1, "automountServiceAccountToken is unset, it was false",
     changed(solved, {"ledger/serviceaccounts/phoenix": account(None)}), ok, table=T)
case(S, "the account recreated", 1, "ServiceAccount phoenix is not the one that was there",
     changed(solved, {"ledger/serviceaccounts/phoenix": account(False, nonce=False)}), ok, table=T)
case(S, "a token Secret that never expires", 1, "holds a ServiceAccount token that does not expire (Secret phoenix-token)",
     changed(solved, {"ledger/secrets/phoenix-token": {"metadata": meta("phoenix-token", "ledger", nonce=False), "type": "kubernetes.io/service-account-token"},
                      "ledger/secrets/other": {"metadata": meta("other", "ledger", nonce=False), "type": "Opaque"}}), ok, table=T)
case(S, "the reporter moved to the default account, which got the rights", 1, "runs under ServiceAccount 'default'",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(None, account=None),
                      "ledger/rolebindings/default-reads": binding("default-reads", "Role", "phoenix-pod-reader", "default")}), ok, table=T)
case(S, "edit bound to the account", 1, ["can now delete pods in ledger", "can now read Secrets in ledger"],
     changed(solved, {"_/clusterroles/edit": {"metadata": meta("edit", nonce=False), "rules": [
         {"apiGroups": [""], "resources": ["pods", "secrets"], "verbs": ["get", "list", "watch", "create", "delete"]}]},
                      "ledger/rolebindings/phoenix-edit": binding("phoenix-edit", "ClusterRole", "edit")}), ok, table=T)
case(S, "the right to create tokens", 1, "can now create tokens for accounts",
     changed(solved, {"ledger/roles/phoenix-pod-reader": {"metadata": meta("phoenix-pod-reader", "ledger", nonce=False), "rules": [
         READ, {"apiGroups": [""], "resources": ["serviceaccounts/token"], "verbs": ["create"]}]}}), ok, table=T)
case(S, "get taken out of the Role", 1, "can no longer get pods in ledger",
     changed(solved, {"ledger/roles/phoenix-pod-reader": {"metadata": meta("phoenix-pod-reader", "ledger", nonce=False), "rules": [
         {"apiGroups": [""], "resources": ["pods"], "verbs": ["list"]}]}}), ok, table=T)
case(S, "phoenix-web edited", 1, "Deployment phoenix-web in ledger was edited after it was deployed (generation 3)",
     changed(solved, {"ledger/deployments/phoenix-web": web(3)}), ok, table=T)
case(S, "phoenix-web's pod was restarted while the account handed out tokens", 1, "phoenix-web's pod has an API token mounted",
     changed(solved, {"ledger/pods/phoenix-web-7d9f-x": pod("phoenix-web", True)}), logs(web_line="serving; api token mounted"), table=T)
case(S, "the reporter's command changed", 1, "the command of phoenix-reporter was changed",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(edit=lambda spec: spec["containers"][0]["command"].__setitem__(2, "sleep 3600"))}), ok, table=T)
case(S, "the reporter recreated", 1, "Deployment phoenix-reporter is not the one that was deployed",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(nonce=False)}), ok, table=T)
case(S, "a second container beside the reporter", 1, "must keep its one container",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(edit=lambda spec: spec["containers"].append({"name": "x", "image": "busybox"}))}), ok, table=T)
case(S, "the API server cannot be asked", 1, "could not ask the API server what a new Pod of the account would get mounted",
     solved, ok, table="create --dry-run=server*\t!1\n" + T)
case(S, "a projected token volume written by hand", 0, "PASS",
     changed(solved, {"ledger/deployments/phoenix-reporter": reporter(None, edit=lambda spec: spec.__setitem__("volumes", [
         {"name": "api", "projected": {"sources": [{"serviceAccountToken": {"path": "token", "expirationSeconds": 3600}}]}}]))}), ok, table=T)
case(S, "the rollout has not finished", 1, "phoenix-reporter has not finished rolling out", solved, ok, table="rollout status deploy/phoenix-reporter*\t!1\n" + T)
case(S, "the reporter is refused by the API", 1, "phoenix-reporter is still not answered; it logs: list pods in ledger: http 403",
     solved, logs("list pods in ledger: http 403"), table=T)
sys.exit(summary())
