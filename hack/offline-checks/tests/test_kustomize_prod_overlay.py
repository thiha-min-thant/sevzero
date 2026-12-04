import copy
import os
import sys
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import REPO, case, changed, meta, summary

S = "k8s/workloads/kustomize-prod-overlay"
SCENARIO_DIR = os.path.join(REPO, "scenarios", S)
EXPECTED_CM = "prod-phoenix-settings-mhmfk4574k"

with open(os.path.join(SCENARIO_DIR, "manifests", "staged", "deployment.yaml")) as f:
    BASE_DEPLOY = yaml.safe_load(f)


def phoenix_web(generation=2, replicas=1, nonce=True):
    return {"metadata": meta("phoenix-web", "ledger", generation=generation, nonce=nonce),
            "spec": {"replicas": replicas}}


def base_cm(nonce=True, immutable=True):
    o = {"metadata": meta("phoenix-kustomize-base", "wren", nonce=nonce)}
    if immutable:
        o["immutable"] = True
    return o


def prod_cm(name=EXPECTED_CM, env_label="production", data=None):
    labels = {"environment": env_label} if env_label is not None else {}
    return {
        "metadata": meta(name, "ledger", nonce=False, labels=labels),
        "data": data if data is not None else {"LOG_LEVEL": "warn", "LEDGER_TIER": "production"},
    }


def prod_deploy(
    replicas=3,
    ready=3,
    dep_env="production",
    pod_env="production",
    mem="128Mi",
    image=None,
    args=None,
    command=None,
    env_from=EXPECTED_CM,
    env_from_prefix=None,
    env=None,
):
    obj = copy.deepcopy(BASE_DEPLOY)
    obj["metadata"] = meta("prod-phoenix-api", "ledger", nonce=False,
                           labels={"app": "phoenix-api", **({"environment": dep_env} if dep_env else {})})
    obj["spec"]["replicas"] = replicas
    pod_labels = {"app": "phoenix-api"}
    if pod_env:
        pod_labels["environment"] = pod_env
    obj["spec"]["template"]["metadata"]["labels"] = pod_labels
    c = obj["spec"]["template"]["spec"]["containers"][0]
    c["resources"]["limits"]["memory"] = mem
    if image is not None:
        c["image"] = image
    if args is not None:
        c["args"] = args
    if command is not None:
        c["command"] = command
    if env_from is not None:
        entry = {"configMapRef": {"name": env_from}}
        if env_from_prefix is not None:
            entry["prefix"] = env_from_prefix
        c["envFrom"] = [entry]
    if env is not None:
        c["env"] = env
    obj["status"] = {
        "replicas": replicas,
        "updatedReplicas": replicas,
        "readyReplicas": ready,
        "availableReplicas": ready,
    }
    return obj


def prod_svc(svc_type="ClusterIP", cluster_ip="10.96.10.20", port=8080, env_label="production"):
    labels = {"app": "phoenix-api"}
    if env_label:
        labels["environment"] = env_label
    return {
        "metadata": meta("prod-phoenix-api", "ledger", nonce=False, labels=labels),
        "spec": {
            "type": svc_type,
            "clusterIP": cluster_ip,
            "ports": [{"name": "http", "port": port, "targetPort": "http"}],
        },
    }


def eps(pod_names):
    return {
        "metadata": meta("prod-phoenix-api-abcde", "ledger", nonce=False,
                         labels={"kubernetes.io/service-name": "prod-phoenix-api"}),
        "endpoints": [{"conditions": {"ready": True}, "targetRef": {"name": p}} for p in pod_names],
    }


solved = {
    ("ledger", "deployments", "phoenix-web"): phoenix_web(),
    ("ledger", "pods", "phoenix-web-7b8c"): {
        "metadata": meta("phoenix-web-7b8c", "ledger", nonce=False, labels={"app": "phoenix-web"})
    },
    ("wren", "configmaps", "phoenix-kustomize-base"): base_cm(),
    ("ledger", "configmaps", EXPECTED_CM): prod_cm(),
    ("ledger", "deployments", "prod-phoenix-api"): prod_deploy(),
    ("ledger", "services", "prod-phoenix-api"): prod_svc(),
    ("ledger", "endpointslices", "prod-phoenix-api-abcde"): eps([
        "prod-phoenix-api-aaa-1", "prod-phoenix-api-aaa-2", "prod-phoenix-api-aaa-3",
    ]),
}

ok_log = {("ledger", "phoenix-web-7b8c"): (
    "2026-12-04T12:00:00Z HTTP 200 from prod-phoenix-api\n"
    "2026-12-04T12:00:02Z HTTP 200 from prod-phoenix-api\n"
    "2026-12-04T12:00:04Z HTTP 200 from prod-phoenix-api\n"
    "2026-12-04T12:00:06Z HTTP 200 from prod-phoenix-api\n"
    "2026-12-04T12:00:08Z HTTP 200 from prod-phoenix-api\n"
)}

