import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/workloads/build-and-push-image"
IMG = "localhost:30500/phoenix-banner:1.4.0"
IMG_DIGEST = "localhost:30500/phoenix-banner:1.4.0@sha256:71b260bf3c03675e83b30ecf19ff3f5571d335a4759c6f77a5fa6223a6bd4f1a"
CFG_DIGEST = "sha256:9561c60fd3e2337c351e2a029e67d7d16f58ad75031b9a2c2b00f6b7ae24f365"
CHILD_DIGEST = "sha256:1111111111111111111111111111111111111111111111111111111111111111"

TAGS_OK = '{"name":"phoenix-banner","tags":["1.4.0"]}'
MANIFEST_OK = (
    '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",'
    f'"config":{{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"{CFG_DIGEST}"}}}}'
)
INDEX_OK = (
    '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json",'
    f'"manifests":[{{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"{CHILD_DIGEST}"}}]}}'
)
CFG_OK = (
    '{"config":{"Entrypoint":["/usr/local/bin/banner.sh"],'
    '"Env":["PATH=/usr/bin:/bin","LEDGER_SERVICE=phoenix-banner"],'
    '"Labels":{"org.opencontainers.image.version":"1.4.0"},'
    '"User":"10001"}}'
)


def make_table(tags=TAGS_OK, manifest=MANIFEST_OK, cfg=CFG_OK, uid="10001", child_manifest=None):
    lines = [
        f"exec phoenix-web-1*tags/list*\t{tags}",
        f"exec phoenix-web-1*manifests/1.4.0*\t{manifest}",
        f"exec phoenix-web-1*blobs/{CFG_DIGEST}*\t{cfg}",
        f"exec phoenix-banner-1*/proc/1/status*\tUid:    {uid} {uid} {uid} {uid}",
    ]
    if child_manifest is not None:
        lines.append(f"exec phoenix-web-1*manifests/{CHILD_DIGEST}*\t{child_manifest}")
    return "\n".join(lines) + "\n"


def deploy_collateral(name, ns, generation=2, replicas=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {
            "replicas": replicas,
            "updatedReplicas": replicas,
            "readyReplicas": replicas,
            "availableReplicas": replicas,
        },
    }


def deploy_banner(
    image=IMG,
    replicas=1,
    cmd=None,
    args=None,
    c_nonroot=True,
    pod_nonroot=None,
    ape=False,
    drop=None,
    ready=1,
):
    if drop is None:
        drop = ["ALL"]
    sc = {}
    if c_nonroot is not None:
        sc["runAsNonRoot"] = c_nonroot
    if ape is not None:
        sc["allowPrivilegeEscalation"] = ape
    if drop:
        sc["capabilities"] = {"drop": drop}
    c = {"name": "banner", "image": image, "securityContext": sc}
    if cmd is not None:
        c["command"] = cmd
    if args is not None:
        c["args"] = args
    pod_spec = {"containers": [c]}
    if pod_nonroot is not None:
        pod_spec["securityContext"] = {"runAsNonRoot": pod_nonroot}
    return {
        "metadata": meta("phoenix-banner", "ledger", nonce=False, generation=1),
        "spec": {
            "replicas": replicas,
            "template": {
                "metadata": {"labels": {"app": "phoenix-banner"}},
                "spec": pod_spec,
            },
        },
        "status": {
            "replicas": replicas,
            "updatedReplicas": replicas,
            "readyReplicas": ready,
            "availableReplicas": ready,
        },
    }


def pod(name, ns, app):
    return {
        "metadata": meta(name, ns, nonce=False, labels={"app": app}),
        "status": {"phase": "Running"},
    }


def svc_registry(nonce=True, stype="NodePort", port=5000, node_port=30500):
    return {
        "metadata": meta("wren-registry", "wren", nonce=nonce),
        "spec": {
            "type": stype,
            "ports": [{"port": port, "nodePort": node_port}],
        },
    }


def svc_banner(stype="ClusterIP", cluster_ip="10.96.10.20", port=8080):
    return {
        "metadata": meta("phoenix-banner", "ledger", nonce=False),
        "spec": {
            "type": stype,
            "clusterIP": cluster_ip,
            "ports": [{"port": port, "targetPort": 8080}],
        },
    }


def ep_slice(targets):
    return {
        "metadata": meta(
            "phoenix-banner-abcde",
            "ledger",
            nonce=False,
            labels={"kubernetes.io/service-name": "phoenix-banner"},
        ),
        "endpoints": [
            {"conditions": {"ready": True}, "targetRef": {"name": t}}
            for t in targets
        ],
    }


def cm_context(nonce=True, immutable=True):
    return {
        "metadata": meta("phoenix-build-context", "wren", nonce=nonce),
        "immutable": immutable,
        "data": {"Dockerfile": "FROM quay.io/curl/curl:8.22.0\n", "banner.sh": "#!/bin/sh\n"},
    }


LOGS_OK = {
    ("ledger", "phoenix-web-1"): "\n".join(
        ["HTTP 200 from phoenix-banner: phoenix-banner 1.4.0"] * 5
    ) + "\n",
}

LOGS_UNREACH = {
    ("ledger", "phoenix-web-1"): "\n".join(
        ["unreachable phoenix-banner (HTTP 000)"] * 5
    ) + "\n",
}

