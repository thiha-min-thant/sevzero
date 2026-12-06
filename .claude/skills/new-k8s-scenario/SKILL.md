---
name: new-k8s-scenario
description: Create a new sevzero Kubernetes scenario, either a troubleshooting one (a broken kind cluster the trainee fixes with kubectl, graded by check.sh) or a capture-the-flag one (a flag hidden where an investigation leads, submitted with sev check --flag), from a story, a symptom, an object kind or a tool name. Use this whenever someone wants to add, scaffold, draft, generate or write a k8s or Kubernetes scenario, lab, incident, exercise, challenge or CTF, including ones driven by chaos engineering tools (Chaos Mesh NetworkChaos, PodChaos, StressChaos, Schedule; chaoskube), even if they only name a topic like "RBAC", "a Service with no endpoints" or "pods keep dying". Not for Linux container scenarios (use new-linux-scenario).
---

# New Kubernetes scenario

A sevzero k8s scenario is one directory under `scenarios/k8s/<topic>/<name>/`
with a brief, a pinned `cluster.yaml`, `manifests/`, and three scripts that
run on the host with `kubectl` against a throwaway kind cluster: `setup.sh`
breaks it, `check.sh` grades the fix, `solution.sh` is the reference fix
`sev validate` runs. The check only accepts a fix a reviewer would sign
off on: least privilege, the platform fixed rather than the application
edited, nothing paused or deleted that had to stay. Work in this order.

## 1. Pin the incident down before writing files

- **Topic and name**: lowercase, dashes. Run `bin/sev list` and read
  `docs/scenarios.md` so the lesson is new.
- **Story**: who owns the broken object, what the on-call sees, what must
  survive the fix. Fictional names in the repository's universe, two of them:
  product workloads are `phoenix-<role>` (`phoenix-api`, `phoenix-web`,
  `phoenix-gateway`), platform tooling is `wren-<role>`, all in namespace
  `ledger`; the platform team drills in `gameday`. The id and title stay
  plain.
  Original work only (`CONTRIBUTING.md`).
- **The one break** and **the reviewer-grade fix**, and which objects are
  the application's (not to be edited) versus the platform's (where the
  fix goes).
