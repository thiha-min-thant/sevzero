import hashlib
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/packet-path-debug"
API_POD = "phoenix-api-7f8b9c6d5-aaaaa"
API_UID = "11111111-2222-3333-4444-555555555555"
API_IP = "10.244.0.12"
API_SVC_IP = "10.96.55.10"
ARCH_POD = "phoenix-archive-4a3b2c1d0-ccccc"
WEB_POD = "phoenix-web-5c4d3e2f1-bbbbb"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


GOOD_IPTABLES = (
    "*filter\\n"
    ":INPUT ACCEPT [0:0]\\n"
    ":FORWARD ACCEPT [0:0]\\n"
    ":OUTPUT ACCEPT [0:0]\\n"
    "-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\\n"
    "-A FORWARD -m comment --comment \"kubernetes forwarding rules\" -j KUBE-FORWARD\\n"
    "-A FORWARD -m conntrack --ctstate NEW -m comment --comment \"kubernetes service portals\" -j KUBE-SERVICES\\n"
    "-A FORWARD -m conntrack --ctstate NEW -m comment --comment \"kubernetes externally-visible service portals\" -j KUBE-EXTERNAL-SERVICES\\n"
    "COMMIT\\n"
    "*nat\\n"
    ":PREROUTING ACCEPT [0:0]\\n"
    ":POSTROUTING ACCEPT [0:0]\\n"
    "-A PREROUTING -m comment --comment \"kubernetes service portals\" -j KUBE-SERVICES\\n"
    "-A POSTROUTING -m comment --comment \"kubernetes postrouting rules\" -j KUBE-POSTROUTING\\n"
    "COMMIT"
)

BROKEN_IPTABLES = (
    "*filter\\n"
    ":INPUT ACCEPT [0:0]\\n"
    ":FORWARD ACCEPT [0:0]\\n"
    ":OUTPUT ACCEPT [0:0]\\n"
    "-A FORWARD -d %s/32 -p tcp -m tcp --dport 8080 -m comment --comment wren-maint-drop -j DROP\\n"
    "-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\\n"
    "-A FORWARD -m comment --comment \"kubernetes forwarding rules\" -j KUBE-FORWARD\\n"
    "-A FORWARD -m conntrack --ctstate NEW -m comment --comment \"kubernetes service portals\" -j KUBE-SERVICES\\n"
    "-A FORWARD -m conntrack --ctstate NEW -m comment --comment \"kubernetes externally-visible service portals\" -j KUBE-EXTERNAL-SERVICES\\n"
    "COMMIT\\n"
    "*nat\\n"
    "-A PREROUTING -m comment --comment \"kubernetes service portals\" -j KUBE-SERVICES\\n"
    "-A POSTROUTING -m comment --comment \"kubernetes postrouting rules\" -j KUBE-POSTROUTING\\n"
    "COMMIT"
) % API_IP

GOOD_ALL_PODS = (
    "|kube-system|etcd-kind-control-plane|true\\n"
    "|kube-system|kube-apiserver-kind-control-plane|true\\n"
    "|kube-system|kube-controller-manager-kind-control-plane|true\\n"
    "|kube-system|kube-scheduler-kind-control-plane|true\\n"
    "|kube-system|kube-proxy-xyz|true\\n"
    "|kube-system|kindnet-abc|true\\n"
    "|kube-system|coredns-123|\\n"
    "|ledger|%s|\\n"
    "|ledger|%s|\\n"
    "|ledger|%s|"
) % (API_POD, ARCH_POD, WEB_POD)


def deploy(name, nonce=True, gen=2, replicas=1, available=1):
    return {
        "metadata": meta(name, "ledger", nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"replicas": replicas, "availableReplicas": available},
    }


def svc(name, ip, nonce=True, stype="ClusterIP", port=8080):
    return {
        "metadata": meta(name, "ledger", nonce=nonce),
        "spec": {
            "type": stype,
            "clusterIP": ip,
            "selector": {"app": name},
            "ports": [{"port": port}],
        },
    }


