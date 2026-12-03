import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/observability/trace-through-the-edge"


def deploy(name, ns="ledger", generation=2, replicas=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": replicas},
    }


def svc(name, ns, port, nonce=True, selector=None, typ="ClusterIP"):
    return {
        "metadata": meta(name, ns, nonce=nonce),
        "spec": {
            "type": typ,
            "selector": selector or {"app": name},
            "ports": [{"port": port}],
        },
    }


def otel_cm(nonce=True, text=None):
    if text is None:
        text = "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint: 0.0.0.0:4317\nexporters:\n  debug:\n    verbosity: detailed\n"
    return {"metadata": meta("wren-otel-config", "wren", nonce=nonce), "data": {"config.yaml": text}}


def nginx_proxy(
    nonce=True,
    endpoint="wren-otel.wren.svc.cluster.local:4317",
    disabled=None,
    svc_type="NodePort",
    repo="ghcr.io/nginx/nginx-gateway-fabric/nginx",
    replicas=1,
):
    spec = {
        "kubernetes": {
            "deployment": {"container": {"image": {"repository": repo}}, "replicas": replicas},
            "service": {"type": svc_type},
        }
    }
    telemetry = {}
    if endpoint is not None:
        telemetry["exporter"] = {"endpoint": endpoint}
    if disabled is not None:
        telemetry["disabledFeatures"] = disabled
    if telemetry:
        spec["telemetry"] = telemetry
    return {"metadata": meta("nginx-gateway-proxy-config", "nginx-gateway", nonce=nonce), "spec": spec}


def policy(
    name="phoenix-api-tracing",
    targets=None,
    strategy="ratio",
    ratio=100,
    context="propagate",
    accepted="True",
    programmed="True",
):
    if targets is None:
        targets = [{"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-api"}]
    tracing = {}
    if strategy is not None:
        tracing["strategy"] = strategy
    if ratio is not None:
        tracing["ratio"] = ratio
    if context is not None:
        tracing["context"] = context
    return {
        "metadata": meta(name, "ledger", nonce=False),
        "spec": {"targetRefs": targets, "tracing": tracing},
        "status": {
            "ancestors": [
                {
                    "ancestorRef": {"group": "gateway.networking.k8s.io", "kind": "HTTPRoute", "name": "phoenix-api"},
                    "conditions": [
                        {"type": "Accepted", "status": accepted},
                        {"type": "Programmed", "status": programmed},
                    ],
                }
            ]
        },
    }


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("wren", "deployments", "wren-otel"): deploy("wren-otel", "wren"),
    ("nginx-gateway", "deployments", "nginx-gateway"): deploy("nginx-gateway", "nginx-gateway", nonce=False, generation=1),
    ("_", "gatewayclasses", "nginx"): {
        "metadata": meta("nginx", nonce=False),
        "spec": {
            "controllerName": "gateway.nginx.org/nginx-gateway-controller",
            "parametersRef": {
                "group": "gateway.nginx.org",
                "kind": "NginxProxy",
                "name": "nginx-gateway-proxy-config",
                "namespace": "nginx-gateway",
            },
        },
    },
    ("ledger", "gateways", "phoenix-edge"): {
        "metadata": meta("phoenix-edge", "ledger", generation=1),
        "status": {"conditions": [{"type": "Programmed", "status": "True"}]},
    },
    ("ledger", "httproutes", "phoenix-api"): {
        "metadata": meta("phoenix-api", "ledger", generation=1),
        "status": {
            "parents": [
                {
                    "conditions": [
                        {"type": "Accepted", "status": "True"},
                        {"type": "ResolvedRefs", "status": "True"},
                    ]
                }
            ]
        },
    },
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger", 8080),
    ("wren", "services", "wren-otel"): svc("wren-otel", "wren", 4317),
    ("wren", "configmaps", "wren-otel-config"): otel_cm(),
    ("nginx-gateway", "nginxproxies", "nginx-gateway-proxy-config"): nginx_proxy(),
    ("ledger", "observabilitypolicies", "phoenix-api-tracing"): policy(),
}

ok_web = (
    "2026-12-03T17:00:01Z fresh=00-11111111111111111111111111111111-1111111111111111-01 "
    "in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-2000000000000001-01\n"
    "2026-12-03T17:00:04Z fresh=00-22222222222222222222222222222222-2222222222222222-01 "
    "in=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/1000000000000002 prop=00-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-2000000000000002-01\n"
    "2026-12-03T17:00:07Z fresh=00-33333333333333333333333333333333-3333333333333333-01 "
    "in=cccccccccccccccccccccccccccccccc/1000000000000003 prop=00-cccccccccccccccccccccccccccccccc-2000000000000003-01\n"
)

ok_otel = (
    "Span #0\n"
    "    Trace ID       : 33333333333333333333333333333333\n"
    "    Parent ID      : \n"
    "    ID             : 3333333333333333\n"
    "Span #0\n"
    "    Trace ID       : cccccccccccccccccccccccccccccccc\n"
    "    Parent ID      : 1000000000000003\n"
    "    ID             : 2000000000000003\n"
)

ok_logs = {
    ("ledger", "deploy/phoenix-web"): ok_web,
    ("wren", "deploy/wren-otel"): ok_otel,
}

case(S, "the reference solution", 0, "PASS: phoenix-edge propagates W3C traceparent", solved, ok_logs)

