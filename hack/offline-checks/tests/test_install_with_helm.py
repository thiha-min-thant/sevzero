import base64
import gzip
import json
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/workloads/install-with-helm"
RELEASE = "phoenix-release"
NS = "ledger"

HELM_LABELS = {"app.kubernetes.io/managed-by": "Helm"}
HELM_ANN = {
    "meta.helm.sh/release-name": RELEASE,
    "meta.helm.sh/release-namespace": NS,
}


def encode_release(payload):
    raw = gzip.compress(json.dumps(payload, separators=(",", ":")).encode())
    inner = base64.b64encode(raw)
    return base64.b64encode(inner).decode()


def helm_secret(
    name="sh.helm.release.v1.phoenix-release.v1",
    secret_type="helm.sh/release.v1",
    labels=None,
    release_data=None,
    include_legacy_job=False,
    status="deployed",
    rel_name=RELEASE,
    rel_ns=NS,
    chart_name="phoenix-api",
):
    if labels is None:
        labels = {"owner": "helm", "name": RELEASE, "status": status, "version": "1"}
    if release_data is None:
        manifest = "kind: Deployment\nname: phoenix-release-api\n"
        if include_legacy_job:
            manifest += "---\nkind: Job\nname: phoenix-release-legacy-migrate\n"
        release_data = encode_release({
            "name": rel_name,
            "namespace": rel_ns,
            "info": {"status": status},
            "chart": {"metadata": {"name": chart_name, "version": "1.0.0"}},
            "manifest": manifest,
        })
    return {
        "metadata": meta(name, NS, nonce=False, labels=labels),
        "type": secret_type,
        "data": {"release": release_data} if release_data is not None else {},
    }


def phoenix_web(generation=2, replicas=1, nonce=True):
    return {"metadata": meta("phoenix-web", NS, generation=generation, nonce=nonce),
            "spec": {"replicas": replicas}}


def chart_cm(nonce=True, immutable=True):
    o = {"metadata": meta("phoenix-helm-chart", "wren", nonce=nonce)}
    if immutable:
        o["immutable"] = True
    return o


def helm_meta(name, managed=True, extra_labels=None):
    labels = dict(extra_labels or {})
    ann = {}
    if managed:
        labels.update(HELM_LABELS)
        ann.update(HELM_ANN)
    return meta(name, NS, nonce=False, labels=labels, annotations=ann)


def api_deploy(
    replicas=2,
    ready=2,
    sa="phoenix-release-sa",
    image="registry.k8s.io/e2e-test-images/agnhost:2.57",
    args=None,
    command=None,
    env_from="phoenix-release-config",
    managed=True,
):
    c = {
        "name": "server",
        "image": image,
        "args": args if args is not None else ["netexec", "--http-port=8080"],
    }
    if command is not None:
        c["command"] = command
    if env_from is not None:
        c["envFrom"] = [{"configMapRef": {"name": env_from}}]
    return {
        "metadata": helm_meta("phoenix-release-api", managed=managed, extra_labels={"app": "phoenix-release-api"}),
        "spec": {
            "replicas": replicas,
            "template": {
                "metadata": {"labels": {"app": "phoenix-release-api"}},
                "spec": {"serviceAccountName": sa, "containers": [c]},
            },
        },
        "status": {
            "replicas": replicas,
            "updatedReplicas": replicas,
            "readyReplicas": ready,
            "availableReplicas": ready,
        },
    }


def api_svc(svc_type="ClusterIP", cluster_ip="10.96.20.30", port=8080, target_port="http", managed=True):
    return {
        "metadata": helm_meta("phoenix-release-api", managed=managed, extra_labels={"app": "phoenix-release-api"}),
        "spec": {
            "type": svc_type,
            "clusterIP": cluster_ip,
            "ports": [{"name": "http", "port": port, "targetPort": target_port}],
        },
    }


def api_cm(log_level="warn", managed=True):
    return {
        "metadata": helm_meta("phoenix-release-config", managed=managed),
        "data": {"LOG_LEVEL": log_level, "ENVIRONMENT": "staging"},
    }


def api_sa(managed=True):
    return {
        "metadata": helm_meta("phoenix-release-sa", managed=managed),
        "automountServiceAccountToken": False,
    }


def eps(pod_names):
    return {
        "metadata": meta("phoenix-release-api-abcde", NS, nonce=False,
                         labels={"kubernetes.io/service-name": "phoenix-release-api"}),
        "endpoints": [{"conditions": {"ready": True}, "targetRef": {"name": p}} for p in pod_names],
    }


solved = {
    ("ledger", "deployments", "phoenix-web"): phoenix_web(),
    ("ledger", "pods", "phoenix-web-7b8c"): {
        "metadata": meta("phoenix-web-7b8c", NS, nonce=False, labels={"app": "phoenix-web"})
    },
    ("wren", "configmaps", "phoenix-helm-chart"): chart_cm(),
    ("ledger", "secrets", "sh.helm.release.v1.phoenix-release.v1"): helm_secret(),
    ("ledger", "deployments", "phoenix-release-api"): api_deploy(),
    ("ledger", "services", "phoenix-release-api"): api_svc(),
    ("ledger", "configmaps", "phoenix-release-config"): api_cm(),
    ("ledger", "serviceaccounts", "phoenix-release-sa"): api_sa(),
    ("ledger", "endpointslices", "phoenix-release-api-abcde"): eps([
        "phoenix-release-api-aaa-1", "phoenix-release-api-aaa-2",
    ]),
}

