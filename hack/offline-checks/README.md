# Offline tests for check.sh

`sev validate` runs a scenario's check in two states: the start, where it
must fail, and after the reference solution, where it must pass. It never
sees the states a check exists to refuse: the shortcut, the answer that is
nearly right, the collateral that was touched. Whether the check says the
right thing there is only known when somebody tries each one on a cluster,
which takes a cluster and minutes per state.

This directory runs a `check.sh` against a description of a cluster
instead. A test builds the objects of one state, a stand-in for `kubectl`
answers the check's reads from them, and the test compares the verdict and
the FAIL line with what that state should get. A state takes a fraction of
a second, so a check can be tried in twenty.

```bash
hack/offline-checks/run.sh                 # builds jp once, then runs every test
hack/offline-checks/run.sh two_and_two     # the tests whose file name matches
```

It needs bash, Python 3 with PyYAML, and, for the first run, git, Go and a
connection to github.com.

## What the stand-in does

`bin/kubectl` is found first on `PATH` by the check under test.

| The check runs | The stand-in |
|---|---|
| `kubectl get KIND [NAME] [-l ...] -o jsonpath=...` | reads `$FAKE_STATE/<namespace or _>/<plural>/<name>.json` and evaluates the template with **the jsonpath package kubectl itself uses** (`jp/jp`, built by `build-jp.sh` from a pinned tag of client-go) |
| `kubectl logs POD` / `deploy/NAME` | prints `$FAKE_STATE/<namespace>/_logs/<target>.log`, with `--tail` |
| `kubectl auth can-i VERB RESOURCE ...` | decides from the Roles, ClusterRoles and bindings among the fixtures, the way the API server does: `TYPE/NAME` is a resource name, a subresource comes with `--subresource`, `--all-namespaces` asks about no namespace |
| `kubectl create --dry-run=client -f FILE -o jsonpath=...` | reads the manifest and prints the fields once per object in the file, as kubectl does |
| `kubectl create --dry-run=server -f -` of a Pod | runs it through a small copy of the ServiceAccount admission plugin (the token volume and its mount) |
| `kubectl rollout status` | succeeds |
| anything a test lists in its table (`glob<TAB>output`, `!1` for a failure) | answers from the table first, which is how a test makes a read fail or answers `exec` |

`bin/sleep` returns at once: a fixture does not settle.

## What it is not

A stand-in is not a cluster. It answers with what the test's author
believes the cluster holds. On 30 November 2026 a check failed in CI
because NGINX Gateway Fabric keeps a Secret of its own beside every
Gateway. A fixture would not have had that Secret either: nobody knew of
it. Offline tests find
mistakes in a check's logic and in its reading of the API. They do not
find out what a controller does, how long a rollout takes or whether a
setup produces the state it means to. `sev validate` stays the gate.

## What it has found

Running checks offline across synthetic states makes it fast to iterate on
`check.sh` edge cases before spending cluster time on `sev validate`.
Examples caught here:

- `extensions/never-scheduled` asked `kubectl auth can-i patch
  reportschedules.ledger.internal/status`, which is the object named
  "status": the check would have refused the reference solution. Its third
  hint told the trainee to run the same command.
- `scheduling/two-and-two` compared the Deployment with a manifest that
  also held a Service; kubectl prints the compared fields once per object,
  so the check would have refused the reference solution.
- `scheduling/fast-disks-only` told a rule with a third expression that it
  said nothing about quarantine.
- `gateway/certificate-next-door` was corrected after its failure in CI
  and then tried here in seventeen states before it was pushed again.

## Writing a test

A test is a Python file in `tests/`. It builds a dictionary of objects for
the solved state, derives the other states from it with `changed()`, and
calls `case(scenario, name, exit status, FAIL text, objects, logs)` for
each. Start from `tests/test_token_for_one.py`: it uses a Deployment loaded
from the scenario's own manifest, RBAC objects, a server-side dry run and a
table entry that makes one read fail.

Give a state the objects a real cluster would have, not the ones the check
reads: the value of a test is in what the check does with what it did not
expect.
