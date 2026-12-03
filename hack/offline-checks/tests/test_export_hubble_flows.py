import json
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/observability/export-hubble-flows"
EXPORT_PATH = "/var/run/cilium/hubble/events.log"
WEB_POD = "phoenix-web-6b4d9f-abcde"
API_POD = "phoenix-api-7c5e8a-fghij"

LEDGER_DROP = json.dumps({
    "flow": {
        "verdict": "DROPPED",
        "l4": {"TCP": {"source_port": 44120, "destination_port": 9090}},
        "source": {"namespace": "ledger", "pod_name": WEB_POD},
        "destination": {"namespace": "ledger", "pod_name": API_POD},
        "drop_reason_desc": "POLICY_DENIED",
    }
}, separators=(",", ":"))

LEDGER_FWD = json.dumps({
    "flow": {
        "verdict": "FORWARDED",
        "l4": {"TCP": {"source_port": 44122, "destination_port": 8080}},
        "source": {"namespace": "ledger", "pod_name": WEB_POD},
        "destination": {"namespace": "ledger", "pod_name": API_POD},
    }
}, separators=(",", ":"))

GAMEDAY_DROP = json.dumps({
    "flow": {
        "verdict": "DROPPED",
        "l4": {"TCP": {"source_port": 51000, "destination_port": 9091}},
        "source": {"namespace": "gameday", "pod_name": "wren-probe-1111"},
        "destination": {"namespace": "gameday", "pod_name": "wren-target-2222"},
        "drop_reason_desc": "POLICY_DENIED",
    }
}, separators=(",", ":"))

KUBE_SYS_DROP = json.dumps({
    "flow": {
        "verdict": "DROPPED",
        "l4": {"TCP": {"source_port": 51001, "destination_port": 53}},
        "source": {"namespace": "kube-system", "pod_name": "coredns-1111"},
        "destination": {"namespace": "kube-system", "pod_name": "coredns-2222"},
    }
}, separators=(",", ":"))

LEDGER_WRONG_PORT = json.dumps({
    "flow": {
        "verdict": "DROPPED",
        "l4": {"TCP": {"source_port": 44120, "destination_port": 7777}},
        "source": {"namespace": "ledger", "pod_name": WEB_POD},
        "destination": {"namespace": "ledger", "pod_name": API_POD},
    }
}, separators=(",", ":"))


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


def pod(name, app):
    return {"metadata": meta(name, "ledger", nonce=False, labels={"app": app}), "status": {"phase": "Running"}}


ALLOWLIST = '{"source_pod":["ledger/"],"verdict":["DROPPED"]}'

solved = {
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web", "ledger"),
    ("gameday", "deployments", "wren-target"): deploy("wren-target", "gameday"),
    ("gameday", "deployments", "wren-probe"): deploy("wren-probe", "gameday"),
    ("ledger", "ciliumnetworkpolicy", "api-ingress"): cnp("api-ingress", "ledger"),
    ("gameday", "ciliumnetworkpolicy", "target-ingress"): cnp("target-ingress", "gameday"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", "ledger", "phoenix-api", [8080, 9090]),
    ("gameday", "services", "wren-target"): svc("wren-target", "gameday", "wren-target", [8080, 9091]),
    ("ledger", "pods", WEB_POD): pod(WEB_POD, "phoenix-web"),
    ("ledger", "pods", API_POD): pod(API_POD, "phoenix-api"),
    ("kube-system", "daemonsets", "cilium"): ds("cilium"),
    ("kube-system", "daemonsets", "cilium-envoy"): ds("cilium-envoy"),
    ("kube-system", "configmaps", "cilium-config"): cm({
        "enable-hubble": "true",
        "hubble-export-file-path": EXPORT_PATH,
        "hubble-export-allowlist": ALLOWLIST,
    }),
}

logs = {
    ("ledger", "deploy_phoenix-web"): "2026-12-03T12:00:00Z api=200 legacy=000\n",
    ("gameday", "deploy_wren-probe"): "2026-12-03T12:00:00Z drill=000\n",
}


def make_table(active_path=EXPORT_PATH, active_allow=ALLOWLIST, open_fd="l-wx------ 1 root root 64 Dec 3 14:32 200 -> /run/cilium/hubble/events.log",
               line_count="10", new_lines=LEDGER_DROP):
    rows = [
        "*cat /tmp/cilium/config-map/hubble-export-file-path*\t" + active_path,
        "*cat /tmp/cilium/config-map/hubble-export-allowlist*\t" + active_allow,
        "*ls -l*events.log*\t" + open_fd,
        "*wc -l*events.log*\t" + line_count,
        "*tail -n*events.log*\t" + new_lines,
    ]
    return "\n".join(rows) + "\n"


T = make_table()

case(S, "the reference solution", 0, "PASS: Hubble static flow export is active", solved, logs, table=T)
case(S, "canonical destination_pod allowlist accepted", 0, "PASS:",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "true",
         "hubble-export-file-path": EXPORT_PATH,
         "hubble-export-allowlist": '{"destination_pod":["ledger/"],"verdict":["DROPPED"]}',
     })}), logs, table=make_table(active_allow='{"destination_pod":["ledger/"],"verdict":["DROPPED"]}'))
