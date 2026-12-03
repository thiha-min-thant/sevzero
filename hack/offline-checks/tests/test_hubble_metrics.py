import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/observability/hubble-metrics"
METRICS_VAL = (
    "dns:sourceContext=namespace "
    "drop:sourceContext=namespace;destinationContext=namespace "
    "tcp:sourceContext=namespace "
    "flow:sourceContext=namespace;destinationContext=namespace"
)

SCRAPE_1 = "\\n".join([
    "# TYPE hubble_flows_processed_total counter",
    'hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="Drop",verdict="DROPPED"} 4',
    'hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="PolicyVerdict",verdict="FORWARDED"} 18',
    'hubble_drop_total{destination="ledger",protocol="TCP",reason="POLICY_DENIED",source="ledger"} 4',
    'hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source="ledger"} 12',
    'hubble_tcp_flags_total{family="IPv4",flag="SYN",source="ledger"} 22',
])

SCRAPE_2 = "\\n".join([
    "# TYPE hubble_flows_processed_total counter",
    'hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="Drop",verdict="DROPPED"} 8',
    'hubble_flows_processed_total{destination="ledger",protocol="TCP",source="ledger",subtype="",type="PolicyVerdict",verdict="FORWARDED"} 32',
    'hubble_drop_total{destination="ledger",protocol="TCP",reason="POLICY_DENIED",source="ledger"} 8',
    'hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source="ledger"} 24',
    'hubble_tcp_flags_total{family="IPv4",flag="SYN",source="ledger"} 40',
])

SCRAPE_LABELS_CTX_1 = "\\n".join([
    'hubble_flows_processed_total{destination_namespace="ledger",protocol="TCP",source_namespace="ledger",verdict="FORWARDED"} 10',
    'hubble_drop_total{destination_namespace="ledger",protocol="TCP",reason="POLICY_DENIED",source_namespace="ledger"} 4',
    'hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source_namespace="ledger"} 10',
    'hubble_tcp_flags_total{family="IPv4",flag="SYN",source_namespace="ledger"} 15',
])

SCRAPE_LABELS_CTX_2 = "\\n".join([
    'hubble_flows_processed_total{destination_namespace="ledger",protocol="TCP",source_namespace="ledger",verdict="FORWARDED"} 25',
    'hubble_drop_total{destination_namespace="ledger",protocol="TCP",reason="POLICY_DENIED",source_namespace="ledger"} 9',
    'hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode="",source_namespace="ledger"} 20',
    'hubble_tcp_flags_total{family="IPv4",flag="SYN",source_namespace="ledger"} 30',
])

SCRAPE_POD_CTX_1 = "\\n".join([
    'hubble_flows_processed_total{source="ledger/phoenix-web-abc",verdict="FORWARDED"} 10',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger/phoenix-web-abc"} 4',
    'hubble_dns_queries_total{qtypes="A",source="ledger/phoenix-web-abc"} 10',
    'hubble_tcp_flags_total{flag="SYN",source="ledger/phoenix-web-abc"} 15',
])

SCRAPE_POD_CTX_2 = "\\n".join([
    'hubble_flows_processed_total{source="ledger/phoenix-web-abc",verdict="FORWARDED"} 20',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger/phoenix-web-abc"} 8',
    'hubble_dns_queries_total{qtypes="A",source="ledger/phoenix-web-abc"} 20',
    'hubble_tcp_flags_total{flag="SYN",source="ledger/phoenix-web-abc"} 30',
])

SCRAPE_NO_CTX = "\\n".join([
    'hubble_flows_processed_total{protocol="TCP",verdict="FORWARDED"} 40',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED"} 10',
    'hubble_dns_queries_total{ips_returned="0",qtypes="A",rcode=""} 20',
    'hubble_tcp_flags_total{family="IPv4",flag="SYN"} 35',
])

SCRAPE_WRONG_NS = "\\n".join([
    'hubble_flows_processed_total{protocol="TCP",source="ledger-other",verdict="FORWARDED"} 40',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger-other"} 10',
    'hubble_dns_queries_total{qtypes="A",source="ledger-other"} 20',
    'hubble_tcp_flags_total{flag="SYN",source="ledger-other"} 35',
])

SCRAPE_NO_DNS_NO_TCP_1 = "\\n".join([
    'hubble_flows_processed_total{source="ledger",verdict="FORWARDED"} 10',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger"} 4',
])

SCRAPE_NO_DNS_NO_TCP_2 = "\\n".join([
    'hubble_flows_processed_total{source="ledger",verdict="FORWARDED"} 20',
    'hubble_drop_total{protocol="TCP",reason="POLICY_DENIED",source="ledger"} 8',
])


