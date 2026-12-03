import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/wireguard-between-nodes"
CP = "sev-test-control-plane"
W1 = "sev-test-worker"
W2 = "sev-test-worker2"
CP_POD = "cilium-cp001"
W1_POD = "cilium-w1001"
W2_POD = "cilium-w2001"


def h(name):
    return hashlib.sha256(("%s:%s" % (NONCE, name)).encode()).hexdigest()


def node(name):
    return {"metadata": meta(name, nonce=False)}


def deploy(name, ns="ledger", generation=2, replicas=1, avail=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": avail},
    }


def pod(name, ns, app, node_name, label_key="app"):
    return {
        "metadata": meta(name, ns, nonce=False, labels={label_key: app}),
        "spec": {"nodeName": node_name},
    }


def svc(name="phoenix-api", port=8080, target=8080, selector=None, typ="ClusterIP", nonce=True):
    return {
        "metadata": meta(name, "ledger", nonce=nonce),
        "spec": {
            "type": typ,
            "selector": selector or {"app": name},
            "ports": [{"port": port, "targetPort": target}],
        },
    }


def ds(ready=3, updated=3, desired=3):
    return {
        "metadata": meta("cilium", "kube-system", nonce=False),
        "status": {
            "numberReady": ready,
            "updatedNumberScheduled": updated,
            "desiredNumberScheduled": desired,
        },
    }


def cm(data):
    return {"metadata": meta("cilium-config", "kube-system", nonce=False), "data": data}


WG_OK = (
    "Encryption: Wireguard                 \\n"
    "Interface: cilium_wg0\\n"
    "\\tPublic key: SFTHaURyymAh61yY+89Bumx4Yl7Ek0HYm2mSxyE/ozQ=\\n"
    "\\tNumber of peers: 2\\n"
)
WG_ONE_PEER = (
    "Encryption: Wireguard                 \\n"
    "Interface: cilium_wg0\\n"
    "\\tPublic key: SFTHaURyymAh61yY+89Bumx4Yl7Ek0HYm2mSxyE/ozQ=\\n"
    "\\tNumber of peers: 1\\n"
)
ENC_DISABLED = "Encryption: Disabled                  \\n"
ENC_IPSEC = "Encryption: IPsec                     \\n"

ST_WORKER_EN = "Encryption:              Wireguard       [NodeEncryption: Enabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
ST_WORKER_DIS = "Encryption:              Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
ST_CP_OPT = "Encryption:              Wireguard       [NodeEncryption: OptedOut, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
ST_CP_EN = "Encryption:              Wireguard       [NodeEncryption: Enabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"
ST_CP_DIS = "Encryption:              Wireguard       [NodeEncryption: Disabled, cilium_wg0 (Port: 51871, Peers: 2)]\\n"


def make_table(cp_enc=WG_OK, w1_enc=WG_OK, w2_enc=WG_OK,
               cp_st=ST_CP_OPT, w1_st=ST_WORKER_EN, w2_st=ST_WORKER_EN,
               tx1="100", tx2="124", rx1="80", rx2="105"):
    rows = [
        "*exec " + CP_POD + "*cilium-dbg encrypt status*\t" + cp_enc,
        "*exec " + W1_POD + "*cilium-dbg encrypt status*\t" + w1_enc,
        "*exec " + W2_POD + "*cilium-dbg encrypt status*\t" + w2_enc,
        "*exec " + CP_POD + "*cilium-dbg status*\t" + cp_st,
        "*exec " + W1_POD + "*cilium-dbg status*\t" + w1_st,
        "*exec " + W2_POD + "*cilium-dbg status*\t" + w2_st,
        "*exec " + W1_POD + "*pass1*tx_packets*\t" + tx1,
        "*exec " + W1_POD + "*pass2*tx_packets*\t" + tx2,
        "*exec " + W2_POD + "*pass1*rx_packets*\t" + rx1,
        "*exec " + W2_POD + "*pass2*rx_packets*\t" + rx2,
    ]
    return "\n".join(rows) + "\n"


solved = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta("ledger", annotations={
            "ledger.internal/cp-node": h(CP),
            "ledger.internal/web-node": h(W1),
            "ledger.internal/api-node": h(W2),
        }),
    },
    ("_", "nodes", CP): node(CP),
    ("_", "nodes", W1): node(W1),
    ("_", "nodes", W2): node(W2),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "services", "phoenix-api"): svc(),
    ("ledger", "pods", "phoenix-web-a"): pod("phoenix-web-a", "ledger", "phoenix-web", W1),
    ("ledger", "pods", "phoenix-api-a"): pod("phoenix-api-a", "ledger", "phoenix-api", W2),
    ("kube-system", "pods", CP_POD): pod(CP_POD, "kube-system", "cilium", CP, label_key="k8s-app"),
    ("kube-system", "pods", W1_POD): pod(W1_POD, "kube-system", "cilium", W1, label_key="k8s-app"),
    ("kube-system", "pods", W2_POD): pod(W2_POD, "kube-system", "cilium", W2, label_key="k8s-app"),
    ("kube-system", "daemonsets", "cilium"): ds(),
    ("kube-system", "deployments", "cilium-operator"): deploy("cilium-operator", "kube-system", nonce=False),
    ("kube-system", "configmaps", "cilium-config"): cm({
        "enable-wireguard": "true",
        "encrypt-node": "true",
        "enable-hubble": "true",
        "ipam": "kubernetes",
        "routing-mode": "tunnel",
    }),
}

ok_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T16:00:00Z api=ok(phoenix-api-7455db4b5-abcde)\n"
        "2026-12-03T16:00:02Z api=ok(phoenix-api-7455db4b5-abcde)\n",
}
fail_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-03T16:00:00Z api=unreachable\n"
        "2026-12-03T16:00:02Z api=unreachable\n",
}