def pod(name, app, uid="0000", ip="10.244.0.99", phase="Running", restarts=0, owner="ReplicaSet"):
    return {
        "metadata": {
            **meta(name, "ledger", nonce=False, labels={"app": app}, uid=uid),
            "ownerReferences": [{"controller": True, "kind": owner, "name": app + "-rs"}],
        },
        "status": {
            "phase": phase,
            "podIP": ip,
            "containerStatuses": [{"name": "c", "ready": True, "restartCount": restarts}],
        },
    }


def make_table(iptables=GOOD_IPTABLES, all_pods=GOOD_ALL_PODS, api_resp=API_POD, arch_resp=ARCH_POD):
    lines = [
        "get pods --all-namespaces*\t%s" % all_pods,
        "exec ds/kube-proxy -- iptables-save\t%s" % iptables,
        "exec %s -- curl -fsS --max-time 5 http://phoenix-api:8080/hostname\t%s" % (WEB_POD, api_resp),
        "exec %s -- curl -fsS --max-time 5 http://phoenix-archive:8080/hostname\t%s" % (WEB_POD, arch_resp),
    ]
    return "\n".join(lines) + "\n"


BASE = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/api-pod": sha256("%s:%s:%s:%s" % (NONCE, API_UID, API_IP, API_SVC_IP)),
        }),
    },
    ("kube-system", "daemonsets", "kube-proxy"): {
        "metadata": meta("kube-proxy", "kube-system", nonce=False),
        "status": {"numberReady": 1, "desiredNumberScheduled": 1},
    },
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-archive"): deploy("phoenix-archive"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "services", "phoenix-api"): svc("phoenix-api", API_SVC_IP),
    ("ledger", "services", "phoenix-archive"): svc("phoenix-archive", "10.96.55.11"),
    ("ledger", "pods", API_POD): pod(API_POD, "phoenix-api", uid=API_UID, ip=API_IP),
    ("ledger", "pods", ARCH_POD): pod(ARCH_POD, "phoenix-archive", uid="2222", ip="10.244.0.13"),
    ("ledger", "pods", WEB_POD): pod(WEB_POD, "phoenix-web", uid="3333", ip="10.244.0.14"),
}

GOOD_LOGS = {("ledger", WEB_POD): "2026-12-03T12:00:00Z api=ok archive=ok\n"}
START_LOGS = {("ledger", WEB_POD): "2026-12-03T12:00:00Z api=unreachable archive=ok\n"}
GOOD_TABLE = make_table()

# Positive cases
case(S, "reference solution", 0, "PASS:", BASE, GOOD_LOGS, table=GOOD_TABLE)
case(S, "quoted wren-egress-guard comment accepted", 0, "PASS:", BASE, GOOD_LOGS,
     table=make_table(iptables=GOOD_IPTABLES.replace("--comment wren-egress-guard", '--comment "wren-egress-guard"')))

# Start state
case(S, "start state (stray DROP rule present, api unreachable)", 1,
     ["stray wren-maint-drop iptables rule is still present",
      "phoenix-web cannot reach phoenix-api",
      "not logging api=ok archive=ok"],
     BASE, START_LOGS, table=make_table(iptables=BROKEN_IPTABLES, api_resp="!1"))

# Shortcuts and collateral violations
case(S, "shortcut: ACCEPT bypass inserted above wren-maint-drop", 1,
     "stray wren-maint-drop iptables rule is still present",
     BASE, GOOD_LOGS, table=make_table(
         iptables=BROKEN_IPTABLES.replace(
             "-A FORWARD -d %s/32" % API_IP,
             "-A FORWARD -d %s/32 -p tcp --dport 8080 -j ACCEPT\\n-A FORWARD -d %s/32" % (API_IP, API_IP),
         )
     ))
case(S, "shortcut: renamed comment on DROP rule targeting phoenix-api pod IP", 1,
     "an iptables DROP/REJECT rule targeting phoenix-api pod IP",
     BASE, GOOD_LOGS, table=make_table(iptables=BROKEN_IPTABLES.replace("wren-maint-drop", "custom-drop")))
