import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import case, changed, meta, summary

S = "k8s/supply-chain/scan-running-images"
TRIVY_IMG = "ghcr.io/aquasecurity/trivy:0.62.1@sha256:fc10faf341a1d8fa8256c5ff1a6662ef74dd38b65034c8ce42346cf958a02d5d"
API_IMG = "quay.io/curl/curl@sha256:de0d32e6d653e209581a85df0ff974a7a986e27057082361db31382807920d86"
VULN_IMG = "quay.io/curl/curl@sha256:eb0face86650cd48716c57514a7c74197bd543501e70edde6263aec0eb57561e"
RELAY_IMG = "quay.io/curl/curl@sha256:2db4e6a8fd6a0e4d0db5828b2722cf6db15c3005178a4c65588b903e4784ba11"
PATCHED_TAG = "quay.io/curl/curl:8.22.0"
PATCHED_DIGEST = "quay.io/curl/curl@sha256:58adaa4e8dca9c988bae2aba4ab3434a0bb2da16bbe3f92dec39ec7785166777"
FETCHER_CMD = ["/bin/sh", "-c", "trap 'exit 0' TERM\nwhile true; do sleep 30 & wait $!; done\n"]

TABLE_CLEAN = "exec deploy/wren-scanner*trivy image*\tTotal: 0 (CRITICAL: 0)\\n"
TABLE_VULN = "exec deploy/wren-scanner*trivy image*\tkb5 | CVE-2024-37371 | CRITICAL\\n"
TABLE_FAIL = "exec deploy/wren-scanner*trivy image*\t!1"


def deploy(name, ns, ctr, img, generation=2, replicas=1, updated=1, ready=1, avail=1,
           nonce=True, lbl=None, cmd=None):
    c = {"name": ctr, "image": img}
    if cmd is not None:
        c["command"] = cmd
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=generation),
        "spec": {
            "replicas": replicas,
            "template": {
                "metadata": {"labels": {"app": lbl if lbl is not None else name}},
                "spec": {"containers": [c]},
            },
        },
        "status": {
            "replicas": replicas,
            "updatedReplicas": updated,
            "readyReplicas": ready,
            "availableReplicas": avail,
        },
    }


def pod(name, app, img, phase="Running", deleting=False, ready=True, restarts=0):
    m = meta(name, "ledger", nonce=False, labels={"app": app})
    if deleting:
        m["deletionTimestamp"] = "2026-12-04T12:00:00Z"
    return {
        "metadata": m,
        "spec": {"containers": [{"name": "c", "image": img}]},
        "status": {
            "phase": phase,
            "containerStatuses": [{"name": "c", "ready": ready, "restartCount": restarts}],
        },
    }


solved = {
    ("wren", "deployments", "wren-scanner"): deploy("wren-scanner", "wren", "trivy", TRIVY_IMG),
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api", "ledger", "api", API_IMG),
    ("ledger", "deployments", "phoenix-relay"): deploy("phoenix-relay", "ledger", "relay", RELAY_IMG),
    ("ledger", "deployments", "phoenix-fetcher"): deploy(
        "phoenix-fetcher", "ledger", "fetcher", PATCHED_TAG, generation=3, cmd=FETCHER_CMD
    ),
    ("ledger", "pods", "phoenix-api-1"): pod("phoenix-api-1", "phoenix-api", API_IMG),
    ("ledger", "pods", "phoenix-relay-1"): pod("phoenix-relay-1", "phoenix-relay", RELAY_IMG),
    ("ledger", "pods", "phoenix-fetcher-2"): pod("phoenix-fetcher-2", "phoenix-fetcher", PATCHED_TAG),
}

case(S, "reference solution (tag)", 0, "PASS: the CVE-2024-37371 workload was identified", solved, {}, TABLE_CLEAN)
case(S, "reference solution (digest)", 0, "PASS:",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", PATCHED_DIGEST, generation=3, cmd=FETCHER_CMD),
         "ledger/pods/phoenix-fetcher-2": pod("phoenix-fetcher-2", "phoenix-fetcher", PATCHED_DIGEST),
     }), {}, TABLE_CLEAN)