case(
    S,
    "http:// scheme endpoint and omitted ratio (defaults to 100)",
    0,
    "PASS:",
    changed(
        solved,
        {
            "nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginx_proxy(
                endpoint="http://wren-otel.wren.svc.cluster.local:4317"
            ),
            "ledger/observabilitypolicies/phoenix-api-tracing": policy(ratio=None),
        },
    ),
    ok_logs,
)

start_web = (
    "2026-12-03T17:00:01Z fresh=none in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 "
    "prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-1000000000000001-01\n"
) * 3
case(
    S,
    "the start state",
    1,
    ["no spec.telemetry.exporter.endpoint", "no ObservabilityPolicy named phoenix-api-tracing"],
    changed(
        solved,
        {
            "nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginx_proxy(endpoint=None),
            "ledger/observabilitypolicies/phoenix-api-tracing": None,
        },
    ),
    {("ledger", "deploy/phoenix-web"): start_web, ("wren", "deploy/wren-otel"): "Everything is ready.\n"},
)

case(
    S,
    "context omitted (defaults to ignore)",
    1,
    "defaults to ignore",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(context=None)}),
    ok_logs,
)

case(
    S,
    "context set to inject instead of propagate",
    1,
    "overwrites incoming trace contexts",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(context="inject")}),
    ok_logs,
)

case(
    S,
    "context set to extract instead of propagate",
    1,
    "does not inject traceparent upstream",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(context="extract")}),
    ok_logs,
)

case(
    S,
    "partial ratio (50%)",
    1,
    "sets tracing.ratio to 50",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(ratio=50)}),
    ok_logs,
)

case(
    S,
    "parent strategy instead of ratio",
    1,
    "uses tracing.strategy 'parent'",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(strategy="parent", ratio=None)}),
    ok_logs,
)

case(
    S,
    "NginxProxy DisableTracing set",
    1,
    "DisableTracing in spec.telemetry.disabledFeatures",
    changed(
        solved,
        {"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginx_proxy(disabled=["DisableTracing"])},
    ),
    ok_logs,
)

case(
    S,
    "NginxProxy wrong exporter endpoint",
    1,
    "exports telemetry to 'wrong.wren.svc:4317'",
    changed(
        solved,
        {"nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginx_proxy(endpoint="wrong.wren.svc:4317")},
    ),
    ok_logs,
)

case(
    S,
    "NginxProxy recreated without spec.kubernetes NodePort",
    1,
    ["was recreated instead of edited in place", "lost its spec.kubernetes settings"],
    changed(
        solved,
        {
            "nginx-gateway/nginxproxies/nginx-gateway-proxy-config": nginx_proxy(
                nonce=False, svc_type="LoadBalancer"
            )
        },
    ),
    ok_logs,
)

case(
    S,
    "ObservabilityPolicy not programmed",
    1,
    "is not Programmed in the data plane",
    changed(solved, {"ledger/observabilitypolicies/phoenix-api-tracing": policy(programmed="False")}),
    ok_logs,
)

case(
    S,
    "HTTPRoute edited (e.g. RequestHeaderModifier shortcut)",
    1,
    "HTTPRoute phoenix-api in ledger was changed",
    changed(
        solved,
        {
            "ledger/httproutes/phoenix-api": {
                "metadata": meta("phoenix-api", "ledger", generation=2),
                "status": {
                    "parents": [
                        {
                            "conditions": [
                                {"type": "Accepted", "status": "True"},
                                {"type": "ResolvedRefs", "status": "True"},
                            ]
                        }
                    ]
                },
            }
        },
    ),
    ok_logs,
)

static_web = (
    "2026-12-03T17:00:01Z fresh=00-11111111111111111111111111111111-1111111111111111-01 "
    "in=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/1000000000000001 prop=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-2000000000000001-01\n"
    "2026-12-03T17:00:04Z fresh=00-11111111111111111111111111111111-1111111111111111-01 "
    "in=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/1000000000000002 prop=00-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-2000000000000002-01\n"
    "2026-12-03T17:00:07Z fresh=00-11111111111111111111111111111111-1111111111111111-01 "
    "in=cccccccccccccccccccccccccccccccc/1000000000000003 prop=00-cccccccccccccccccccccccccccccccc-2000000000000003-01\n"
)
case(
    S,
    "static fresh trace ID across probes",
    1,
    "all carried the same trace ID",
    solved,
    {("ledger", "deploy/phoenix-web"): static_web, ("wren", "deploy/wren-otel"): ok_otel},
)

case(
    S,
    "wren-otel missing matching spans",
    1,
    "wren-otel in namespace wren did not log spans matching",
    solved,
    {("ledger", "deploy/phoenix-web"): ok_web, ("wren", "deploy/wren-otel"): "Everything is ready.\n"},
)

case(
    S,
    "wren-otel Deployment edited",
    1,
    "Deployment wren-otel in wren was edited",
    changed(solved, {"wren/deployments/wren-otel": deploy("wren-otel", "wren", generation=3)}),
    ok_logs,
)

case(
    S,
    "Gateway controller removed",
    1,
    "Gateway API controller or GatewayClass nginx",
    changed(solved, {"nginx-gateway/deployments/nginx-gateway": None}),
    ok_logs,
)

sys.exit(summary())
