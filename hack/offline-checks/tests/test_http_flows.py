import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/observability/http-flows"


def deploy(name, generation=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"replicas": replicas, "availableReplicas": available},
    }


def service(svc_type="ClusterIP", selector=None, port=8080):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=False),
        "spec": {"type": svc_type, "selector": selector if selector is not None else {"app": "phoenix-api"}, "ports": [{"port": port}]},
    }


def ds(name, ready=1):
    return {"metadata": meta(name, "kube-system", nonce=False), "status": {"numberReady": ready}}


def cnp(name="api-http-flows", match_labels=None):
    return {
        "metadata": meta(name, "ledger", nonce=False),
        "spec": {"endpointSelector": {"matchLabels": match_labels if match_labels is not None else {"app": "phoenix-api"}}},
    }


def flow(verdict, method, path):
    return (
        '{"flow":{"verdict":"%s","Type":"L7","l7":{"type":"REQUEST","http":{"method":"%s",'
        '"url":"http://phoenix-api.ledger.svc.cluster.local:8080%s","protocol":"HTTP/1.1"}}}}'
        % (verdict, method, path)
    )


def hubble_table(flows):
    return "*hubble observe*\t" + "\\n".join(flows) + "\n"


ALL_FLOWS = [
    flow("FORWARDED", "GET", "/hostname"),
    flow("FORWARDED", "GET", "/healthz"),
    flow("DROPPED", "POST", "/hostname"),
    flow("DROPPED", "GET", "/clientip"),
]


def logs(web="hostname=200 healthz=200 post=403 clientip=403", reporter="hostname=000"):
    return {
        ("ledger", "deploy/phoenix-web"): "2026-12-03T12:00:00Z %s\n" % web,
        ("ledger", "deploy/phoenix-reporter"): "2026-12-03T12:00:00Z %s\n" % reporter,
    }


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "deployments", "phoenix-reporter"): deploy("phoenix-reporter"),
    ("ledger", "services", "phoenix-api"): service(),
    ("kube-system", "daemonsets", "cilium"): ds("cilium"),
    ("kube-system", "daemonsets", "cilium-envoy"): ds("cilium-envoy"),
    ("ledger", "ciliumnetworkpolicy", "api-http-flows"): cnp(),
}

ok_logs = logs()
ok_table = hubble_table(ALL_FLOWS)

case(S, "the reference solution", 0, "PASS: Hubble records HTTP-level flows", solved, ok_logs, table=ok_table)
case(S, "canonical k8s: label prefix on endpointSelector", 0, "PASS: Hubble records HTTP-level flows",
     changed(solved, {"ledger/ciliumnetworkpolicy/api-http-flows": cnp(match_labels={"k8s:app": "phoenix-api"})}),
     ok_logs, table=ok_table)
case(S, "the start state (no policy, no HTTP flows)", 1,
     ["there is no CiliumNetworkPolicy api-http-flows in ledger", "Hubble recorded no HTTP-level flows"],
     changed(solved, {"ledger/ciliumnetworkpolicy/api-http-flows": None}),
     logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=200"),
     table=hubble_table([]), not_text=["rules.http"])
case(S, "L4-only policy (no rules.http, zero Hubble HTTP flows)", 1,
     ["phoenix-web must get 200 for GET /hostname and GET /healthz and 403 for POST /hostname and GET /clientip",
      "Hubble recorded no HTTP-level flows"],
     solved, logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=000"),
     table=hubble_table([]))
case(S, "allow-all L7 policy (rules.http: [{}])", 1,
     ["phoenix-web must get 200", "Hubble did not record a DROPPED HTTP POST /hostname flow",
      "Hubble did not record a DROPPED HTTP GET /clientip flow"],
     solved, logs("hostname=200 healthz=200 post=200 clientip=200", "hostname=000"),
     table=hubble_table([
         flow("FORWARDED", "GET", "/hostname"),
         flow("FORWARDED", "GET", "/healthz"),
         flow("FORWARDED", "POST", "/hostname"),
         flow("FORWARDED", "GET", "/clientip"),
     ]))
case(S, "method omitted (POST /hostname still forwarded)", 1,
     ["phoenix-web must get 200", "Hubble did not record a DROPPED HTTP POST /hostname flow"],
     solved, logs("hostname=200 healthz=200 post=200 clientip=403", "hostname=000"),
     table=hubble_table([
         flow("FORWARDED", "GET", "/hostname"),
         flow("FORWARDED", "GET", "/healthz"),
         flow("FORWARDED", "POST", "/hostname"),
         flow("DROPPED", "GET", "/clientip"),
     ]))