- **Chaos tooling**: if the fault is a Chaos Mesh object or chaoskube,
  read `docs/chaos-engineering.md` first (the compatibility matrix, the
  install order for the vendored Chaos Mesh tree, the four-part grading,
  chaoskube's `--client-namespace-scope`). Those rules are binding.
- **Add-ons**: a scenario about Gateways and HTTPRoutes installs the
  shared controller from `scenarios/k8s/_addons/gateway-api` (its
  README has the three lines for `setup.sh`, and what the scenario gets:
  GatewayClass `nginx`, a Service `<gateway>-nginx` per Gateway). Copy the
  setup and check of an existing `k8s/gateway/*` scenario rather than
  inventing the waits. Never copy an add-on into `manifests/`. A scenario
  about CiliumNetworkPolicy or Hubble flows uses
  `scenarios/k8s/_addons/cilium` the same way, with
  `networking.disableDefaultCNI: true` in its `cluster.yaml`; start from
  `k8s/observability/one-of-five` or `k8s/networking/get-hostname-only`.
- **Level and time**: beginner 15m, intermediate 20-25m (25m when Chaos
  Mesh is installed), advanced 30m.
- **Type**: `fix` (repair, graded on the state), `task` (nothing is
  broken; the trainee builds what the brief asks for and the check grades
  how it behaves, the form most hands-on exam questions take) or `ctf` (a
  flag found where the investigation leads and submitted with
  `sev check --flag`).
  A ctf still teaches one mechanism (a value a container snapshotted at
  start, a terminated pod's log, an object hidden behind a label); the
  flag is the proof the trainee got there. Still filed by failure domain.

Read `spec/scenario-format.md` once: scripts run on the host, bash 3.2
(macOS), `kubectl` only, 5-minute setup and 2-minute check budgets, and
the kind runtime discards a timed-out setup's output.

## 2. Scaffold

```bash
.claude/skills/new-k8s-scenario/scripts/scaffold.sh <topic> <name> <app> <namespace> "Title" [--chaos-mesh] [--ctf] [--task]
```

It creates the directory from the templates in `assets/`: `cluster.yaml`
copied from an existing scenario (the node image stays pinned by digest),
a namespace, an agnhost Deployment plus Service, a curl client that logs
`ok`/`unreachable` every 5 s, and the three scripts with the deadline,
nonce, generation and symptom-window skeletons in place. `--chaos-mesh`
also copies the vendored Chaos Mesh install (`manifests/chaos-mesh/`)
from an existing chaos scenario; copy its `setup.sh` install sequence as
well rather than inventing one, and never edit the vendored files. Then
fill the TODOs. Images stay `registry.k8s.io/e2e-test-images/agnhost` and
`quay.io/curl/curl` (no Docker Hub pull limits in CI); chaos tool images
are digest-pinned.

## 3. Write the scripts the way the repository does

- `setup.sh`: `set -euo pipefail`; a wall-clock `DEADLINE` 30 s inside
  sev's 5-minute kill; every `kubectl wait`/`rollout status` takes
  `min(cap, time left)`; apply files in an explicit order (a directory
  apply is not recursive and cannot wait for CRDs to be Established);
  stamp the application Deployment with the nonce once (its
  `metadata.generation` is then 2); apply the break; wait for the
  **symptom**, not the object; `die` dumps `get all` and recent events
  with short request timeouts.
- `check.sh`: `set -uo pipefail`; one `say_fail` per problem; never
  changes the cluster; around 90 s at most. Four parts: the symptom is
  gone over a bounded window; the injection or misconfiguration is gone,
  not hidden (no chaos object selecting the namespace in any state, the
  selector really matches, the flag really set); collateral intact
  (nonce and generation on the Deployment, replicas, labels, the
  platform's namespace with its creation timestamp not newer than the
  app's); privilege did not grow (`kubectl auth can-i ... --as=
  system:serviceaccount:<ns>:<sa>` for what it may and may not do, and no
  ClusterRoleBinding naming the ServiceAccount). Snippets in
  `references/check-patterns.md`.
- `solution.sh`: `set -euo pipefail`; `kubectl` with explicit
  `--timeout`; wait for recovery with a bounded loop.
- Hints: three, going symptom (`get events`, `logs`, pod age),
  fingerprint (the object, field or log line), command (what to change
  and what to leave alone). `kubectl explain <kind>.spec` is a fine
  pointer for custom resources.
- bash 3.2: no `mapfile`, no `${var,,}`, no associative arrays; parse
  `-o jsonpath` with `IFS='|' read`, `awk` and `grep`, never `jq`.
- For a **task** (`--task`): read "Tasks" in the spec first. The brief
  states the result with every name and number the check looks for, and
  says what must stay untouched; never the method. `setup.sh` waits for
  the healthy starting state. `check.sh` fails on that state, then grades
  behaviour before fields: a caller's log line, `/proc/1/status` and
  `/proc/mounts` read with `kubectl exec`, a server-side dry run for what
  admission accepts, a Job that completed. An object the trainee edits is
  graded on its nonce and on what had to stay (image, command: compare
  with the manifest through `kubectl create --dry-run=client`), not on
  its generation. Level and time follow the exam's pace: 10-15m. Hints go
  concept (which object, which field owns this), tool (`kubectl explain`,
  `kubectl create ... --dry-run=client -o yaml`), then the values.
  Patterns in `references/check-patterns.md`, "Build tasks".
- For a **ctf** (`--ctf` templates): `setup.sh` and `check.sh` both carry
  the `flag_of` function from the spec (sha256 of `nonce:scenario id`,
  sixteen hex digits inside `sev{}`; `shasum -a 256` on macOS,
  `sha256sum` on Linux). Setup plants the flag so that a dump of every
  object finds nothing in the clear; the check grades `SEV_FLAG` (empty
  means "none submitted yet", a FAIL line that says so) plus the
  collateral: the pod that carried it is the original one (nonce and
  generation on the Deployment, restartCount 0, one ReplicaSet) and the
  object the brief said to leave alone is unchanged. `solution.sh` finds
  the flag the trainee's way (`kubectl exec`, `logs`, `get -o yaml`) and
  prints it as its last line; it never computes it.

## 4. Prove it

```bash
make lint                      # shellcheck -S style, schema, gofmt, vet
bin/sev validate k8s/<topic>/<name>   # needs Docker, kind, kubectl
```

If a Chaos Mesh custom resource is involved, validate it offline against
the vendored CRD schema before spending a cluster on it
(`references/check-patterns.md` shows how). `validate` must show start
ok, check-before ok (it fails on the broken state, or without a flag),
solution ok, check-after ok, stop ok. Then start a session, act as a careless
cluster-admin, and confirm `bin/sev check` prints an explanatory FAIL
line for each applicable shortcut in `references/shortcuts.md`; a passing
shortcut means the check is too weak. `bin/sev stop --all` afterwards.

## 5. Finish

- Add the row to `docs/scenarios.md` and bump the counts in `README.md` and
  `docs/scenarios.md`.
- Tag the curriculum domains the scenario rehearses in `scenario.yaml`
  (`exams:` with `exam/domain` references; `bin/sev exam <exam>` prints the
  valid ones in brackets) and move the competency from "Open" to "Covered
  by" in `docs/exam-coverage.md`. Tag only what solving it really
  exercises.
- File the scenario under its failure domain (`networking`, `workloads`,
  `rbac`, `resources`, `time`...), never under a tool name: the tool is the
  mechanism. Wherever the fault is a runtime one, use the Chaos Mesh or
  chaoskube object that injects it (coverage table in
  `docs/chaos-engineering.md`) before hand-rolling it. CI picks up the
  scenario from its directory and deals runners automatically, so nothing in
  `.github/workflows/ci.yml` changes.
- Put the `sev validate` output and the shortcut list with FAIL lines in
  the pull request, as the CONTRIBUTING checklist asks.