def deploy(name, ns, generation=2, replicas=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"replicas": replicas, "updatedReplicas": replicas, "availableReplicas": replicas},
    }


def svc(name, ns, app, ports):
    return {
        "metadata": meta(name, ns, nonce=False),
        "spec": {"type": "ClusterIP", "selector": {"app": app}, "ports": [{"port": p} for p in ports]},
    }


def cnp(name, ns, generation=1, nonce=True):
    return {"metadata": meta(name, ns, nonce=nonce, generation=generation)}


def ds(name, ready=1, desired=1, updated=1):
    return {
        "metadata": meta(name, "kube-system", nonce=False),
        "status": {"numberReady": ready, "desiredNumberScheduled": desired, "updatedNumberScheduled": updated},
    }


def cm(data):
    return {"metadata": meta("cilium-config", "kube-system", nonce=False), "data": data}


def node(name="kind-control-plane", ip="172.18.0.2"):
    return {
        "metadata": meta(name, nonce=False),
        "status": {"addresses": [{"type": "InternalIP", "address": ip}]},
    }


solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("wren", "deployments", "wren-scraper"): deploy("wren-scraper", "wren"),
    ("ledger", "ciliumnetworkpolicy", "api-ingress"): cnp("api-ingress", "ledger"),
    ("ledger", "ciliumnetworkpolicy", "web-dns-visibility"): cnp("web-dns-visibility", "ledger"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger", "phoenix-api", [8080, 9090]),
    ("_", "nodes", "kind-control-plane"): node(),
    ("kube-system", "daemonsets", "cilium"): ds("cilium"),
    ("kube-system", "daemonsets", "cilium-envoy"): ds("cilium-envoy"),
    ("kube-system", "configmaps", "cilium-config"): cm({
        "enable-hubble": "true",
        "hubble-metrics-server": ":9965",
        "hubble-metrics": METRICS_VAL,
    }),
}

logs = {
    ("ledger", "deploy_phoenix-web"): "2026-12-03T12:00:00Z api=200 legacy=000\n",
    ("wren", "deploy_wren-scraper"): "2026-12-03T12:00:00Z metrics=200\n",
}


def make_table(active_server=":9965", active_metrics=METRICS_VAL, pass1=SCRAPE_1, pass2=SCRAPE_2):
    rows = [
        "*cat /tmp/cilium/config-map/hubble-metrics-server*\t" + active_server,
        "*cat /tmp/cilium/config-map/hubble-metrics*\t" + active_metrics,
        "*pass1*9965/metrics*\t" + pass1,
        "*pass2*9965/metrics*\t" + pass2,
    ]
    return "\n".join(rows) + "\n"


T = make_table()

case(S, "the reference solution (sourceContext=namespace)", 0, "PASS: Hubble Prometheus metrics are served on :9965", solved, logs, table=T)
case(S, "labelsContext=source_namespace accepted", 0, "PASS:",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "true",
         "hubble-metrics-server": "0.0.0.0:9965",
         "hubble-metrics": "dns:labelsContext=source_namespace drop:labelsContext=source_namespace tcp:labelsContext=source_namespace flow:labelsContext=source_namespace",
     })}), logs, table=make_table(active_server="0.0.0.0:9965", pass1=SCRAPE_LABELS_CTX_1, pass2=SCRAPE_LABELS_CTX_2))
case(S, "sourceContext=pod accepted", 0, "PASS:",
     solved, logs, table=make_table(pass1=SCRAPE_POD_CTX_1, pass2=SCRAPE_POD_CTX_2))
case(S, "the start state (metrics server disabled)", 1, [
    "hubble-metrics-server must listen on port 9965",
    "hubble-metrics must be set",
    "running cilium-agent has not loaded hubble-metrics-server",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({"enable-hubble": "true"})}),
     {("ledger", "deploy_phoenix-web"): logs[("ledger", "deploy_phoenix-web")],
      ("wren", "deploy_wren-scraper"): "2026-12-03T12:00:00Z metrics=000\n"},
     table=make_table(active_server="", active_metrics="", pass1="!1", pass2="!1"))
case(S, "configmap patched without rolling ds/cilium", 1, [
    "running cilium-agent has not loaded hubble-metrics-server",
    "running cilium-agent has not loaded hubble-metrics",
], solved, {("ledger", "deploy_phoenix-web"): logs[("ledger", "deploy_phoenix-web")],
            ("wren", "deploy_wren-scraper"): "2026-12-03T12:00:00Z metrics=000\n"},
     table=make_table(active_server="", active_metrics="", pass1="!1", pass2="!1"))