case(S, "path omitted (GET /clientip still forwarded)", 1,
     ["phoenix-web must get 200", "Hubble did not record a DROPPED HTTP GET /clientip flow"],
     solved, logs("hostname=200 healthz=200 post=403 clientip=200", "hostname=000"),
     table=hubble_table([
         flow("FORWARDED", "GET", "/hostname"),
         flow("FORWARDED", "GET", "/healthz"),
         flow("DROPPED", "POST", "/hostname"),
         flow("FORWARDED", "GET", "/clientip"),
     ]))
case(S, "GET /healthz omitted", 1,
     ["phoenix-web must get 200", "Hubble did not record a FORWARDED HTTP GET /healthz flow"],
     solved, logs("hostname=200 healthz=403 post=403 clientip=403", "hostname=000"),
     table=hubble_table([
         flow("FORWARDED", "GET", "/hostname"),
         flow("DROPPED", "GET", "/healthz"),
         flow("DROPPED", "POST", "/hostname"),
         flow("DROPPED", "GET", "/clientip"),
     ]))
case(S, "GET /hostname omitted", 1,
     ["phoenix-web must get 200", "Hubble did not record a FORWARDED HTTP GET /hostname flow"],
     solved, logs("hostname=403 healthz=200 post=403 clientip=403", "hostname=000"),
     table=hubble_table([
         flow("DROPPED", "GET", "/hostname"),
         flow("FORWARDED", "GET", "/healthz"),
         flow("DROPPED", "POST", "/hostname"),
         flow("DROPPED", "GET", "/clientip"),
     ]))
case(S, "fromEndpoints omitted (phoenix-reporter gets 200)", 1,
     "phoenix-reporter must get no connection at all (hostname=000)",
     solved, logs("hostname=200 healthz=200 post=403 clientip=403", "hostname=200"),
     table=ok_table)
case(S, "endpointSelector does not select phoenix-api", 1,
     "CiliumNetworkPolicy api-http-flows must select the phoenix-api pods",
     changed(solved, {"ledger/ciliumnetworkpolicy/api-http-flows": cnp(match_labels={"app": "phoenix-web"})}),
     ok_logs, table=ok_table)
case(S, "extra CiliumNetworkPolicy in ledger", 1,
     "there are extra policies in ledger (extra-cnp)",
     changed(solved, {"ledger/ciliumnetworkpolicy/extra-cnp": cnp(name="extra-cnp")}),
     ok_logs, table=ok_table)
case(S, "extra NetworkPolicy in ledger", 1,
     "there are extra policies in ledger (allow-all)",
     changed(solved, {"ledger/networkpolicies/allow-all": {"metadata": meta("allow-all", "ledger", nonce=False)}}),
     ok_logs, table=ok_table)
case(S, "phoenix-api not Ready", 1,
     "phoenix-api is no longer Ready",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", available=0)}),
     ok_logs, table=ok_table)
case(S, "phoenix-api Deployment edited", 1,
     "Deployment phoenix-api in ledger was edited after it was deployed (generation 3)",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", generation=3)}),
     ok_logs, table=ok_table)
case(S, "phoenix-web Deployment recreated", 1,
     "Deployment phoenix-web in ledger is not the one that was deployed",
     changed(solved, {"ledger/deployments/phoenix-web": deploy("phoenix-web", nonce=False)}),
     ok_logs, table=ok_table)
case(S, "phoenix-reporter Deployment scaled to 0", 1,
     "Deployment phoenix-reporter in ledger was scaled to 0 replicas",
     changed(solved, {"ledger/deployments/phoenix-reporter": deploy("phoenix-reporter", replicas=0)}),
     ok_logs, table=ok_table)
case(S, "Service phoenix-api changed", 1,
     "Service phoenix-api was changed",
     changed(solved, {"ledger/services/phoenix-api": service(port=8081)}),
     ok_logs, table=ok_table)
case(S, "Cilium agent removed", 1,
     "the Cilium agent (DaemonSet cilium in kube-system) is gone or not ready",
     changed(solved, {"kube-system/daemonsets/cilium": ds("cilium", ready=0)}),
     ok_logs, table=ok_table)
case(S, "Cilium L7 proxy (cilium-envoy) not ready", 1,
     "the Cilium L7 proxy (DaemonSet cilium-envoy in kube-system) is gone or not ready",
     changed(solved, {"kube-system/daemonsets/cilium-envoy": ds("cilium-envoy", ready=0)}),
     ok_logs, table=ok_table)

sys.exit(summary())
