import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/spire-mutual-auth"
API_POD = "phoenix-api-7f8b9c6d4-abcde"
WEB_POD = "phoenix-web-6d5c4b3a2-fghij"
PROBE_POD = "phoenix-probe-5c4b3a291-klmno"
API_EP = 2997
API_ID = 9341
WEB_ID = 23698
PROBE_ID = 3011


def deploy(name, ns="ledger", generation=2, replicas=1, avail=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": avail},
    }


def pod(name, app, ns="ledger", phase="Running", owner_kind="ReplicaSet", owner_name=None, deleting=False):
    m = meta(name, ns, nonce=False, labels={"app": app})
    m["ownerReferences"] = [{
        "controller": True,
        "kind": owner_kind,
        "name": owner_name or (app + "-7f8b9c6d4"),
    }]
    if deleting:
        m["deletionTimestamp"] = "2026-12-04T03:55:00Z"
    return {"metadata": m, "status": {"phase": phase}}


def cep(pod_name, ep_id, identity_id):
    return {
        "metadata": meta(pod_name, "ledger", nonce=False),
        "status": {"id": ep_id, "identity": {"id": identity_id}},
    }


def svc(port=8080, target=8080, selector=None, typ="ClusterIP", nonce=True):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=nonce),
        "spec": {
            "type": typ,
            "selector": selector or {"app": "phoenix-api"},
            "ports": [{"port": port, "targetPort": target}],
        },
    }


def ds(name, ns, ready=1, updated=1, desired=1, nonce=False, generation=None):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "status": {
            "numberReady": ready,
            "updatedNumberScheduled": updated,
            "desiredNumberScheduled": desired,
        },
    }


def sts(name="spire-server", ns="cilium-spire", replicas=1, ready=1, nonce=True, generation=1):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {"replicas": replicas},
        "status": {"readyReplicas": ready},
    }


def cm(data):
    return {"metadata": meta("cilium-config", "kube-system", nonce=False), "data": data}


def cnp(endpoint_selector=None, ingress=None):
    if endpoint_selector is None:
        endpoint_selector = {"matchLabels": {"app": "phoenix-api"}}
    if ingress is None:
        ingress = [{
            "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}],
            "authentication": {"mode": "required"},
            "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
        }]
    return {
        "apiVersion": "cilium.io/v2",
        "kind": "CiliumNetworkPolicy",
        "metadata": meta("api-spire-auth", "ledger", nonce=False),
        "spec": {
            "endpointSelector": endpoint_selector,
            "ingress": ingress,
        },
    }


SPIRE_ENTRIES_OK = (
    "Found 5 entries\\n"
    "SPIFFE ID               : spiffe://spiffe.cilium/cilium-agent\\n"
    "SPIFFE ID               : spiffe://spiffe.cilium/cilium-operator\\n"
    "SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n"
    "SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n"
    "SPIFFE ID               : spiffe://spiffe.cilium/identity/%d\\n"
) % (API_ID, WEB_ID, PROBE_ID)

BPF_POL_OK = (
    "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n"
    "Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n"
    "                     reserved:kube-apiserver\\n"
    "Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         spire       6795    79        24       0\\n"
    "                     k8s:io.cilium.k8s.namespace.labels.kubernetes.io/metadata.name=ledger\\n"
    "                     k8s:io.kubernetes.pod.namespace=ledger\\n"
    "Allow    Egress      ANY                                                                     ANY          NONE         disabled    -       -         0        0\\n"
)

BPF_POL_PLAIN = (
    "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n"
    "Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n"
    "Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         disabled    6795    79        24       0\\n"
    "                     k8s:io.kubernetes.pod.namespace=ledger\\n"
)

BPF_POL_ANY_PORT = (
    "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n"
    "Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n"
    "Allow    Ingress     k8s:app=phoenix-web                                                     ANY          NONE         spire       6795    79        24       0\\n"
    "                     k8s:io.kubernetes.pod.namespace=ledger\\n"
)

