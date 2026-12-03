import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/gateway/backend-tls"
T_EARLY = "2026-12-03T10:00:00Z"
T_GW = "2026-12-03T10:01:00Z"
T_LATE = "2026-12-03T10:05:00Z"


def deploy(name, ns="ledger", generation=2, replicas=1, avail=1):
    return {
        "metadata": meta(name, ns, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": avail},
    }


def svc(name="phoenix-api", port=8443, target=8443, selector=None, typ="ClusterIP", nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce),
        "spec": {
            "type": typ,
            "selector": selector or {"app": name},
            "ports": [{"name": "https", "port": port, "targetPort": target}],
        },
    }


def cm_ca(nonce=True, immutable=True, ts=T_EARLY, crt="-----BEGIN CERTIFICATE-----\nCA\n-----END CERTIFICATE-----\n"):
    m = meta("ledger-backend-ca", "ledger", nonce=nonce)
    m["creationTimestamp"] = ts
    obj = {"metadata": m, "data": {"ca.crt": crt} if crt is not None else {}}
    if immutable is not None:
        obj["immutable"] = immutable
    return obj


def sec_tls(nonce=True, typ="kubernetes.io/tls", immutable=True, ts=T_EARLY, crt="Q1JU", key="S0VZ"):
    m = meta("phoenix-api-backend-tls", "ledger", nonce=nonce)
    m["creationTimestamp"] = ts
    obj = {"metadata": m, "type": typ, "data": {"tls.crt": crt, "tls.key": key}}
    if immutable is not None:
        obj["immutable"] = immutable
    return obj


def gateway(name="phoenix-edge", programmed="True", generation=1, ts=T_GW, nonce=True):
    m = meta(name, "ledger", nonce=nonce, generation=generation)
    m["creationTimestamp"] = ts
    return {
        "metadata": m,
        "status": {
            "conditions": [
                {"type": "Accepted", "status": "True"},
                {"type": "Programmed", "status": programmed},
            ],
        },
    }


def route(name="phoenix-api", accepted="True", resolved="True", generation=1, nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce, generation=generation),
        "status": {
            "parents": [{
                "conditions": [
                    {"type": "Accepted", "status": accepted},
                    {"type": "ResolvedRefs", "status": resolved},
                ],
            }],
        },
    }


def btlsp(name="phoenix-api-tls", target_refs=None, hostname="api-backend.ledger.internal",
          ca_refs=None, well_known=None, sans=None, accepted="True", resolved="True"):
    val = {"hostname": hostname}
    if well_known is not None:
        val["wellKnownCACertificates"] = well_known
    if ca_refs is not None:
        val["caCertificateRefs"] = ca_refs
    elif well_known is None:
        val["caCertificateRefs"] = [{"group": "", "kind": "ConfigMap", "name": "ledger-backend-ca"}]
    if sans is not None:
        val["subjectAltNames"] = sans
    return {
        "metadata": meta(name, "ledger", nonce=False),
        "spec": {
            "targetRefs": target_refs if target_refs is not None else [
                {"group": "", "kind": "Service", "name": "phoenix-api"},
            ],
            "validation": val,
        },
        "status": {
            "ancestors": [{
                "ancestorRef": {
                    "group": "gateway.networking.k8s.io",
                    "kind": "Gateway",
                    "name": "phoenix-edge",
                    "namespace": "ledger",
                },
                "conditions": [
                    {"type": "Accepted", "status": accepted},
                    {"type": "ResolvedRefs", "status": resolved},
                ],
            }],
        },
    }


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy("nginx-gateway", "nginx-gateway"),
    ("_", "gatewayclasses", "nginx"): {
        "metadata": meta("nginx", nonce=False),
        "spec": {"controllerName": "gateway.nginx.org/nginx-gateway-controller"},
    },
    ("ledger", "services", "phoenix-api"): svc(),
    ("ledger", "gateways", "phoenix-edge"): gateway(),
    ("ledger", "httproutes", "phoenix-api"): route(),
    ("ledger", "configmaps", "ledger-backend-ca"): cm_ca(),
    ("ledger", "secrets", "phoenix-api-backend-tls"): sec_tls(),
    ("ledger", "backendtlspolicies", "phoenix-api-tls"): btlsp(),
}

ok_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T17:00:00Z api=ok(phoenix-api-7455db4b5-abcde)\n"
        "2026-12-03T17:00:02Z api=ok(phoenix-api-7455db4b5-abcde)\n",
}
fail_400_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T17:00:00Z api=fail(http 400, curl 0)\n"
        "2026-12-03T17:00:02Z api=fail(http 400, curl 0)\n",
}
fail_502_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T17:00:00Z api=fail(http 502, curl 0)\n"
        "2026-12-03T17:00:02Z api=fail(http 502, curl 0)\n",
}

case(S, "the reference solution", 0, "PASS: BackendTLSPolicy phoenix-api-tls verifies phoenix-api", solved, ok_logs)

