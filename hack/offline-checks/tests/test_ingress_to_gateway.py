import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/gateway/ingress-to-gateway"


def deploy(name, ns="ledger", generation=2, replicas=1):
    return {"metadata": meta(name, ns, generation=generation), "spec": {"replicas": replicas},
            "status": {"availableReplicas": replicas}}


def svc(name, port=8080, typ="ClusterIP"):
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"type": typ, "selector": {"app": name}, "ports": [{"port": port}]}}


def tls_secret(name="app-ledger-internal-tls", nonce=True, typ="kubernetes.io/tls"):
    return {"metadata": meta(name, "ledger", nonce=nonce), "type": typ}


def legacy_ingress(nonce=True, generation=1):
    return {"metadata": meta("phoenix-legacy", "ledger", nonce=nonce, generation=generation)}


def gateway(name="phoenix-edge", cls="nginx", listeners=None, programmed="True"):
    if listeners is None:
        listeners = [{"name": "https", "port": 443, "protocol": "HTTPS",
                      "hostname": "app.ledger.internal",
                      "tls": {"mode": "Terminate",
                              "certificateRefs": [{"kind": "Secret", "name": "app-ledger-internal-tls"}]}}]
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"gatewayClassName": cls, "listeners": listeners},
            "status": {"conditions": [{"type": "Accepted", "status": "True"},
                                      {"type": "Programmed", "status": programmed}]}}


def route(name="phoenix-app", parents=None, hosts=None, accepted="True", resolved="True"):
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"parentRefs": [{"name": p} for p in (parents if parents is not None else ["phoenix-edge"])],
                     "hostnames": hosts if hosts is not None else ["app.ledger.internal"]},
            "status": {"parents": [{"conditions": [{"type": "Accepted", "status": accepted},
                                                   {"type": "ResolvedRefs", "status": resolved}]}]}}


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-archive"): deploy("phoenix-archive"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy("nginx-gateway", "nginx-gateway"),
    ("_", "gatewayclasses", "nginx"): {"metadata": meta("nginx", nonce=False),
                                       "spec": {"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
    ("ledger", "services", "phoenix-api"): svc("phoenix-api"),
    ("ledger", "services", "phoenix-archive"): svc("phoenix-archive"),
    ("ledger", "secrets", "app-ledger-internal-tls"): tls_secret(),
    ("ledger", "ingresses", "phoenix-legacy"): legacy_ingress(),
    ("ledger", "gateways", "phoenix-edge"): gateway(),
    ("ledger", "httproutes", "phoenix-app"): route(),
}

ok_404 = {("ledger", "deploy/phoenix-web"): (
    "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) "
    "archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=404\n"
)}
ok_000 = {("ledger", "deploy/phoenix-web"): (
    "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) "
    "archive=ok(phoenix-archive-4c2d) archive_sub=404 other_path=404 other_host=000\n"
)}
start_log = {("ledger", "deploy/phoenix-web"): (
    "2026-12-03T12:00:00Z api=fail(http 000, curl 6) api_sub=fail(http 000, curl 6) "
    "archive=fail(http 000, curl 6) archive_sub=fail(http 000, curl 6) "
    "other_path=fail(http 000, curl 6) other_host=000\n"
)}

case(S, "the reference solution (other_host 404)", 0, "PASS: Gateway phoenix-edge", solved, ok_404)
case(S, "the reference solution (other_host SNI reset 000)", 0, "PASS: Gateway phoenix-edge", solved, ok_000)

start = changed(solved, {"ledger/gateways/phoenix-edge": None, "ledger/httproutes/phoenix-app": None})
case(S, "the start state", 1, ["there is no Gateway phoenix-edge in ledger", "there is no HTTPRoute phoenix-app in ledger"],
     start, start_log)

case(S, "extra HTTP listener beside HTTPS", 1, "Gateway phoenix-edge must have exactly one listener named https",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(listeners=[
         {"name": "http", "port": 80, "protocol": "HTTP"},
         {"name": "https", "port": 443, "protocol": "HTTPS", "hostname": "app.ledger.internal",
          "tls": {"mode": "Terminate", "certificateRefs": [{"name": "app-ledger-internal-tls"}]}}])}), ok_404)