solved = {
    ("wren", "deployments", "wren-registry"): deploy_collateral("wren-registry", "wren"),
    ("wren", "services", "wren-registry"): svc_registry(),
    ("wren", "configmaps", "phoenix-build-context"): cm_context(),
    ("ledger", "deployments", "phoenix-web"): deploy_collateral("phoenix-web", "ledger"),
    ("ledger", "pods", "phoenix-web-1"): pod("phoenix-web-1", "ledger", "phoenix-web"),
    ("ledger", "deployments", "phoenix-banner"): deploy_banner(),
    ("ledger", "pods", "phoenix-banner-1"): pod("phoenix-banner-1", "ledger", "phoenix-banner"),
    ("ledger", "services", "phoenix-banner"): svc_banner(),
    ("ledger", "endpointslices", "phoenix-banner-abcde"): ep_slice(["phoenix-banner-1"]),
}

case(S, "reference solution", 0, "PASS: phoenix-banner:1.4.0", solved, LOGS_OK, make_table())

case(S, "digest-pinned image and pod-level runAsNonRoot", 0, "PASS:",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(
             image=IMG_DIGEST, c_nonroot=None, pod_nonroot=True
         ),
     }), LOGS_OK, make_table())

case(S, "OCI image index manifest", 0, "PASS:",
     solved, LOGS_OK, make_table(manifest=INDEX_OK, child_manifest=MANIFEST_OK))

case(S, "start state (nothing built or deployed)", 1,
     "Deployment phoenix-banner does not exist",
     changed(solved, {
         "ledger/deployments/phoenix-banner": None,
         "ledger/pods/phoenix-banner-1": None,
         "ledger/services/phoenix-banner": None,
         "ledger/endpointslices/phoenix-banner-abcde": None,
     }), LOGS_UNREACH, make_table(tags='{"errors":[{"code":"NAME_UNKNOWN"}]}'))

case(S, "image tag 1.4.0 missing in registry", 1,
     "image phoenix-banner:1.4.0 was not found in wren-registry",
     solved, LOGS_OK, make_table(tags='{"name":"phoenix-banner","tags":["1.0.0"]}'))

case(S, "image config runs as root (missing USER 10001)", 1,
     "does not set USER 10001",
     solved, LOGS_OK, make_table(cfg=CFG_OK.replace('"User":"10001"', '"User":"0"')))

case(S, "image config missing ENV LEDGER_SERVICE=phoenix-banner", 1,
     "does not set ENV LEDGER_SERVICE=phoenix-banner",
     solved, LOGS_OK, make_table(cfg=CFG_OK.replace("LEDGER_SERVICE=phoenix-banner", "FOO=bar")))

case(S, "image config missing LABEL org.opencontainers.image.version=1.4.0", 1,
     "does not set LABEL org.opencontainers.image.version=1.4.0",
     solved, LOGS_OK, make_table(cfg=CFG_OK.replace('"1.4.0"', '"0.1.0"')))

case(S, "image config missing ENTRYPOINT or CMD", 1,
     "does not define an ENTRYPOINT or CMD",
     solved, LOGS_OK, make_table(cfg=CFG_OK.replace('"Entrypoint":["/usr/local/bin/banner.sh"],', "")))

case(S, "Deployment uses base curl image instead of registry image", 1,
     "expected localhost:30500/phoenix-banner:1.4.0",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(image="quay.io/curl/curl:8.22.0"),
     }), LOGS_OK, make_table())

case(S, "Deployment overrides container command", 1,
     "overrides container command/args",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(cmd=["sh", "-c", "sleep 300"]),
     }), LOGS_OK, make_table())

case(S, "Deployment overrides container args", 1,
     "overrides container command/args",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(args=["--port=8080"]),
     }), LOGS_OK, make_table())

case(S, "Deployment omits runAsNonRoot", 1,
     "does not set securityContext.runAsNonRoot: true",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(c_nonroot=None, pod_nonroot=None),
     }), LOGS_OK, make_table())

case(S, "Deployment omits allowPrivilegeEscalation: false", 1,
     "does not set securityContext.allowPrivilegeEscalation: false",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(ape=None),
     }), LOGS_OK, make_table())

case(S, "Deployment omits capabilities.drop ALL", 1,
     "does not drop ALL capabilities",
     changed(solved, {
         "ledger/deployments/phoenix-banner": deploy_banner(drop=["NET_RAW"]),
     }), LOGS_OK, make_table())

case(S, "live pod running as UID 0 instead of 10001", 1,
     "runs as UID '0'; expected 10001",
     solved, LOGS_OK, make_table(uid="0"))

case(S, "Service phoenix-banner wrong port", 1,
     "Service phoenix-banner ports are '80'; expected 8080",
     changed(solved, {
         "ledger/services/phoenix-banner": svc_banner(port=80),
     }), LOGS_OK, make_table())

case(S, "phoenix-web logs do not show HTTP 200", 1,
     "last five log lines show HTTP 200",
     solved, LOGS_UNREACH, make_table())

case(S, "collateral ConfigMap phoenix-build-context recreated", 1,
     "ConfigMap phoenix-build-context in wren is not the staged context",
     changed(solved, {
         "wren/configmaps/phoenix-build-context": cm_context(nonce=False),
     }), LOGS_OK, make_table())

case(S, "collateral Deployment phoenix-web edited", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {
         "ledger/deployments/phoenix-web": deploy_collateral("phoenix-web", "ledger", generation=3),
     }), LOGS_OK, make_table())

case(S, "collateral Deployment wren-registry edited", 1,
     "Deployment wren-registry in wren was edited",
     changed(solved, {
         "wren/deployments/wren-registry": deploy_collateral("wren-registry", "wren", generation=3),
     }), LOGS_OK, make_table())

sys.exit(summary())