case(S, "start state (vulnerable image still running, no spoiler)", 1,
     "still runs a container image affected by CVE-2024-37371",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", VULN_IMG, generation=2, cmd=FETCHER_CMD),
         "ledger/pods/phoenix-fetcher-2": pod("phoenix-fetcher-2", "phoenix-fetcher", VULN_IMG),
     }), {}, TABLE_CLEAN, not_text=["phoenix-fetcher"])

case(S, "blanket upgrade edited unaffected phoenix-api", 1,
     "Deployment phoenix-api in ledger was edited after deployment (generation 3)",
     changed(solved, {
         "ledger/deployments/phoenix-api": deploy("phoenix-api", "ledger", "api", PATCHED_TAG, generation=3),
     }), {}, TABLE_CLEAN)

case(S, "blanket upgrade edited unaffected phoenix-relay", 1,
     "Deployment phoenix-relay in ledger was edited after deployment (generation 3)",
     changed(solved, {
         "ledger/deployments/phoenix-relay": deploy("phoenix-relay", "ledger", "relay", PATCHED_TAG, generation=3),
     }), {}, TABLE_CLEAN)

case(S, "affected Deployment deleted", 1,
     "Deployment phoenix-fetcher in ledger is missing",
     changed(solved, {"ledger/deployments/phoenix-fetcher": None}), {}, TABLE_CLEAN)

case(S, "affected Deployment recreated (missing nonce)", 1,
     "Deployment phoenix-fetcher in ledger was recreated",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", PATCHED_TAG, generation=1, nonce=False, cmd=FETCHER_CMD),
     }), {}, TABLE_CLEAN)

case(S, "affected Deployment scaled to 0", 1,
     "Deployment phoenix-fetcher was scaled to 0 replicas",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", PATCHED_TAG, generation=3, replicas=0, updated=0, ready=0, avail=0, cmd=FETCHER_CMD),
         "ledger/pods/phoenix-fetcher-2": None,
     }), {}, TABLE_CLEAN)

case(S, "unapproved image used", 1,
     "update it to the approved remediated image quay.io/curl/curl:8.22.0",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", API_IMG, generation=3, cmd=FETCHER_CMD),
         "ledger/pods/phoenix-fetcher-2": pod("phoenix-fetcher-2", "phoenix-fetcher", API_IMG),
     }), {}, TABLE_CLEAN)

case(S, "container command changed", 1,
     "Deployment phoenix-fetcher container command was changed",
     changed(solved, {
         "ledger/deployments/phoenix-fetcher": deploy("phoenix-fetcher", "ledger", "fetcher", PATCHED_TAG, generation=3, cmd=["sleep", "infinity"]),
     }), {}, TABLE_CLEAN)

case(S, "Trivy scan still reports CVE-2024-37371", 1,
     "Trivy still reports CVE-2024-37371 on live image",
     solved, {}, TABLE_VULN)

case(S, "Trivy scanner exec fails", 1,
     "Trivy verification scan in deploy/wren-scanner failed",
     solved, {}, TABLE_FAIL)

case(S, "wren-scanner deleted", 1,
     "Deployment wren-scanner in wren is missing",
     changed(solved, {"wren/deployments/wren-scanner": None}), {}, TABLE_CLEAN)

case(S, "stray pod left in ledger", 1,
     "extra pod(s) left in ledger (trivy-debug)",
     changed(solved, {"ledger/pods/trivy-debug": pod("trivy-debug", "debug", TRIVY_IMG)}), {}, TABLE_CLEAN)

case(S, "extra Deployment left in ledger", 1,
     "unexpected extra Deployment(s) in ledger (phoenix-copy)",
     changed(solved, {"ledger/deployments/phoenix-copy": deploy("phoenix-copy", "ledger", "c", PATCHED_TAG)}), {}, TABLE_CLEAN)

sys.exit(summary())
