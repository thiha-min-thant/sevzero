"""Runs a scenario's check.sh against a fixture cluster (see bin/kubectl)."""
import copy
import json
import os
import shutil
import subprocess
import tempfile

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.realpath(os.path.join(HERE, "..", ".."))
WORK = tempfile.mkdtemp(prefix="sev-offline-")
NONCE = "n0nce"
results = {"ok": 0, "bad": 0}


def meta(name, ns=None, nonce=True, generation=None, labels=None, annotations=None, uid=None):
    m = {"name": name}
    if ns:
        m["namespace"] = ns
    ann = dict(annotations or {})
    if nonce:
        ann["ledger.internal/instance"] = NONCE
    if ann:
        m["annotations"] = ann
    if generation is not None:
        m["generation"] = generation
    if labels:
        m["labels"] = labels
    if uid:
        m["uid"] = uid
    return m


def write_state(state, objs, logs):
    shutil.rmtree(state, ignore_errors=True)
    os.makedirs(state)
    for (ns, kind, name), obj in objs.items():
        if obj is None:
            continue
        d = os.path.join(state, ns, kind)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, name + ".json"), "w") as f:
            json.dump(obj, f)
    for (ns, target), text in logs.items():
        if text is None:
            continue
        d = os.path.join(state, ns, "_logs")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, target.replace("/", "_") + ".log"), "w") as f:
            f.write(text)


def case(scenario, name, want_rc, want_text, objs, logs, table="", script="check.sh", not_text=None, env=None):
    state = os.path.join(WORK, "state")
    write_state(state, objs, logs)
    with open(os.path.join(WORK, "table.txt"), "w") as f:
        f.write(table)
    e = dict(os.environ)
    e.update({"PATH": os.path.join(HERE, "bin") + os.pathsep + e["PATH"], "KUBECONFIG": "/dev/null", "SEV_NONCE": NONCE,
              "FAKE_STATE": state, "STUB_TABLE": os.path.join(WORK, "table.txt"),
              "SEV_SCENARIO_DIR": "%s/scenarios/%s" % (REPO, scenario)})
    e.update(env or {})
    run = subprocess.run(["bash", "%s/scenarios/%s/%s" % (REPO, scenario, script)], env=e,
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = run.stdout.decode()
    texts = want_text if isinstance(want_text, list) else [want_text]
    good = run.returncode == want_rc and all(t in out for t in texts)
    if not_text and any(t in out for t in (not_text if isinstance(not_text, list) else [not_text])):
        good = False
    if "fake kubectl: unexpected" in out or "stub kubectl: unexpected" in out:
        good = False
    if good:
        results["ok"] += 1
        print("ok   %s: %s" % (scenario, name))
    else:
        results["bad"] += 1
        print("BAD  %s: %s (exit %d, wanted %d and %r)" % (scenario, name, run.returncode, want_rc, want_text))
        for line in out.splitlines():
            print("       " + line[:300])
    return out


def changed(objs, edits):
    """A deep copy of objs with edits applied: key 'ns/kind/name' -> object, None (delete) or a function."""
    new = copy.deepcopy(objs)
    for key, value in edits.items():
        k = tuple(key.split("/"))
        if callable(value):
            value(new[k])
        else:
            new[k] = value
    return new


def summary():
    print("%d ok, %d bad" % (results["ok"], results["bad"]))
    return 1 if results["bad"] else 0