ok_log = {("ledger", "phoenix-web-7b8c"): (
    "2026-12-04T12:00:00Z HTTP 200 from phoenix-release-api\n"
    "2026-12-04T12:00:02Z HTTP 200 from phoenix-release-api\n"
    "2026-12-04T12:00:04Z HTTP 200 from phoenix-release-api\n"
    "2026-12-04T12:00:06Z HTTP 200 from phoenix-release-api\n"
    "2026-12-04T12:00:08Z HTTP 200 from phoenix-release-api\n"
)}

fail_log = {("ledger", "phoenix-web-7b8c"): (
    "2026-12-04T12:00:00Z phoenix-release-api unreachable (curl exit 6, HTTP 000)\n"
    "2026-12-04T12:00:02Z phoenix-release-api unreachable (curl exit 6, HTTP 000)\n"
)}

case(S, "the reference solution", 0, "PASS: Helm release phoenix-release is deployed", solved, ok_log)

start = {
    ("ledger", "deployments", "phoenix-web"): phoenix_web(),
    ("ledger", "pods", "phoenix-web-7b8c"): {
        "metadata": meta("phoenix-web-7b8c", NS, nonce=False, labels={"app": "phoenix-web"})
    },
    ("wren", "configmaps", "phoenix-helm-chart"): chart_cm(),
}
case(S, "the start state", 1,
     ["no deployed Helm release Secret found in ledger for release phoenix-release",
      "Deployment phoenix-release-api does not exist in namespace ledger",
      "Service phoenix-release-api does not exist in namespace ledger",
      "ConfigMap phoenix-release-config does not exist in namespace ledger",
      "ServiceAccount phoenix-release-sa does not exist in namespace ledger"],
     start, fail_log)

case(S, "helm template piped to kubectl apply (no release Secret or Helm annotations)", 1,
     ["no deployed Helm release Secret found in ledger",
      "deployment/phoenix-release-api in ledger is missing genuine Helm release ownership metadata",
      "service/phoenix-release-api in ledger is missing genuine Helm release ownership metadata",
      "configmap/phoenix-release-config in ledger is missing genuine Helm release ownership metadata",
      "serviceaccount/phoenix-release-sa in ledger is missing genuine Helm release ownership metadata"],
     changed(solved, {
         "ledger/secrets/sh.helm.release.v1.phoenix-release.v1": None,
         "ledger/deployments/phoenix-release-api": api_deploy(managed=False),
         "ledger/services/phoenix-release-api": api_svc(managed=False),
         "ledger/configmaps/phoenix-release-config": api_cm(managed=False),
         "ledger/serviceaccounts/phoenix-release-sa": api_sa(managed=False),
     }), ok_log)

case(S, "forged fake Helm release Secret with non-gzip data", 1,
     "does not hold valid gzip-encoded Helm release data",
     changed(solved, {
         "ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helm_secret(release_data="ZmFrZQ=="),
     }), ok_log)

case(S, "forged Helm release Secret with wrong Secret type", 1,
     "has type 'Opaque'; expected helm.sh/release.v1",
     changed(solved, {
         "ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helm_secret(secret_type="Opaque"),
     }), ok_log)

case(S, "legacyHook left enabled (Job exists in ledger)", 1,
     ["found Job(s) in ledger",
      "rendered with legacyHook.enabled=true"],
     changed(solved, {
         "ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helm_secret(include_legacy_job=True),
         "ledger/jobs/phoenix-release-legacy-migrate": {
             "metadata": helm_meta("phoenix-release-legacy-migrate"),
         },
     }), ok_log)

case(S, "legacyHook left enabled and Job manually deleted", 1,
     "rendered with legacyHook.enabled=true",
     changed(solved, {
         "ledger/secrets/sh.helm.release.v1.phoenix-release.v1": helm_secret(include_legacy_job=True),
     }), ok_log)

case(S, "replicaCount left at default 1", 1,
     "asks for 1 replicas; expected 2",
     changed(solved, {
         "ledger/deployments/phoenix-release-api": api_deploy(replicas=1, ready=1),
         "ledger/endpointslices/phoenix-release-api-abcde": eps(["phoenix-release-api-aaa-1"]),
     }), ok_log)

case(S, "service.port left at default 80", 1,
     "port is '80'; expected 8080",
     changed(solved, {"ledger/services/phoenix-release-api": api_svc(port=80)}), ok_log)

case(S, "config.logLevel left at default info", 1,
     "has LOG_LEVEL='info'; expected warn",
     changed(solved, {"ledger/configmaps/phoenix-release-config": api_cm(log_level="info")}), ok_log)

case(S, "serviceAccount left at default", 1,
     ["uses ServiceAccount 'default'; expected phoenix-release-sa",
      "ServiceAccount phoenix-release-sa does not exist in namespace ledger"],
     changed(solved, {
         "ledger/deployments/phoenix-release-api": api_deploy(sa="default"),
         "ledger/serviceaccounts/phoenix-release-sa": None,
     }), ok_log)

case(S, "phoenix-web edited", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-web": phoenix_web(generation=3)}), ok_log)

case(S, "staged chart ConfigMap tampered", 1,
     "ConfigMap phoenix-helm-chart in wren is not the staged chart",
     changed(solved, {"wren/configmaps/phoenix-helm-chart": chart_cm(nonce=False)}), ok_log)

case(S, "phoenix-web still unreachable", 1,
     "only 0 of phoenix-web's last five log lines show HTTP 200",
     solved, fail_log)

sys.exit(summary())
