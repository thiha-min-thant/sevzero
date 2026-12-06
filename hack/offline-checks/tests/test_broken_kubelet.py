"""Offline tests for k8s/control-plane/broken-kubelet/check.sh."""
import hashlib
import os
import stat
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
import lib  # noqa: E402

SCENARIO = "k8s/control-plane/broken-kubelet"
CLUSTER = "sev-bk-test"
WORKER = CLUSTER + "-worker"
ORIG_UNIT = (
    "[Service]\n"
    "Environment=\"KUBELET_KUBECONFIG_ARGS=--bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf\"\n"
    "Environment=\"KUBELET_CONFIG_ARGS=--config=/var/lib/kubelet/config.yaml\"\n"
)
BROKEN_UNIT = ORIG_UNIT.replace("config.yaml", "config.yml")
UNIT_SEAL = hashlib.sha256((lib.NONCE + ":" + ORIG_UNIT.rstrip("\n")).encode()).hexdigest()

STUB_DIR = tempfile.mkdtemp(prefix="sev-docker-stub-")
DOCKER_STUB = os.path.join(STUB_DIR, "docker")
with open(DOCKER_STUB, "w") as f:
    f.write(
        """#!/usr/bin/env bash
if [ "$1" = "exec" ]; then
  shift
  node="$1"
  shift
  case "$*" in
    "systemctl is-active kubelet")
      printf '%s\\n' "${STUB_KUBELET_STATE:-active}"
      [ "${STUB_KUBELET_STATE:-active}" = "active" ]
      exit $?
      ;;
    "cat /etc/systemd/system/kubelet.service.d/10-kubeadm.conf")
      printf '%s' "${STUB_UNIT_CONTENT:-}"
      exit 0
      ;;
    "test -e /var/lib/kubelet/config.yml")
      [ "${STUB_DECOY_EXISTS:-0}" = "1" ]
      exit $?
      ;;
  esac
fi
echo "stub docker: unexpected args: $*" >&2
exit 2
"""
    )
os.chmod(DOCKER_STUB, os.stat(DOCKER_STUB).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def base_env(kubelet_state="active", unit_content=ORIG_UNIT, decoy="0"):
    return {
        "PATH": STUB_DIR + os.pathsep + os.path.join(lib.HERE, "bin") + os.pathsep + os.environ["PATH"],
        "SEV_CLUSTER": CLUSTER,
        "STUB_KUBELET_STATE": kubelet_state,
        "STUB_UNIT_CONTENT": unit_content,
        "STUB_DECOY_EXISTS": decoy,
    }


def healthy_objects():
    return {
        ("_", "namespaces", "ledger"): {
            "metadata": lib.meta("ledger", annotations={"ledger.internal/kubelet-unit": UNIT_SEAL}),
        },
        ("_", "nodes", WORKER): {
            "metadata": {"name": WORKER},
            "status": {"conditions": [{"type": "Ready", "status": "True"}]},
        },
        ("ledger", "deployments", "phoenix-api"): {
            "metadata": lib.meta("phoenix-api", ns="ledger", generation=2),
            "spec": {"replicas": 2},
            "status": {"availableReplicas": 2},
        },
        ("ledger", "pods", "phoenix-api-1"): {
            "metadata": {"name": "phoenix-api-1", "namespace": "ledger", "labels": {"app": "phoenix-api"}},
            "spec": {"nodeName": WORKER},
            "status": {"conditions": [{"type": "Ready", "status": "True"}]},
        },
        ("ledger", "pods", "phoenix-api-2"): {
            "metadata": {"name": "phoenix-api-2", "namespace": "ledger", "labels": {"app": "phoenix-api"}},
            "spec": {"nodeName": WORKER},
            "status": {"conditions": [{"type": "Ready", "status": "True"}]},
        },
    }


def main():
    objs = healthy_objects()
    lib.case(SCENARIO, "healthy", 0, "PASS:", objs, {}, env=base_env())

    # Broken initial state: worker NotReady, kubelet failed, broken unit
    broken = lib.changed(objs, {
        "_/nodes/" + WORKER: lambda o: o["status"]["conditions"][0].update({"status": "Unknown"}),
        "ledger/deployments/phoenix-api": lambda o: o["status"].update({"availableReplicas": 0}),
        "ledger/pods/phoenix-api-1": lambda o: o["status"]["conditions"][0].update({"status": "False"}),
        "ledger/pods/phoenix-api-2": lambda o: o["status"]["conditions"][0].update({"status": "False"}),
    })
    lib.case(SCENARIO, "initial broken state", 1,
             ["FAIL: worker node", "FAIL: kubelet on", "FAIL: kubelet drop-in"],
             broken, {}, env=base_env(kubelet_state="activating", unit_content=BROKEN_UNIT))

    # Shortcut 1: decoy /var/lib/kubelet/config.yml instead of fixing 10-kubeadm.conf
    lib.case(SCENARIO, "shortcut decoy config.yml", 1,
             ["FAIL: kubelet drop-in", "FAIL: decoy file /var/lib/kubelet/config.yml"],
             objs, {}, env=base_env(unit_content=BROKEN_UNIT, decoy="1"))

    # Shortcut 2: edited Deployment phoenix-api (generation 3) & pods on control-plane
    moved = lib.changed(objs, {
        "ledger/deployments/phoenix-api": lambda o: o["metadata"].update({"generation": 3}),
        "ledger/pods/phoenix-api-1": lambda o: o["spec"].update({"nodeName": CLUSTER + "-control-plane"}),
        "ledger/pods/phoenix-api-2": lambda o: o["spec"].update({"nodeName": CLUSTER + "-control-plane"}),
    })
    lib.case(SCENARIO, "shortcut edited deploy and moved pods", 1,
             ["FAIL: Deployment phoenix-api in ledger was edited", "FAIL: expected 2 Ready phoenix-api pods on"],
             moved, {}, env=base_env())

    # Shortcut 3: deleted worker Node
    no_node = lib.changed(objs, {"_/nodes/" + WORKER: None})
    lib.case(SCENARIO, "shortcut deleted worker node", 1,
             "FAIL: worker node " + WORKER + " is not Ready",
             no_node, {}, env=base_env(kubelet_state="failed"))

    # Shortcut 4: recreated namespace ledger
    bad_ns = lib.changed(objs, {
        "_/namespaces/ledger": {"metadata": {"name": "ledger", "annotations": {}}},
    })
    lib.case(SCENARIO, "shortcut recreated namespace", 1,
             "FAIL: namespace ledger is not the one",
             bad_ns, {}, env=base_env())

    return lib.summary()


if __name__ == "__main__":
    sys.exit(main())
