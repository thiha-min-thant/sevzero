import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/gateway/llm-inference-routing"


def deploy(name, ns="ledger", generation=2, replicas=1, args=None):
    obj = {"metadata": meta(name, ns, generation=generation), "spec": {"replicas": replicas},
           "status": {"availableReplicas": replicas}}
    if args is not None:
        obj["spec"]["template"] = {"spec": {"containers": [{"args": args}]}}
    return obj


def svc(name, port=9002, selector=None, typ="ClusterIP"):
    return {"metadata": meta(name, "ledger", nonce=False),
            "spec": {"type": typ, "selector": selector or {"app": name}, "ports": [{"port": port}]}}


def infpool(name, app=None, port=8080, epp=None, epp_port=9002, mode="FailOpen",
            nonce=False, generation=1, accepted="True", resolved="True"):
    return {
        "metadata": meta(name, "ledger", generation=generation, nonce=nonce),
        "spec": {
            "selector": {"matchLabels": {"app": app or name}},
            "targetPorts": [{"number": port}],
            "endpointPickerRef": {"name": epp or name.replace("llm", "epp"),
                                  "port": {"number": epp_port},
                                  "failureMode": mode},
        },
        "status": {"parents": [{"conditions": [
            {"type": "Accepted", "status": accepted},
            {"type": "ResolvedRefs", "status": resolved}]}]},
    }


def route(name, backends=None, nonce=False, generation=1, parents=None, hostnames=None,
          accepted="True", resolved="True"):
    if backends is None:
        backends = [{"group": "inference.networking.k8s.io", "kind": "InferencePool",
                     "name": name, "port": 8080}]
    return {
        "metadata": meta(name, "ledger", generation=generation, nonce=nonce),
        "spec": {"parentRefs": parents or [{"name": "phoenix-edge"}],
                 "hostnames": hostnames or ["llm.ledger.internal"],
                 "rules": [{"backendRefs": backends}]},
        "status": {"parents": [{"conditions": [
            {"type": "Accepted", "status": accepted},
            {"type": "ResolvedRefs", "status": resolved}]}]},
    }


def rlpolicy(targets=None, dry_run=False, reject_code=429, key="$binary_remote_addr",
             rate="1r/s", burst=1, no_delay=True, accepted="True", programmed="True"):
    rule = {"key": key, "rate": rate, "burst": burst, "noDelay": no_delay}
    rl = {"rejectCode": reject_code, "local": {"rules": [rule]}}
    if dry_run:
        rl["dryRun"] = True
    return {
        "metadata": meta("phoenix-llm-large-limit", "ledger", nonce=False),
        "spec": {
            "targetRefs": targets if targets is not None else [
                {"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-llm-large"}],
            "rateLimit": rl,
        },
        "status": {"ancestors": [{"conditions": [
            {"type": "Accepted", "status": accepted},
            {"type": "Programmed", "status": programmed}]}]},
    }


solved = {
    ("ledger", "deployments", "phoenix-llm-fast"): deploy("phoenix-llm-fast", replicas=2),
    ("ledger", "deployments", "phoenix-llm-large"): deploy("phoenix-llm-large", replicas=1),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", replicas=1),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy(
        "nginx-gateway", "nginx-gateway",
        args=["controller", "--gatewayclass=nginx", "--gateway-api-inference-extension", "--endpoint-picker-disable-tls"]),
    ("_", "gatewayclasses", "nginx"): {"metadata": meta("nginx", nonce=False),
                                       "spec": {"controllerName": "gateway.nginx.org/nginx-gateway-controller"}},
    ("_", "customresourcedefinitions", "inferencepools.inference.networking.k8s.io"): {
        "metadata": meta("inferencepools.inference.networking.k8s.io", generation=1)},
    ("ledger", "gateways", "phoenix-edge"): {
        "metadata": meta("phoenix-edge", "ledger", generation=1),
        "status": {"conditions": [{"type": "Programmed", "status": "True"}]}},
    ("ledger", "services", "phoenix-edge-nginx"): svc("phoenix-edge-nginx", port=80, typ="NodePort"),
    ("ledger", "services", "phoenix-epp-fast"): svc("phoenix-epp-fast", port=9002),
    ("ledger", "services", "phoenix-epp-large"): svc("phoenix-epp-large", port=9002),
    ("ledger", "services", "phoenix-llm-fast-pool-svc"): svc("phoenix-llm-fast-pool-svc", port=8080),
    ("ledger", "services", "phoenix-llm-large-pool-svc"): svc("phoenix-llm-large-pool-svc", port=8080),
    ("ledger", "inferencepools", "phoenix-llm-fast"): infpool("phoenix-llm-fast", nonce=True),
    ("ledger", "inferencepools", "phoenix-llm-large"): infpool("phoenix-llm-large"),
    ("ledger", "httproutes", "phoenix-llm-fast"): route("phoenix-llm-fast", nonce=True),
    ("ledger", "httproutes", "phoenix-llm-large"): route("phoenix-llm-large"),
    ("ledger", "ratelimitpolicies", "phoenix-llm-large-limit"): rlpolicy(),
}

