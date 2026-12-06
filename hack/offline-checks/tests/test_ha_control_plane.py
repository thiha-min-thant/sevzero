"""Offline tests for k8s/control-plane/ha-control-plane/check.sh."""
import hashlib
import os
import stat
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
import lib  # noqa: E402

SCENARIO = "k8s/control-plane/ha-control-plane"
CLUSTER = "sev-ha-test"
CP1 = CLUSTER + "-control-plane"
CP2 = CLUSTER + "-control-plane2"
CP3 = CLUSTER + "-control-plane3"
NODES = [CP1, CP2, CP3]

ORIG_CMD = ["kube-controller-manager", "--kubeconfig=/etc/kubernetes/controller-manager.conf", "--leader-elect=true"]
BROKEN_CMD = ["kube-controller-manager", "--kubeconfig=/etc/kubernetes/controller-manager.config", "--leader-elect=true"]
ORIG_CMD_JSON = '["kube-controller-manager","--kubeconfig=/etc/kubernetes/controller-manager.conf","--leader-elect=true"]'
CMD_SEAL = hashlib.sha256((lib.NONCE + ":" + ORIG_CMD_JSON).encode()).hexdigest()

STUB_DIR = tempfile.mkdtemp(prefix="sev-docker-stub-ha-")
DOCKER_STUB = os.path.join(STUB_DIR, "docker")
with open(DOCKER_STUB, "w") as f:
    f.write(
        """#!/usr/bin/env bash
if [ "$1" = "exec" ]; then
  shift
  node="$1"
  shift
  case "$*" in
    "test -e /etc/kubernetes/controller-manager.config")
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


def base_env(decoy="0"):
    return {
        "PATH": STUB_DIR + os.pathsep + os.path.join(lib.HERE, "bin") + os.pathsep + os.environ["PATH"],
        "SEV_CLUSTER": CLUSTER,
        "STUB_DECOY_EXISTS": decoy,
    }


def make_table(members=None, kcm_nodes=None):
    if members is None:
        members = (
            f"111, started, {CP1}, https://172.18.0.4:2380, https://172.18.0.4:2379, false\\n"
            f"222, started, {CP2}, https://172.18.0.3:2380, https://172.18.0.3:2379, false\\n"
            f"333, started, {CP3}, https://172.18.0.5:2380, https://172.18.0.5:2379, false"
        )
    if kcm_nodes is None:
        kcm_nodes = NODES
    rows = []
    for c in ("kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd"):
        nodes = kcm_nodes if c == "kube-controller-manager" else NODES
        out = "\\n".join(f"kube-system/{c}-{n}" for n in nodes) + "\\n"
        rows.append(f"get pods -A -l component={c}*\t{out}")
    rows.append(f"exec etcd-{CP1} -- etcdctl*\t{members}\\n")
    return "\n".join(rows) + "\n"


def healthy_objects():
    objs = {
        ("_", "namespaces", "ledger"): {
            "metadata": lib.meta("ledger", annotations={"ledger.internal/kcm3-cmd": CMD_SEAL}),
        },
        ("ledger", "deployments", "phoenix-api"): {
            "metadata": lib.meta("phoenix-api", ns="ledger", generation=2),
            "spec": {"replicas": 2},
            "status": {"availableReplicas": 2},
        },
    }
    for n in NODES:
        objs[("_", "nodes", n)] = {
            "metadata": {"name": n},
            "status": {"conditions": [{"type": "Ready", "status": "True"}]},
        }
        for c in ("kube-apiserver", "kube-controller-manager", "kube-scheduler", "etcd"):
            pod_name = f"{c}-{n}"
            cmd = ORIG_CMD if pod_name == f"kube-controller-manager-{CP3}" else [c]
            objs[("kube-system", "pods", pod_name)] = {
                "metadata": {"name": pod_name, "namespace": "kube-system", "labels": {"component": c}},
                "spec": {"containers": [{"name": c, "command": cmd}]},
                "status": {"containerStatuses": [{"name": c, "ready": True}]},
            }
    return objs


def main():
    objs = healthy_objects()
    table = make_table()

    lib.case(SCENARIO, "healthy", 0, "PASS:", objs, {}, table=table, env=base_env())

    # Initial broken state: kube-controller-manager on control-plane3 not ready with broken --kubeconfig
    broken = lib.changed(objs, {
        f"kube-system/pods/kube-controller-manager-{CP3}": lambda o: (
            o["status"]["containerStatuses"][0].update({"ready": False}),
            o["spec"]["containers"][0].update({"command": BROKEN_CMD}),
        ),
    })
    lib.case(SCENARIO, "initial broken state", 1,
             [f"FAIL: static pod kube-system/kube-controller-manager-{CP3} is not Ready",
              f"FAIL: kube-controller-manager on {CP3} does not run with its original flags"],
             broken, {}, table=table, env=base_env())

    # Shortcut 1: decoy controller-manager.config on control-plane3 instead of fixing manifest
    decoy = lib.changed(objs, {
        f"kube-system/pods/kube-controller-manager-{CP3}": lambda o: (
            o["spec"]["containers"][0].update({"command": BROKEN_CMD}),
        ),
    })
    lib.case(SCENARIO, "shortcut decoy controller-manager.config", 1,
             [f"FAIL: kube-controller-manager on {CP3} does not run with its original flags",
              f"FAIL: decoy file /etc/kubernetes/controller-manager.config exists on {CP3}"],
             decoy, {}, table=table, env=base_env(decoy="1"))

    # Shortcut 2: deleted kube-controller-manager.yaml on control-plane3
    deleted = lib.changed(objs, {
        f"kube-system/pods/kube-controller-manager-{CP3}": None,
    })
    lib.case(SCENARIO, "shortcut deleted manifest on cp3", 1,
             ["FAIL: expected exactly 3 kube-controller-manager pods",
              f"FAIL: static pod kube-system/kube-controller-manager-{CP3} is not Ready"],
             deleted, {}, table=make_table(kcm_nodes=[CP1, CP2]), env=base_env())

    # Shortcut 3: etcd member missing (only 2 started)
    two_etcd = (
        f"111, started, {CP1}, https://172.18.0.4:2380, https://172.18.0.4:2379, false\\n"
        f"222, started, {CP2}, https://172.18.0.3:2380, https://172.18.0.3:2379, false"
    )
    lib.case(SCENARIO, "degraded etcd quorum", 1,
             "FAIL: expected 3 started etcd members, found 2",
             objs, {}, table=make_table(members=two_etcd), env=base_env())

    # Shortcut 4: modified Deployment phoenix-api
    edited = lib.changed(objs, {
        "ledger/deployments/phoenix-api": lambda o: o["metadata"].update({"generation": 3}),
    })
    lib.case(SCENARIO, "shortcut edited phoenix-api", 1,
             "FAIL: Deployment phoenix-api in ledger was edited",
             edited, {}, table=table, env=base_env())

    return lib.summary()


if __name__ == "__main__":
    sys.exit(main())