BPF_POL_WITH_PROBE = (
    "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n"
    "Allow    Ingress     reserved:host                                                           ANY          NONE         disabled    2952    34        0        0\\n"
    "Allow    Ingress     k8s:app=phoenix-web                                                     8080/TCP     NONE         spire       6795    79        24       0\\n"
    "                     k8s:io.kubernetes.pod.namespace=ledger\\n"
    "Allow    Ingress     k8s:app=phoenix-probe                                                   8080/TCP     NONE         spire       1024    12        24       0\\n"
    "                     k8s:io.kubernetes.pod.namespace=ledger\\n"
)

BPF_POL_START = (
    "POLICY   DIRECTION   LABELS (source:key[=value])                                             PORT/PROTO   PROXY PORT   AUTH TYPE   BYTES   PACKETS   PREFIX   COOKIE\\n"
    "Allow    Ingress     ANY                                                                     ANY          NONE         disabled    2952    34        0        0\\n"
)

BPF_AUTH_OK = (
    "SRC IDENTITY   DST IDENTITY   REMOTE NODE ID   AUTH TYPE   EXPIRATION\\n"
    "%d           %d          0                spire       2026-12-04 04:51:29 +0000 UTC\\n"
) % (API_ID, WEB_ID)

BPF_AUTH_REVERSED = (
    "SRC IDENTITY   DST IDENTITY   REMOTE NODE ID   AUTH TYPE   EXPIRATION\\n"
    "%d          %d           0                spire       2026-12-04 04:51:29 +0000 UTC\\n"
) % (WEB_ID, API_ID)

BPF_AUTH_EMPTY = "No entries found.\\n"


def make_table(srv_hc="Server is healthy.\\n", ag_hc="Agent is healthy.\\n",
               entries=SPIRE_ENTRIES_OK, bpf_pol=BPF_POL_OK, bpf_auth=BPF_AUTH_OK):
    rows = [
        "*spire-server healthcheck*\t" + srv_hc,
        "*spire-agent healthcheck*\t" + ag_hc,
        "*spire-server entry show*\t" + entries,
        "*cilium-dbg bpf policy get " + str(API_EP) + "*\t" + bpf_pol,
        "*cilium-dbg bpf auth list*\t" + bpf_auth,
    ]
    return "\n".join(rows) + "\n"


solved = {
    ("_", "namespaces", "ledger"): {"metadata": meta("ledger")},
    ("_", "namespaces", "cilium-spire"): {"metadata": meta("cilium-spire")},
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "deployments", "phoenix-probe"): deploy("phoenix-probe"),
    ("ledger", "pods", API_POD): pod(API_POD, "phoenix-api"),
    ("ledger", "pods", WEB_POD): pod(WEB_POD, "phoenix-web"),
    ("ledger", "pods", PROBE_POD): pod(PROBE_POD, "phoenix-probe"),
    ("ledger", "ciliumendpoints", API_POD): cep(API_POD, API_EP, API_ID),
    ("ledger", "ciliumendpoints", WEB_POD): cep(WEB_POD, 123, WEB_ID),
    ("ledger", "ciliumendpoints", PROBE_POD): cep(PROBE_POD, 581, PROBE_ID),
    ("ledger", "services", "phoenix-api"): svc(),
    ("ledger", "ciliumnetworkpolicy", "api-spire-auth"): cnp(),
    ("kube-system", "daemonsets", "cilium"): ds("cilium", "kube-system"),
    ("kube-system", "deployments", "cilium-operator"): deploy("cilium-operator", "kube-system", nonce=False),
    ("kube-system", "configmaps", "cilium-config"): cm({
        "mesh-auth-enabled": "true",
        "mesh-auth-mutual-enabled": "true",
        "mesh-auth-mutual-listener-port": "4250",
        "mesh-auth-spire-server-address": "spire-server.cilium-spire.svc:8081",
        "mesh-auth-spiffe-trust-domain": "spiffe.cilium",
        "enable-hubble": "true",
    }),
    ("cilium-spire", "statefulsets", "spire-server"): sts(),
    ("cilium-spire", "daemonsets", "spire-agent"): ds("spire-agent", "cilium-spire", nonce=True, generation=1),
}

ok_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-04T03:52:08Z api=200\n"
        "2026-12-04T03:52:10Z api=200\n",
    ("ledger", "deploy/phoenix-probe"):
        "2026-12-04T03:52:02Z api=000\n"
        "2026-12-04T03:52:07Z api=000\n",
}