case(S, "metrics server bound to 127.0.0.1:9965 rejected", 1, [
    "hubble-metrics-server must listen on port 9965 across all interfaces",
    "running cilium-agent has not loaded hubble-metrics-server",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({
    "enable-hubble": "true",
    "hubble-metrics-server": "127.0.0.1:9965",
    "hubble-metrics": METRICS_VAL,
})}), logs, table=make_table(active_server="127.0.0.1:9965", pass1="!1", pass2="!1"))
case(S, "wrong metrics port (:9966) rejected", 1, "hubble-metrics-server must listen on port 9965",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "true",
         "hubble-metrics-server": ":9966",
         "hubble-metrics": METRICS_VAL,
     })}), logs, table=make_table(active_server=":9966", pass1="!1", pass2="!1"))
case(S, "metrics enabled without namespace context rejected", 1, [
    "hubble_flows_processed_total is exported, but has no positive series labelled for source namespace ledger",
    "hubble_drop_total is exported, but has no positive POLICY_DENIED series labelled for source namespace ledger",
    "hubble_dns_queries_total is exported, but has no positive series labelled for source namespace ledger",
    "hubble_tcp_flags_total is exported, but has no positive series labelled for source namespace ledger",
], solved, logs, table=make_table(pass1=SCRAPE_NO_CTX, pass2=SCRAPE_NO_CTX))
case(S, "namespace prefix lookalike (ledger-other) does not match ledger", 1, [
    "hubble_flows_processed_total is exported, but has no positive series labelled for source namespace ledger",
    "hubble_drop_total is exported, but has no positive POLICY_DENIED series labelled for source namespace ledger",
], solved, logs, table=make_table(pass1=SCRAPE_WRONG_NS, pass2=SCRAPE_WRONG_NS))
case(S, "missing dns and tcp plugins rejected", 1, [
    "metric hubble_dns_queries_total is missing",
    "metric hubble_tcp_flags_total is missing",
], solved, logs, table=make_table(pass1=SCRAPE_NO_DNS_NO_TCP_1, pass2=SCRAPE_NO_DNS_NO_TCP_2))
case(S, "static forged metrics (no counter increment between scrapes)", 1,
     "hubble_flows_processed_total for ledger did not increase between live scrapes",
     solved, logs, table=make_table(pass1=SCRAPE_2, pass2=SCRAPE_2))
case(S, "wren-scraper not getting HTTP 200", 1,
     "wren-scraper in wren is not getting HTTP 200",
     solved, {("ledger", "deploy_phoenix-web"): logs[("ledger", "deploy_phoenix-web")],
              ("wren", "deploy_wren-scraper"): "2026-12-03T12:00:00Z metrics=000\n"}, table=T)
case(S, "scrape endpoint unreachable", 1,
     "could not scrape Hubble Prometheus metrics",
     solved, logs, table=make_table(pass1="!1", pass2="!1"))
case(S, "web-dns-visibility policy deleted", 1,
     "CiliumNetworkPolicy web-dns-visibility in ledger is missing",
     changed(solved, {"ledger/ciliumnetworkpolicy/web-dns-visibility": None}), logs, table=T)
case(S, "api-ingress policy modified", 1,
     "CiliumNetworkPolicy api-ingress in ledger was modified",
     changed(solved, {"ledger/ciliumnetworkpolicy/api-ingress": cnp("api-ingress", "ledger", generation=2)}), logs, table=T)
case(S, "extra policy added in ledger", 1,
     "unexpected extra network policies found in ledger",
     changed(solved, {"ledger/networkpolicies/extra": {"metadata": meta("extra", "ledger", nonce=False)}}), logs, table=T)
case(S, "wren-scraper Deployment edited", 1,
     "Deployment wren-scraper in wren was edited",
     changed(solved, {"wren/deployments/wren-scraper": deploy("wren-scraper", "wren", generation=3)}), logs, table=T)
case(S, "Service phoenix-api modified", 1,
     "Service phoenix-api in ledger was changed",
     changed(solved, {"ledger/services/phoenix-api": svc("phoenix-api", "ledger", "phoenix-api", [8080])}), logs, table=T)
case(S, "Cilium DaemonSet not ready", 1,
     "DaemonSet cilium in kube-system is not fully ready",
     changed(solved, {"kube-system/daemonsets/cilium": ds("cilium", ready=0)}), logs, table=T)
case(S, "enable-hubble turned off", 1,
     "must keep enable-hubble set to true",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "false",
         "hubble-metrics-server": ":9965",
         "hubble-metrics": METRICS_VAL,
     })}), logs, table=T)

sys.exit(summary())