case(S, "Gateway listener missing hostname", 1, "Gateway phoenix-edge must have exactly one listener named https",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(listeners=[
         {"name": "https", "port": 443, "protocol": "HTTPS",
          "tls": {"mode": "Terminate", "certificateRefs": [{"name": "app-ledger-internal-tls"}]}}])}), ok_404)

case(S, "wrong GatewayClass", 1, "is of class 'istio'",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(cls="istio")}), ok_404)

case(S, "Gateway not Programmed yet", 1, "is not Programmed yet",
     changed(solved, {"ledger/gateways/phoenix-edge": gateway(programmed="False")}), ok_404)

case(S, "second Gateway in ledger", 1, "must have only Gateway phoenix-edge",
     changed(solved, {"ledger/gateways/extra-edge": gateway(name="extra-edge")}), ok_404)

case(S, "two HTTPRoutes instead of one", 1, "the brief asks for one HTTPRoute, phoenix-app",
     changed(solved, {"ledger/httproutes/phoenix-archive": route(name="phoenix-archive")}), ok_404)

case(S, "HTTPRoute without hostname", 1, "must list hostname app.ledger.internal and no other",
     changed(solved, {"ledger/httproutes/phoenix-app": route(hosts=[])}), ok_404)

case(S, "HTTPRoute not Accepted", 1, "has not accepted or resolved HTTPRoute phoenix-app",
     changed(solved, {"ledger/httproutes/phoenix-app": route(accepted="False")}), ok_404)

case(S, "/archive/status mistakenly PathPrefix (archive_sub returns 200)", 1,
     "/archive/status must use Exact matching, not PathPrefix",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) "
         "archive=ok(phoenix-archive-4c2d) archive_sub=ok(phoenix-archive-4c2d) "
         "other_path=404 other_host=404\n")})

case(S, "/api mistakenly Exact (api_sub returns 404)", 1,
     "/api must use PathPrefix matching, not Exact",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=404 "
         "archive=ok(phoenix-archive-4c2d) archive_sub=404 "
         "other_path=404 other_host=404\n")})

case(S, "catch-all rule answers /", 1, "GET / on app.ledger.internal was answered",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) "
         "archive=ok(phoenix-archive-4c2d) archive_sub=404 "
         "other_path=ok(phoenix-api-7f9b) other_host=404\n")})

case(S, "other host leaks to backend", 1, "requests for other.ledger.internal reached a backend",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026-12-03T12:00:00Z api=ok(phoenix-api-7f9b) api_sub=ok(phoenix-api-7f9b) "
         "archive=ok(phoenix-archive-4c2d) archive_sub=404 "
         "other_path=404 other_host=ok(phoenix-api-7f9b)\n")})

case(S, "TLS verify failure or DNS not resolved yet", 1, "CoreDNS may cache the missing Service name",
     solved, start_log)

case(S, "legacy Ingress deleted", 1, "Ingress phoenix-legacy in ledger is not the one that was there",
     changed(solved, {"ledger/ingresses/phoenix-legacy": None}), ok_404)

case(S, "legacy Ingress edited", 1, "Ingress phoenix-legacy in ledger was edited (generation 2)",
     changed(solved, {"ledger/ingresses/phoenix-legacy": legacy_ingress(generation=2)}), ok_404)

case(S, "TLS Secret recreated", 1, "Secret app-ledger-internal-tls in ledger is not the one",
     changed(solved, {"ledger/secrets/app-ledger-internal-tls": tls_secret(nonce=False)}), ok_404)

case(S, "Service phoenix-api modified", 1, "Service phoenix-api was changed",
     changed(solved, {"ledger/services/phoenix-api": svc("phoenix-api", port=9090)}), ok_404)

case(S, "Deployment phoenix-archive edited", 1, "Deployment phoenix-archive in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-archive": deploy("phoenix-archive", generation=3)}), ok_404)

case(S, "Gateway API controller removed", 1, "the Gateway API controller",
     changed(solved, {"nginx-gateway/deployments/nginx-gateway": None}), ok_404)

sys.exit(summary())