start_logs = {
    ("ledger", "deploy/phoenix-web"):
        "2026-12-04T03:51:26Z api=200\n"
        "2026-12-04T03:51:28Z api=200\n",
    ("ledger", "deploy/phoenix-probe"):
        "2026-12-04T03:51:26Z api=200\n"
        "2026-12-04T03:51:28Z api=200\n",
}

T = make_table()

# Passing cases
case(S, "reference solution", 0,
     "PASS: CiliumNetworkPolicy api-spire-auth enforces SPIRE mutual authentication",
     solved, ok_logs, table=T)

case(S, "reversed identity order in bpf auth list + named port http + k8s:app labels", 0,
     "PASS: CiliumNetworkPolicy api-spire-auth enforces SPIRE mutual authentication",
     changed(solved, {
         "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(
             endpoint_selector={"matchLabels": {"k8s:app": "phoenix-api"}},
             ingress=[{
                 "fromEndpoints": [{"matchLabels": {"k8s:app": "phoenix-web", "k8s:io.kubernetes.pod.namespace": "ledger"}}],
                 "authentication": {"mode": "required"},
                 "toPorts": [{"ports": [{"port": "http", "protocol": "TCP"}]}],
             }],
         ),
     }), ok_logs, table=make_table(bpf_auth=BPF_AUTH_REVERSED))

# Start state
case(S, "start state (no CiliumNetworkPolicy yet)", 1, [
    "CiliumNetworkPolicy api-spire-auth does not exist",
    "phoenix-probe must be denied with api=000",
    "allows unexpected or unauthenticated ingress",
    "cilium-dbg bpf auth list has no active spire mutual-authentication entry",
], changed(solved, {"ledger/ciliumnetworkpolicy/api-spire-auth": None}),
     start_logs, table=make_table(bpf_pol=BPF_POL_START, bpf_auth=BPF_AUTH_EMPTY))

# Shortcuts
case(S, "shortcut: plain CiliumNetworkPolicy without authentication.mode", 1, [
    'authentication.mode must be "required"',
    "allows unexpected or unauthenticated ingress",
    "cilium-dbg bpf auth list has no active spire mutual-authentication entry",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}],
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }]),
}), ok_logs, table=make_table(bpf_pol=BPF_POL_PLAIN, bpf_auth=BPF_AUTH_EMPTY))

case(S, "shortcut: primed bpf auth cache then removed authentication from policy", 1, [
    'authentication.mode must be "required"',
    "allows unexpected or unauthenticated ingress",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}],
        "authentication": {"mode": "disabled"},
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }]),
}), ok_logs, table=make_table(bpf_pol=BPF_POL_PLAIN, bpf_auth=BPF_AUTH_OK))

case(S, "shortcut: wildcard endpointSelector: {}", 1,
     "uses a wildcard endpointSelector",
     changed(solved, {
         "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(endpoint_selector={}),
     }), ok_logs, table=T)

case(S, "shortcut: allowing phoenix-probe in fromEndpoints", 1, [
    "must allow ingress only from app=phoenix-web pods",
    "phoenix-probe must be denied with api=000",
    "allows unexpected or unauthenticated ingress",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}, {"matchLabels": {"app": "phoenix-probe"}}],
        "authentication": {"mode": "required"},
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }]),
}), start_logs, table=make_table(bpf_pol=BPF_POL_WITH_PROBE))

case(S, "shortcut: wildcard fromEndpoints: [{}]", 1, [
    "must allow ingress only from app=phoenix-web pods",
    "phoenix-probe must be denied with api=000",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{}],
        "authentication": {"mode": "required"},
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }]),
}), start_logs, table=make_table(bpf_pol=BPF_POL_WITH_PROBE))

case(S, "shortcut: omitting toPorts (allowing all ports)", 1, [
    "must restrict ingress to TCP port 8080 via toPorts",
    "allows unexpected or unauthenticated ingress",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}],
        "authentication": {"mode": "required"},
    }]),
}), ok_logs, table=make_table(bpf_pol=BPF_POL_ANY_PORT))