T = make_table()

case(S, "the reference solution (control-plane OptedOut, workers Enabled)", 0,
     "PASS: Cilium WireGuard and node-to-node encryption are active on cilium_wg0", solved, ok_logs, table=T)

case(S, "control-plane NodeEncryption Enabled also accepted", 0,
     "PASS: Cilium WireGuard and node-to-node encryption are active",
     solved, ok_logs, table=make_table(cp_st=ST_CP_EN))

case(S, "start state (encryption disabled)", 1, [
    'must set enable-wireguard to "true"',
    'must set encrypt-node to "true"',
    "still reports Encryption: Disabled",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({
    "enable-hubble": "true", "ipam": "kubernetes", "routing-mode": "tunnel",
})}), ok_logs, table=make_table(cp_enc=ENC_DISABLED, w1_enc=ENC_DISABLED, w2_enc=ENC_DISABLED))

case(S, "cilium-config patched without rolling ds/cilium", 1,
     "still reports Encryption: Disabled; roll DaemonSet cilium",
     solved, ok_logs, table=make_table(cp_enc=ENC_DISABLED, w1_enc=ENC_DISABLED, w2_enc=ENC_DISABLED))

case(S, "enable-wireguard only without encrypt-node", 1, [
    'must set encrypt-node to "true"',
    "does not have node-to-node encryption active",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({
    "enable-wireguard": "true",
    "enable-hubble": "true",
    "ipam": "kubernetes",
    "routing-mode": "tunnel",
})}), ok_logs, table=make_table(cp_st=ST_CP_DIS, w1_st=ST_WORKER_DIS, w2_st=ST_WORKER_DIS))

case(S, "encrypt-node set in ConfigMap but ds/cilium not rolled yet", 1,
     "does not have node-to-node encryption active",
     solved, ok_logs, table=make_table(cp_st=ST_CP_DIS, w1_st=ST_WORKER_DIS, w2_st=ST_WORKER_DIS))

case(S, "IPsec enabled instead of WireGuard", 1, [
    "enables IPsec (enable-ipsec=true)",
    "reports Encryption: IPsec; expected Wireguard",
], changed(solved, {"kube-system/configmaps/cilium-config": cm({
    "enable-ipsec": "true",
    "enable-hubble": "true",
    "ipam": "kubernetes",
    "routing-mode": "tunnel",
})}), ok_logs, table=make_table(cp_enc=ENC_IPSEC, w1_enc=ENC_IPSEC, w2_enc=ENC_IPSEC))

case(S, "zTunnel enabled instead of WireGuard", 1,
     "enables zTunnel (enable-ztunnel=true)",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-wireguard": "true",
         "encrypt-node": "true",
         "enable-ztunnel": "true",
         "enable-hubble": "true",
         "ipam": "kubernetes",
         "routing-mode": "tunnel",
     })}), ok_logs, table=T)

case(S, "incomplete WireGuard peering (only 1 peer)", 1,
     "has 1 WireGuard peer(s); expected at least 2",
     solved, ok_logs, table=make_table(w1_enc=WG_ONE_PEER))

case(S, "cilium_wg0 counters frozen (traffic not traversing WireGuard)", 1,
     "cilium_wg0 packet counters did not advance across nodes",
     solved, ok_logs, table=make_table(tx1="100", tx2="100", rx1="80", rx2="80"))

case(S, "phoenix-web moved onto phoenix-api's worker node", 1,
     "pod app=phoenix-web in ledger must stay running on " + W1,
     changed(solved, {"ledger/pods/phoenix-web-a": pod("phoenix-web-a", "ledger", "phoenix-web", W2)}),
     ok_logs, table=T)

case(S, "phoenix-web Deployment edited", 1,
     "Deployment phoenix-web in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-web": deploy("phoenix-web", generation=3)}),
     ok_logs, table=T)

case(S, "phoenix-api Deployment edited", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", generation=3)}),
     ok_logs, table=T)

case(S, "Service phoenix-api modified", 1,
     "Service phoenix-api in ledger was changed or recreated",
     changed(solved, {"ledger/services/phoenix-api": svc(port=9090)}),
     ok_logs, table=T)

case(S, "phoenix-web cross-node traffic failing", 1,
     "is not receiving healthy cross-node answers from phoenix-api",
     solved, fail_logs, table=T)

case(S, "ds/cilium rollout incomplete (2/3 ready)", 1,
     "DaemonSet cilium in kube-system is not fully rolled out and ready",
     changed(solved, {"kube-system/daemonsets/cilium": ds(ready=2, updated=2, desired=3)}),
     ok_logs, table=T)

case(S, "cilium-operator unavailable", 1,
     "Deployment cilium-operator in kube-system has 0 available replicas",
     changed(solved, {"kube-system/deployments/cilium-operator": deploy("cilium-operator", "kube-system", avail=0, nonce=False)}),
     ok_logs, table=T)

case(S, "existing cilium-config settings altered (Hubble disabled)", 1,
     "altered existing CNI settings",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "enable-wireguard": "true",
         "encrypt-node": "true",
         "enable-hubble": "false",
         "ipam": "kubernetes",
         "routing-mode": "tunnel",
     })}), ok_logs, table=T)

case(S, "namespace ledger recreated without nonce", 1,
     "namespace ledger or the cluster nodes are not the ones that were deployed",
     changed(solved, {"_/namespaces/ledger": {"metadata": meta("ledger", nonce=False)}}),
     ok_logs, table=T)

sys.exit(summary())
