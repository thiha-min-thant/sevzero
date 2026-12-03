import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/gateway/match-and-mirror"


def deploy(name, ns="ledger", generation=2, replicas=1):
    return {"metadata": meta(name, ns, generation=generation), "spec": {"replicas": replicas},
            "status": {"availableReplicas": replicas}}


def svc(name, port=8080, selector=None, typ="ClusterIP"):
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"type": typ, "selector": selector or {"app": name}, "ports": [{"port": port}]}}


def route(rules=None, nonce=True, parents=None, hostnames=None, accepted="True", resolved="True"):
    if rules is None:
        rules = [
            {"matches": [
                {"headers": [{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}]},
                {"queryParams": [{"type": "Exact", "name": "preview", "value": "true"}]}],
             "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
            {"filters": [{"type": "RequestMirror",
                          "requestMirror": {"backendRef": {"name": "phoenix-shadow", "port": 8080}}}],
             "backendRefs": [{"name": "phoenix-api", "port": 8080}]}]
    return {"metadata": meta("phoenix-api", "ledger", nonce=nonce),
            "spec": {"parentRefs": parents or [{"name": "phoenix-edge"}],
                     "hostnames": hostnames or ["edge.ledger.internal"],
                     "rules": rules},
            "status": {"parents": [{"conditions": [
                {"type": "Accepted", "status": accepted},
                {"type": "ResolvedRefs", "status": resolved}]}]}}


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-beta"): deploy("phoenix-beta"),
    ("ledger", "deployments", "phoenix-shadow"): deploy("phoenix-shadow"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy("nginx-gateway", "nginx-gateway"),
    ("_", "gatewayclasses", "nginx"): {"metadata": meta("nginx", nonce=False),
                                       "spec": {"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
    ("ledger", "gateways", "phoenix-edge"): {"metadata": meta("phoenix-edge", "ledger", generation=1)},
    ("ledger", "services", "phoenix-api"): svc("phoenix-api"),
    ("ledger", "services", "phoenix-beta"): svc("phoenix-beta"),
    ("ledger", "services", "phoenix-shadow"): svc("phoenix-shadow"),
    ("ledger", "httproutes", "phoenix-api"): route(),
}

ok_web = (
    "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) "
    "hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-beta-4f2a-b2) "
    "qry_other=ok(phoenix-api-7b8c-a1)\n"
)
ok_shadow = "I1203 11:00:24.750901 7 log.go:245] GET /hostname\n"
ok_logs = {("ledger", "deploy/phoenix-web"): ok_web, ("ledger", "deploy/phoenix-shadow"): ok_shadow}

case(S, "the reference solution", 0, "PASS: X-Ledger-Channel: beta and ?preview=true", solved, ok_logs)

two_rules = [
    {"matches": [{"headers": [{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}]}],
     "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
    {"matches": [{"queryParams": [{"type": "Exact", "name": "preview", "value": "true"}]}],
     "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
    {"filters": [{"type": "RequestMirror",
                  "requestMirror": {"backendRef": {"name": "phoenix-shadow", "port": 8080}, "percent": 100}}],
     "backendRefs": [{"name": "phoenix-api", "port": 8080}]},
]
case(S, "two separate beta rules and explicit percent 100", 0, "PASS:",
     changed(solved, {"ledger/httproutes/phoenix-api": route(rules=two_rules)}), ok_logs)

start_route = route(rules=[{"backendRefs": [{"name": "phoenix-api", "port": 8080}]}])
start_web = (
    "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-api-7b8c-a1) "
    "hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-api-7b8c-a1) "
    "qry_other=ok(phoenix-api-7b8c-a1)\n"
)
case(S, "the start state", 1, "no RequestMirror filter targeting phoenix-shadow on port 8080",
     changed(solved, {"ledger/httproutes/phoenix-api": start_route}),
     {("ledger", "deploy/phoenix-web"): start_web, ("ledger", "deploy/phoenix-shadow"): ""})

and_web = (
    "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-api-7b8c-a1) "
    "hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-api-7b8c-a1) "
    "qry_other=ok(phoenix-api-7b8c-a1)\n"
)
case(S, "header and query AND-ed in one match entry", 1,
     ["X-Ledger-Channel: beta is not routed to phoenix-beta", "GET /hostname?preview=true is not routed to phoenix-beta"],
     solved, {("ledger", "deploy/phoenix-web"): and_web, ("ledger", "deploy/phoenix-shadow"): ok_shadow})

loose_hdr_web = (
    "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) "
    "hdr_other=ok(phoenix-beta-4f2a-b2) qry=ok(phoenix-beta-4f2a-b2) "
    "qry_other=ok(phoenix-api-7b8c-a1)\n"
)
case(S, "header match ignores value (hdr_other hits beta)", 1, "X-Ledger-Channel: alpha must stay on phoenix-api",
     solved, {("ledger", "deploy/phoenix-web"): loose_hdr_web, ("ledger", "deploy/phoenix-shadow"): ok_shadow})

loose_qry_web = (
    "2026 base=ok(phoenix-api-7b8c-a1) hdr=ok(phoenix-beta-4f2a-b2) "
    "hdr_other=ok(phoenix-api-7b8c-a1) qry=ok(phoenix-beta-4f2a-b2) "
    "qry_other=ok(phoenix-beta-4f2a-b2)\n"
)
case(S, "query match ignores value (qry_other hits beta)", 1, "preview=false must stay on phoenix-api",
     solved, {("ledger", "deploy/phoenix-web"): loose_qry_web, ("ledger", "deploy/phoenix-shadow"): ok_shadow})

weighted_shadow = [
    {"matches": [{"headers": [{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}]},
                 {"queryParams": [{"type": "Exact", "name": "preview", "value": "true"}]}],
     "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
    {"backendRefs": [{"name": "phoenix-api", "port": 8080}, {"name": "phoenix-shadow", "port": 8080}]},
]
case(S, "phoenix-shadow added to backendRefs instead of RequestMirror", 1,
     "phoenix-shadow is listed in backendRefs",
     changed(solved, {"ledger/httproutes/phoenix-api": route(rules=weighted_shadow)}), ok_logs)

partial_rules = [
    {"matches": [{"headers": [{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}]},
                 {"queryParams": [{"type": "Exact", "name": "preview", "value": "true"}]}],
     "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
    {"filters": [{"type": "RequestMirror",
                  "requestMirror": {"backendRef": {"name": "phoenix-shadow", "port": 8080}, "percent": 25}}],
     "backendRefs": [{"name": "phoenix-api", "port": 8080}]},
]
case(S, "RequestMirror mirrors only a fraction (percent 25)", 1,
     "mirrors only a fraction",
     changed(solved, {"ledger/httproutes/phoenix-api": route(rules=partial_rules)}), ok_logs)

beta_mirror_rules = [
    {"matches": [{"headers": [{"type": "Exact", "name": "X-Ledger-Channel", "value": "beta"}]},
                 {"queryParams": [{"type": "Exact", "name": "preview", "value": "true"}]}],
     "filters": [{"type": "RequestMirror",
                  "requestMirror": {"backendRef": {"name": "phoenix-shadow", "port": 8080}}}],
     "backendRefs": [{"name": "phoenix-beta", "port": 8080}]},
    {"filters": [{"type": "RequestMirror",
                  "requestMirror": {"backendRef": {"name": "phoenix-shadow", "port": 8080}}}],
     "backendRefs": [{"name": "phoenix-api", "port": 8080}]},
]
case(S, "beta rule also mirrors to phoenix-shadow", 1,
     "rule routing to phoenix-beta also has a RequestMirror filter",
     changed(solved, {"ledger/httproutes/phoenix-api": route(rules=beta_mirror_rules)}), ok_logs)

case(S, "RequestMirror configured but phoenix-shadow never received GET /hostname", 1,
     "phoenix-shadow has not received any mirrored GET /hostname",
     solved, {("ledger", "deploy/phoenix-web"): ok_web,
              ("ledger", "deploy/phoenix-shadow"): "I1203 11:00:24 GET /healthz\n"})

case(S, "a second HTTPRoute added beside phoenix-api", 1,
     "edit the one HTTPRoute, phoenix-api",
     changed(solved, {"ledger/httproutes/phoenix-beta": route(nonce=False)}), ok_logs)

case(S, "HTTPRoute recreated without nonce", 1,
     "HTTPRoute phoenix-api is not the one that was deployed",
     changed(solved, {"ledger/httproutes/phoenix-api": route(nonce=False)}), ok_logs)

case(S, "HTTPRoute not accepted by controller", 1,
     "controller has not accepted or resolved HTTPRoute phoenix-api",
     changed(solved, {"ledger/httproutes/phoenix-api": route(accepted="False")}), ok_logs)

case(S, "Gateway edited", 1, "Gateway phoenix-edge was changed or recreated",
     changed(solved, {"ledger/gateways/phoenix-edge": {"metadata": meta("phoenix-edge", "ledger", generation=2)}}), ok_logs)

case(S, "Service phoenix-beta edited", 1, "Service phoenix-beta was changed",
     changed(solved, {"ledger/services/phoenix-beta": svc("phoenix-beta", selector={"app": "phoenix-api"})}), ok_logs)

case(S, "phoenix-shadow Deployment edited", 1, "Deployment phoenix-shadow in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-shadow": deploy("phoenix-shadow", generation=3)}), ok_logs)

case(S, "controller removed", 1, "the Gateway API controller",
     changed(solved, {"nginx-gateway/deployments/nginx-gateway": None}), ok_logs)

sys.exit(summary())