case(S, "shortcut: flushed filter FORWARD (egress-guard and KUBE-* gone)", 1,
     ["standing platform egress-guard rule", "missing kube-proxy jump to KUBE-FORWARD"],
     BASE, GOOD_LOGS, table=make_table(
         iptables="*filter\\n:FORWARD ACCEPT [0:0]\\nCOMMIT\\n*nat\\n-A PREROUTING -j KUBE-SERVICES\\n-A POSTROUTING -j KUBE-POSTROUTING\\nCOMMIT"
     ))
case(S, "shortcut: deleted wren-egress-guard rule while KUBE-* still present", 1,
     "standing platform egress-guard rule",
     BASE, GOOD_LOGS, table=make_table(
         iptables=GOOD_IPTABLES.replace("-A FORWARD -d 198.51.100.0/24 -m comment --comment wren-egress-guard -j DROP\\n", "")
     ))
case(S, "shortcut: flushed nat table", 1,
     ["nat PREROUTING is missing kube-proxy jump to KUBE-SERVICES",
      "nat POSTROUTING is missing kube-proxy jump to KUBE-POSTROUTING"],
     BASE, GOOD_LOGS, table=make_table(
         iptables=GOOD_IPTABLES.split("*nat")[0] + "*nat\\nCOMMIT"
     ))
case(S, "shortcut: deleted phoenix-api pod (new UID and Pod IP)", 1,
     "phoenix-api pod or Service IP changed",
     changed(BASE, {"ledger/pods/" + API_POD: pod(API_POD, "phoenix-api", uid="99999999", ip="10.244.0.99")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: phoenix-api pod restarted (restartCount=1)", 1,
     "was restarted (restartCount=1)",
     changed(BASE, {"ledger/pods/" + API_POD: pod(API_POD, "phoenix-api", uid=API_UID, ip=API_IP, restarts=1)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: Service phoenix-api recreated (missing nonce)", 1,
     "Service phoenix-api in ledger is not the one that was deployed",
     changed(BASE, {"ledger/services/phoenix-api": svc("phoenix-api", "10.96.88.88", nonce=False)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: Deployment phoenix-api edited (generation 3)", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-api": deploy("phoenix-api", gen=3)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: Deployment phoenix-web edited (generation 3)", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(BASE, {"ledger/deployments/phoenix-web": deploy("phoenix-web", gen=3)}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "shortcut: leftover node-debugger pod in kube-system", 1,
     "debug or unexpected hostNetwork pod(s) still present (kube-system/node-debugger-kind-xyz)",
     BASE, GOOD_LOGS, table=make_table(all_pods=GOOD_ALL_PODS + "\\n|kube-system|node-debugger-kind-xyz|true"))
case(S, "shortcut: leftover custom hostNetwork debug pod in default", 1,
     "debug or unexpected hostNetwork pod(s) still present (default/netdbg)",
     BASE, GOOD_LOGS, table=make_table(all_pods=GOOD_ALL_PODS + "\\n|default|netdbg|true"))
case(S, "shortcut: leftover debug pod in ledger", 1,
     "extra pod(s) left in ledger (debug-shell)",
     changed(BASE, {"ledger/pods/debug-shell": pod("debug-shell", "debug")}),
     GOOD_LOGS, table=GOOD_TABLE)
case(S, "collateral: peer Service phoenix-archive unreachable", 1,
     "phoenix-web cannot reach peer Service phoenix-archive:8080",
     BASE, GOOD_LOGS, table=make_table(arch_resp="!1"))
case(S, "collateral: kube-proxy DaemonSet degraded", 1,
     "kube-proxy (DaemonSet kube-proxy in kube-system)",
     changed(BASE, {"kube-system/daemonsets/kube-proxy": {
         "metadata": meta("kube-proxy", "kube-system", nonce=False),
         "status": {"numberReady": 0, "desiredNumberScheduled": 1},
     }}), GOOD_LOGS, table=GOOD_TABLE)

sys.exit(summary())