ok_web = (
    "2026-12-03T12:00:00Z fast=ok(phoenix-llm-fast-7b8c-a1) "
    "fast_burst=ok:4,429:0,err:0 other=fail(404) "
    "large=ok(phoenix-llm-large-4f2a-c3) large_burst=ok:1,429:3,err:0\n"
)
ok_logs = {("ledger", "deploy/phoenix-web"): ok_web}

case(S, "the reference solution", 0, "PASS: InferencePool phoenix-llm-large", solved, ok_logs)

start_web = (
    "2026-12-03T12:00:00Z fast=ok(phoenix-llm-fast-7b8c-a1) "
    "fast_burst=ok:4,429:0,err:0 other=fail(404) "
    "large=fail(404) large_burst=ok:0,429:0,err:4\n"
)
case(S, "the start state (no large InferencePool, HTTPRoute or RateLimitPolicy)", 1,
     ["InferencePool phoenix-llm-large not found",
      "HTTPRoute phoenix-llm-large not found",
      "RateLimitPolicy phoenix-llm-large-limit not found"],
     changed(solved, {
         "ledger/inferencepools/phoenix-llm-large": None,
         "ledger/httproutes/phoenix-llm-large": None,
         "ledger/ratelimitpolicies/phoenix-llm-large-limit": None,
         "ledger/services/phoenix-llm-large-pool-svc": None,
     }),
     {("ledger", "deploy/phoenix-web"): start_web})

case(S, "shortcut: regular Service created for phoenix-llm-large and HTTPRoute uses Service backend", 1,
     ["found unexpected Service(s) in ledger: phoenix-llm-large",
      "unexpected backendRef(s): :Service:phoenix-llm-large:8080"],
     changed(solved, {
         "ledger/services/phoenix-llm-large": svc("phoenix-llm-large", port=8080),
         "ledger/httproutes/phoenix-llm-large": route("phoenix-llm-large",
             backends=[{"group": "", "kind": "Service", "name": "phoenix-llm-large", "port": 8080}]),
     }), ok_logs)

case(S, "InferencePool failureMode left at FailClose", 1,
     "must set endpointPickerRef.failureMode to FailOpen",
     changed(solved, {"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", mode="FailClose")}),
     ok_logs)

case(S, "InferencePool selects wrong app label", 1,
     "must select app=phoenix-llm-large",
     changed(solved, {"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", app="phoenix-llm-fast")}),
     ok_logs)

case(S, "InferencePool references wrong EPP Service", 1,
     "must reference endpointPickerRef phoenix-epp-large on port 9002",
     changed(solved, {"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", epp="phoenix-epp-fast")}),
     ok_logs)

case(S, "InferencePool not Accepted by Gateway", 1,
     "InferencePool phoenix-llm-large is not Accepted/ResolvedRefs",
     changed(solved, {"ledger/inferencepools/phoenix-llm-large": infpool("phoenix-llm-large", accepted="False")}),
     ok_logs)