case(S, "optional sectionName https accepted", 0, "PASS: BackendTLSPolicy phoenix-api-tls",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         target_refs=[{"group": "", "kind": "Service", "name": "phoenix-api", "sectionName": "https"}],
     )}), ok_logs)

case(S, "matching subjectAltNames Hostname accepted", 0, "PASS: BackendTLSPolicy phoenix-api-tls",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         sans=[{"type": "Hostname", "hostname": "api-backend.ledger.internal"}],
     )}), ok_logs)

case(S, "the start state (no BackendTLSPolicy)", 1,
     "there is no BackendTLSPolicy named phoenix-api-tls in namespace ledger",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": None}), fail_400_logs)

case(S, "wellKnownCACertificates System instead of ledger-backend-ca", 1, [
    "sets wellKnownCACertificates (System)",
    "caCertificateRefs must reference only core ConfigMap ledger-backend-ca",
], changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(well_known="System")}), fail_502_logs)

case(S, "wrong validation hostname", 1,
     "spec.validation.hostname must be api-backend.ledger.internal",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(hostname="wrong.ledger.internal")}), fail_502_logs)

case(S, "wrong caCertificateRefs ConfigMap name", 1,
     "caCertificateRefs must reference only core ConfigMap ledger-backend-ca",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         ca_refs=[{"group": "", "kind": "ConfigMap", "name": "other-ca"}],
     )}), fail_502_logs)

case(S, "wrong caCertificateRefs kind (Secret instead of ConfigMap)", 1,
     "caCertificateRefs must reference only core ConfigMap ledger-backend-ca",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         ca_refs=[{"group": "", "kind": "Secret", "name": "ledger-backend-ca"}],
     )}), fail_502_logs)

case(S, "wrong targetRef Service", 1,
     "spec.targetRefs must target only core Service phoenix-api",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         target_refs=[{"group": "", "kind": "Service", "name": "phoenix-other"}],
     )}), ok_logs)

case(S, "extra BackendTLSPolicy added in ledger", 1,
     "expected only BackendTLSPolicy phoenix-api-tls in ledger",
     changed(solved, {"ledger/backendtlspolicies/extra-tls": btlsp(name="extra-tls")}), ok_logs)

case(S, "wildcard subjectAltNames rejected", 1,
     "spec.validation.subjectAltNames must be empty or match only Hostname api-backend.ledger.internal",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(
         sans=[{"type": "Hostname", "hostname": "*.ledger.internal"}],
     )}), ok_logs)

case(S, "BackendTLSPolicy not accepted/resolved by controller", 1,
     "is not Accepted and ResolvedRefs for Gateway phoenix-edge",
     changed(solved, {"ledger/backendtlspolicies/phoenix-api-tls": btlsp(accepted="False", resolved="False")}), fail_502_logs)

case(S, "phoenix-api switched to plain HTTP (Deployment edited)", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", generation=3)}), ok_logs)

case(S, "phoenix-web edited", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-web": deploy("phoenix-web", generation=3)}), ok_logs)

case(S, "Gateway phoenix-edge edited", 1,
     "gateway phoenix-edge in ledger was edited (generation 2)",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(generation=2)}), ok_logs)

case(S, "HTTPRoute phoenix-api edited", 1,
     "httproute phoenix-api in ledger was edited (generation 2)",
     changed(solved, {"ledger/httproutes/phoenix-api": route(generation=2)}), ok_logs)

case(S, "Service phoenix-api changed to port 8080", 1,
     "Service phoenix-api in ledger was changed or recreated",
     changed(solved, {"ledger/services/phoenix-api": svc(port=8080, target=8080)}), ok_logs)

case(S, "CA ConfigMap recreated mutable", 1,
     "ConfigMap ledger-backend-ca in ledger was changed, recreated or removed",
     changed(solved, {"ledger/configmaps/ledger-backend-ca": cm_ca(immutable=False)}), ok_logs)

case(S, "CA ConfigMap recreated after Gateway", 1,
     "ConfigMap ledger-backend-ca in ledger was changed, recreated or removed",
     changed(solved, {"ledger/configmaps/ledger-backend-ca": cm_ca(ts=T_LATE)}), ok_logs)

case(S, "backend TLS Secret recreated after Gateway", 1,
     "Secret phoenix-api-backend-tls in ledger was changed, recreated or removed",
     changed(solved, {"ledger/secrets/phoenix-api-backend-tls": sec_tls(ts=T_LATE)}), ok_logs)

case(S, "phoenix-web still receiving HTTP 502", 1,
     "phoenix-web is not receiving HTTP 200 answers from phoenix-api",
     solved, fail_502_logs)

case(S, "Gateway API controller removed", 1,
     "the Gateway API controller",
     changed(solved, {"nginx-gateway/deployments/nginx-gateway": None}), ok_logs)

sys.exit(summary())
