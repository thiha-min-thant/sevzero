import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/gateway/expired-certificate"
OLD_CRT, OLD_KEY = "RVhQSVJFRA==", "T0xES0VZ"
NEW_CRT, NEW_KEY = "UkVORVdFRA==", "TkVXS0VZ"
T_EARLY = "2026-12-03T10:00:00Z"
T_GW = "2026-12-03T10:01:00Z"
T_LATE = "2026-12-03T10:05:00Z"


def deploy(name, ns="ledger", generation=2, replicas=1):
    return {"metadata": meta(name, ns, generation=generation), "spec": {"replicas": replicas},
            "status": {"availableReplicas": replicas}}


def svc(name="phoenix-api", port=8080, selector=None, typ="ClusterIP"):
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"type": typ, "selector": selector or {"app": name}, "ports": [{"port": port}]}}


def cm_ca(nonce=True, immutable=True, ts=T_EARLY):
    m = meta("ledger-edge-ca", "ledger", nonce=nonce)
    m["creationTimestamp"] = ts
    obj = {"metadata": m, "data": {"ca.pem": "Q0E="}}
    if immutable is not None:
        obj["immutable"] = immutable
    return obj


def tls_next(nonce=True, typ="kubernetes.io/tls", immutable=True, ts=T_EARLY, crt=NEW_CRT, key=NEW_KEY):
    m = meta("api-ledger-internal-tls-next", "ledger", nonce=nonce)
    m["creationTimestamp"] = ts
    obj = {"metadata": m, "type": typ, "data": {"tls.crt": crt, "tls.key": key}}
    if immutable is not None:
        obj["immutable"] = immutable
    return obj


def tls_cur(typ="kubernetes.io/tls", crt=NEW_CRT, key=NEW_KEY):
    return {"metadata": meta("api-ledger-internal-tls", "ledger", nonce=False),
            "type": typ, "data": {"tls.crt": crt, "tls.key": key}}


def gateway(resolved="True", programmed="True", generation=1, ts=T_GW):
    m = meta("phoenix-edge", "ledger", generation=generation)
    m["creationTimestamp"] = ts
    return {"metadata": m,
            "status": {"conditions": [{"type": "Accepted", "status": "True"},
                                      {"type": "Programmed", "status": programmed}],
                       "listeners": [
                           {"name": "http", "conditions": [{"type": "ResolvedRefs", "status": "True"}]},
                           {"name": "https", "conditions": [
                               {"type": "ResolvedRefs", "status": resolved},
                               {"type": "Programmed", "status": programmed}]}]}}


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy("nginx-gateway", "nginx-gateway"),
    ("_", "gatewayclasses", "nginx"): {"metadata": meta("nginx", nonce=False),
                                       "spec": {"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
    ("ledger", "services", "phoenix-api"): svc(),
    ("ledger", "gateways", "phoenix-edge"): gateway(),
    ("ledger", "httproutes", "phoenix-api"): {"metadata": meta("phoenix-api", "ledger", generation=1)},
    ("ledger", "configmaps", "ledger-edge-ca"): cm_ca(),
    ("ledger", "secrets", "api-ledger-internal-tls-next"): tls_next(),
    ("ledger", "secrets", "api-ledger-internal-tls"): tls_cur(),
}
ok_log = {("ledger", "deploy/phoenix-web"): "2026 https=ok(phoenix-api-5d9c7-x2x) http=ok\n"}
bad_log = {("ledger", "deploy/phoenix-web"): "2026 https=fail(http 000, curl 60) http=ok\n"}

case(S, "the reference solution", 0, "PASS: api-ledger-internal-tls holds the renewed certificate", solved, ok_log)

case(S, "the start state (expired certificate still in place)", 1,
     "does not hold the renewed certificate and key from api-ledger-internal-tls-next",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls": tls_cur(crt=OLD_CRT, key=OLD_KEY)}), bad_log)

case(S, "active Secret missing", 1, "Secret api-ledger-internal-tls is missing",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls": None}), bad_log)

case(S, "active Secret recreated as Opaque instead of kubernetes.io/tls", 1,
     "has type Opaque; it must be kubernetes.io/tls",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls": tls_cur(typ="Opaque")}), ok_log)

case(S, "active Secret updated cert only, forgot matching key", 1,
     "does not hold the renewed certificate and key",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls": tls_cur(crt=NEW_CRT, key=OLD_KEY)}), bad_log)

case(S, "Gateway edited to point at -next instead of rotating active Secret", 1,
     "gateway phoenix-edge in ledger was edited (generation 2)",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(generation=2)}), ok_log)

case(S, "CA ConfigMap recreated after Gateway with self-signed CA (even with nonce copied)", 1,
     "ConfigMap ledger-edge-ca was changed, recreated or removed",
     changed(solved, {"ledger/configmaps/ledger-edge-ca": cm_ca(ts=T_LATE)}), ok_log)

case(S, "CA ConfigMap recreated mutable", 1,
     "ConfigMap ledger-edge-ca was changed, recreated or removed",
     changed(solved, {"ledger/configmaps/ledger-edge-ca": cm_ca(immutable=False)}), ok_log)

case(S, "staged renewal Secret deleted", 1,
     "Secret api-ledger-internal-tls-next is not the PKI team's staged renewal",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls-next": None}), ok_log)

case(S, "staged renewal Secret recreated later", 1,
     "Secret api-ledger-internal-tls-next is not the PKI team's staged renewal",
     changed(solved, {"ledger/secrets/api-ledger-internal-tls-next": tls_next(ts=T_LATE)}), ok_log)

case(S, "phoenix-web edited (e.g. curl -k)", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-web": deploy("phoenix-web", generation=3)}), ok_log)

case(S, "HTTPRoute edited", 1, "httproute phoenix-api in ledger was edited",
     changed(solved, {"ledger/httproutes/phoenix-api": {"metadata": meta("phoenix-api", "ledger", generation=2)}}), ok_log)

case(S, "Gateway https listener not resolved", 1,
     "Gateway phoenix-edge is not Programmed with its https listener resolved",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(resolved="False", programmed="False")}), bad_log)

case(S, "Secret updated but caller still fails HTTPS", 1,
     "phoenix-web must be answered by phoenix-api on https",
     solved, bad_log)

case(S, "controller removed", 1, "the Gateway API controller",
     changed(solved, {"nginx-gateway/deployments/nginx-gateway": None}), ok_log)

sys.exit(summary())