fail_log = {("ledger", "phoenix-web-7b8c"): (
    "2026-12-04T12:00:00Z prod-phoenix-api unreachable (curl exit 6, HTTP 000)\n"
    "2026-12-04T12:00:02Z prod-phoenix-api unreachable (curl exit 6, HTTP 000)\n"
)}

case(S, "the reference solution (envFrom)", 0, "PASS: Kustomize production overlay deployed", solved, ok_log)

env_key_refs = [
    {"name": "LOG_LEVEL", "valueFrom": {"configMapKeyRef": {"name": EXPECTED_CM, "key": "LOG_LEVEL"}}},
    {"name": "LEDGER_TIER", "valueFrom": {"configMapKeyRef": {"name": EXPECTED_CM, "key": "LEDGER_TIER"}}},
]
case(S, "reference solution via configMapKeyRef", 0, "PASS: Kustomize production overlay deployed",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(env_from=None, env=env_key_refs)}), ok_log)

start = {
    ("ledger", "deployments", "phoenix-web"): phoenix_web(),
    ("ledger", "pods", "phoenix-web-7b8c"): {
        "metadata": meta("phoenix-web-7b8c", "ledger", nonce=False, labels={"app": "phoenix-web"})
    },
    ("wren", "configmaps", "phoenix-kustomize-base"): base_cm(),
}
case(S, "the start state", 1,
     ["Kustomize-generated ConfigMap " + EXPECTED_CM + " is missing",
      "Deployment prod-phoenix-api does not exist in namespace ledger",
      "Service prod-phoenix-api does not exist in namespace ledger"],
     start, fail_log)

case(S, "unhashed hand-written prod-phoenix-settings ConfigMap", 1,
     ["found unhashed ConfigMap prod-phoenix-settings",
      "does not wire Kustomize-generated ConfigMap " + EXPECTED_CM],
     changed(solved, {
         "ledger/configmaps/" + EXPECTED_CM: None,
         "ledger/configmaps/prod-phoenix-settings": prod_cm(name="prod-phoenix-settings"),
         "ledger/deployments/prod-phoenix-api": prod_deploy(env_from="prod-phoenix-settings"),
     }), ok_log)

case(S, "forged wrong hash suffix on ConfigMap", 1,
     ["does not match Kustomize's deterministic content hash",
      "does not wire Kustomize-generated ConfigMap " + EXPECTED_CM],
     changed(solved, {
         "ledger/configmaps/" + EXPECTED_CM: None,
         "ledger/configmaps/prod-phoenix-settings-1234567890": prod_cm(name="prod-phoenix-settings-1234567890"),
         "ledger/deployments/prod-phoenix-api": prod_deploy(env_from="prod-phoenix-settings-1234567890"),
     }), ok_log)

case(S, "hardcoded literal env vars instead of ConfigMap", 1,
     "hardcodes LOG_LEVEL or LEDGER_TIER as literal env values",
     changed(solved, {
         "ledger/deployments/prod-phoenix-api": prod_deploy(
             env_from=None,
             env=[{"name": "LOG_LEVEL", "value": "warn"}, {"name": "LEDGER_TIER", "value": "production"}],
         ),
     }), ok_log)

case(S, "unprefixed base Deployment left in ledger", 1,
     "unprefixed Deployment phoenix-api exists in ledger",
     changed(solved, {"ledger/deployments/phoenix-api": copy.deepcopy(BASE_DEPLOY)}), ok_log)

case(S, "pod template missing environment=production label", 1,
     "pod template label environment is 'unset'",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(pod_env=None)}), ok_log)

case(S, "memory limit left at base 64Mi", 1,
     "memory limit is '64Mi'; expected 128Mi",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(mem="64Mi")}), ok_log)

case(S, "replicas left at 1", 1,
     "asks for 1 replicas; expected 3",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(replicas=1, ready=1)}), ok_log)

case(S, "container image swapped", 1,
     "runs image 'busybox:1.36'; keep the base image",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(image="busybox:1.36")}), ok_log)

case(S, "container args changed", 1,
     "command/args changed from the staged base",
     changed(solved, {"ledger/deployments/prod-phoenix-api": prod_deploy(args=["netexec", "--http-port=9090"])}), ok_log)

case(S, "phoenix-web edited", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-web": phoenix_web(generation=3)}), ok_log)

case(S, "staged base ConfigMap tampered", 1,
     "ConfigMap phoenix-kustomize-base in wren is not the staged base",
     changed(solved, {"wren/configmaps/phoenix-kustomize-base": base_cm(nonce=False)}), ok_log)

case(S, "phoenix-web still unreachable", 1,
     "only 0 of phoenix-web's last five log lines show HTTP 200",
     solved, fail_log)

sys.exit(summary())