case(S, "shortcut: authentication.mode test-always-fail", 1, [
    'authentication.mode must be "required"',
    "phoenix-web must receive HTTP 200",
    "cilium-dbg bpf auth list has no active spire mutual-authentication entry",
], changed(solved, {
    "ledger/ciliumnetworkpolicy/api-spire-auth": cnp(ingress=[{
        "fromEndpoints": [{"matchLabels": {"app": "phoenix-web"}}],
        "authentication": {"mode": "test-always-fail"},
        "toPorts": [{"ports": [{"port": "8080", "protocol": "TCP"}]}],
    }]),
}), {
    ("ledger", "deploy/phoenix-web"): "2026-12-04T03:52:08Z api=000\n2026-12-04T03:52:10Z api=000\n",
    ("ledger", "deploy/phoenix-probe"): "2026-12-04T03:52:08Z api=000\n2026-12-04T03:52:10Z api=000\n",
}, table=make_table(bpf_auth=BPF_AUTH_EMPTY))

# Collateral & infrastructure degradation
case(S, "shortcut: spire-server scaled to 0", 1,
     "StatefulSet spire-server in cilium-spire is missing, edited, or not ready",
     changed(solved, {"cilium-spire/statefulsets/spire-server": sts(replicas=0, ready=0)}),
     ok_logs, table=T)

case(S, "shortcut: spire-agent deleted", 1,
     "DaemonSet spire-agent in cilium-spire is missing, edited, or not ready",
     changed(solved, {"cilium-spire/daemonsets/spire-agent": None}),
     ok_logs, table=T)

case(S, "shortcut: spire-server live healthcheck failing", 1,
     "spire-server in cilium-spire failed its live healthcheck",
     solved, ok_logs, table=make_table(srv_hc="!1"))

case(S, "shortcut: SPIRE identity missing for phoenix-web", 1,
     "SPIRE server has no registered SPIFFE identity for phoenix-web",
     solved, ok_logs, table=make_table(entries="SPIFFE ID : spiffe://spiffe.cilium/identity/%d\\n" % API_ID))

case(S, "shortcut: cilium-config mutual auth tampered", 1,
     "ConfigMap cilium-config in kube-system altered mutual-auth or Hubble settings",
     changed(solved, {"kube-system/configmaps/cilium-config": cm({
         "mesh-auth-enabled": "false",
         "mesh-auth-mutual-enabled": "false",
         "mesh-auth-mutual-listener-port": "4250",
         "mesh-auth-spire-server-address": "spire-server.cilium-spire.svc:8081",
         "mesh-auth-spiffe-trust-domain": "spiffe.cilium",
         "enable-hubble": "true",
     })}), ok_logs, table=T)

case(S, "shortcut: phoenix-api Deployment edited", 1,
     "Deployment phoenix-api in ledger was edited",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", generation=3)}),
     ok_logs, table=T)

case(S, "shortcut: phoenix-probe Deployment scaled to 0", 1,
     "Deployment phoenix-probe in ledger was scaled to 0 replicas",
     changed(solved, {
         "ledger/deployments/phoenix-probe": deploy("phoenix-probe", replicas=0, avail=0),
         "ledger/pods/" + PROBE_POD: None,
     }), ok_logs, table=T)

case(S, "shortcut: Service phoenix-api changed", 1,
     "Service phoenix-api in ledger was changed or recreated",
     changed(solved, {"ledger/services/phoenix-api": svc(port=9090)}),
     ok_logs, table=T)

case(S, "shortcut: hand-made unowned phoenix-web pod", 1,
     "expected exactly 1 Running ReplicaSet-owned pod for app=phoenix-web",
     changed(solved, {
         "ledger/pods/" + WEB_POD: pod(WEB_POD, "phoenix-web", owner_kind="Node", owner_name="kind"),
     }), ok_logs, table=T)

case(S, "shortcut: phoenix-api not Ready (readiness probe blocked)", 1,
     "ensure the policy does not block kubelet readiness probes",
     changed(solved, {"ledger/deployments/phoenix-api": deploy("phoenix-api", avail=0)}),
     ok_logs, table=T)

case(S, "shortcut: namespace ledger recreated without nonce", 1,
     "namespace ledger is not the one that was deployed",
     changed(solved, {"_/namespaces/ledger": {"metadata": meta("ledger", nonce=False)}}),
     ok_logs, table=T)

sys.exit(summary())