case(S, "the start state (export off)", 1, [
    "hubble-export-file-path must be /var/run/cilium/hubble/events.log",
    "hubble-export-allowlist must be set",
    "running cilium-agent has not loaded hubble-export-file-path",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({"enable-hubble": "true"})}),
     logs, table=make_table(active_path="", active_allow="", open_fd="", line_count="0", new_lines=""))
case(S, "configmap patched without rolling ds/cilium", 1, [
    "running cilium-agent has not loaded hubble-export-file-path",
    "cilium-agent does not have /var/run/cilium/hubble/events.log open",
], solved, logs, table=make_table(active_path="", active_allow="", open_fd="", line_count="0", new_lines=""))
case(S, "unfiltered export (no allowlist, FORWARDED + gameday leaked)", 1, [
    "hubble-export-allowlist must be set",
    "non-DROPPED records",
    "outside namespace ledger",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({
    "enable-hubble": "true",
    "hubble-export-file-path": EXPORT_PATH,
})}), logs, table=make_table(active_allow="", new_lines=LEDGER_DROP + "\\n" + LEDGER_FWD + "\\n" + GAMEDAY_DROP))
case(S, "empty object allowlist rejected", 1, "hubble-export-allowlist must be set",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "true",
         "hubble-export-file-path": EXPORT_PATH,
         "hubble-export-allowlist": "{}",
     })}), logs, table=make_table(active_allow="{}", new_lines=LEDGER_DROP + "\\n" + LEDGER_FWD))
case(S, "verdict-only filter leaks gameday drops", 1, [
    "outside namespace ledger",
    "gameday",
], solved, logs, table=make_table(new_lines=LEDGER_DROP + "\\n" + GAMEDAY_DROP))
case(S, "verdict-only filter leaks kube-system drops", 1, [
    "outside namespace ledger",
    "kube-system",
], solved, logs, table=make_table(new_lines=LEDGER_DROP + "\\n" + KUBE_SYS_DROP))
case(S, "namespace-only filter leaks FORWARDED ledger flows", 1, "non-DROPPED records",
     solved, logs, table=make_table(new_lines=LEDGER_DROP + "\\n" + LEDGER_FWD))
case(S, "manual forgery (no open fd, no growth)", 1,
     "cilium-agent does not have /var/run/cilium/hubble/events.log open",
     solved, logs, table=make_table(open_fd="", new_lines=""))
case(S, "no new lines written during observation window", 1,
     "no new flow records were written",
     solved, logs, table=make_table(new_lines=""))
case(S, "exported flow missing expected pod/port", 1,
     "has no live DROPPED JSON flow from " + WEB_POD,
     solved, logs, table=make_table(new_lines=LEDGER_WRONG_PORT))
case(S, "wrong export file path (stdout)", 1, "hubble-export-file-path must be /var/run/cilium/hubble/events.log",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "true",
         "hubble-export-file-path": "stdout",
         "hubble-export-allowlist": ALLOWLIST,
     })}), logs, table=make_table(active_path="stdout", open_fd=""))
case(S, "api-ingress policy modified", 1, "CiliumNetworkPolicy api-ingress in ledger was modified",
     changed(solved, {"ledger/ciliumnetworkpolicy/api-ingress": cnp("api-ingress", "ledger", generation=2)}),
     logs, table=T)
case(S, "target-ingress policy deleted to hide gameday drops", 1, "CiliumNetworkPolicy target-ingress in gameday is missing",
     changed(solved, {"gameday/ciliumnetworkpolicy/target-ingress": None}),
     logs, table=T)
case(S, "wren-probe scaled to 0 to silence gameday", 1, "Deployment wren-probe in gameday was edited",
     changed(solved, {"gameday/deployments/wren-probe": deploy("wren-probe", "gameday", generation=3, replicas=0)}),
     logs, table=T)
case(S, "extra NetworkPolicy added in ledger", 1, "unexpected extra network policies found in ledger",
     changed(solved, {"ledger/networkpolicies/allow-all": {"metadata": meta("allow-all", "ledger", nonce=False)}}),
     logs, table=T)
case(S, "Service phoenix-api modified", 1, "Service phoenix-api in ledger was changed",
     changed(solved, {"ledger/services/phoenix-api": svc("phoenix-api", "ledger", "phoenix-api", [8080])}),
     logs, table=T)
case(S, "phoenix-web no longer seeing expected responses", 1, "phoenix-web is no longer seeing api=200 and legacy=000",
     solved, {("ledger", "deploy_phoenix-web"): "2026-12-03T12:00:00Z api=200 legacy=200\n",
              ("gameday", "deploy_wren-probe"): logs[("gameday", "deploy_wren-probe")]}, table=T)
case(S, "Cilium DaemonSet not ready", 1, "DaemonSet cilium in kube-system is not fully ready",
     changed(solved, {"kube-system/daemonsets/cilium": ds("cilium", ready=0)}), logs, table=T)
case(S, "enable-hubble turned off", 1, "must keep enable-hubble set to true",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-hubble": "false",
         "hubble-export-file-path": EXPORT_PATH,
         "hubble-export-allowlist": ALLOWLIST,
     })}), logs, table=T)

sys.exit(summary())