case(S, "RateLimitPolicy attached to Gateway instead of HTTPRoute phoenix-llm-large", 1,
     "must target only HTTPRoute phoenix-llm-large",
     changed(solved, {"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(
         targets=[{"group": "gateway.networking.k8s.io", "kind": "Gateway", "name": "phoenix-edge"}])}),
     ok_logs)

case(S, "RateLimitPolicy has dryRun enabled", 1,
     "has dryRun=true",
     changed(solved, {"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(dry_run=True)}),
     ok_logs)

case(S, "RateLimitPolicy rejectCode left at 503 instead of 429", 1,
     "must set rejectCode to 429",
     changed(solved, {"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(reject_code=503)}),
     ok_logs)

case(S, "RateLimitPolicy rate too loose (100r/s)", 1,
     "must set a key, rate 1r/s, burst 1 and noDelay true",
     changed(solved, {"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(rate="100r/s")}),
     ok_logs)

case(S, "RateLimitPolicy not Programmed", 1,
     "is not Accepted/Programmed",
     changed(solved, {"ledger/ratelimitpolicies/phoenix-llm-large-limit": rlpolicy(programmed="False")}),
     ok_logs)

case(S, "live check: fast tier bursts are being rate limited", 1,
     "fast tier bursts on /v1/chat must not be rate limited",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:1,429:3,err:0 "
         "other=fail(404) large=ok(phoenix-llm-large-c3) large_burst=ok:1,429:3,err:0\n")})

case(S, "live check: X-Model-Tier: standard routed to phoenix-llm-large", 1,
     "GET /v1/reasoning with X-Model-Tier: standard must return 404",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 "
         "other=ok(phoenix-llm-large-c3) large=ok(phoenix-llm-large-c3) large_burst=ok:1,429:3,err:0\n")})

case(S, "live check: large burst returns no 429s", 1,
     "bursts to /v1/reasoning with X-Model-Tier: large are not returning HTTP 429",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 "
         "other=fail(404) large=ok(phoenix-llm-large-c3) large_burst=ok:4,429:0,err:0\n")})

case(S, "live check: large request fails with HTTP 500 (FailClose)", 1,
     "GET /v1/reasoning with X-Model-Tier: large is not answered by a phoenix-llm-large pod",
     solved, {("ledger", "deploy/phoenix-web"): (
         "2026 fast=ok(phoenix-llm-fast-a1) fast_burst=ok:4,429:0,err:0 "
         "other=fail(404) large=fail(500) large_burst=ok:0,429:0,err:4\n")})

case(S, "baseline HTTPRoute phoenix-llm-fast edited", 1,
     "httproutes phoenix-llm-fast was edited",
     changed(solved, {"ledger/httproutes/phoenix-llm-fast": route("phoenix-llm-fast", nonce=True, generation=2)}),
     ok_logs)

case(S, "baseline InferencePool phoenix-llm-fast edited", 1,
     "inferencepools phoenix-llm-fast was edited",
     changed(solved, {"ledger/inferencepools/phoenix-llm-fast": infpool("phoenix-llm-fast", nonce=True, generation=2)}),
     ok_logs)

case(S, "Gateway phoenix-edge edited", 1,
     "gateway phoenix-edge was edited",
     changed(solved, {"ledger/gateways/phoenix-edge": {
         "metadata": meta("phoenix-edge", "ledger", generation=2),
         "status": {"conditions": [{"type": "Programmed", "status": "True"}]}}}),
     ok_logs)

case(S, "Endpoint Picker Service edited", 1,
     "Endpoint Picker Service phoenix-epp-large was changed",
     changed(solved, {"ledger/services/phoenix-epp-large": svc("phoenix-epp-large", port=8080)}),
     ok_logs)

case(S, "Deployment phoenix-llm-large edited", 1,
     "Deployment phoenix-llm-large in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-llm-large": deploy("phoenix-llm-large", generation=3)}),
     ok_logs)

case(S, "Inference Extension flag removed from nginx-gateway", 1,
     "no longer runs with --gateway-api-inference-extension",
     changed(solved, {"nginx-gateway/deployments/nginx-gateway": deploy(
         "nginx-gateway", "nginx-gateway", args=["controller", "--gatewayclass=nginx"])}),
     ok_logs)

sys.exit(summary())
