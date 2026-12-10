# Scenario format

A scenario lives at `scenarios/<track>/<topic>/<name>/`, where the directory path matches `id` in `scenario.yaml` (e.g. `linux/process/runaway-logger`). [`scenario.schema.json`](scenario.schema.json) (JSON Schema draft 2020-12) defines the machine-readable contract; `sev` enforces the same rules in Go and rejects unknown fields.

## Files

| File | Track | Purpose |
|---|---|---|
| `scenario.yaml` | all | Metadata, brief, hints, declared privileges, exam tags. |
| `setup.sh` | all | Creates the initial scenario state after provisioning. |
| `check.sh` | all | Grades the environment. Exit `0` pass, `1` fail. |
| `solution.sh` | all | Reference fix used only by `sev validate`. Never copied into the environment. |
| `Dockerfile` | linux | Builds the scenario image. Must set a non-root `USER` and provide `bash`. |
| `cluster.yaml` | k8s | kind cluster config. Pin the node image by digest. |
| `manifests/` | k8s | Kubernetes manifests applied by `setup.sh`. |

On the `linux` track, other files in the directory enter the Docker build context except `solution.sh` and dotfiles, which are always excluded (`COPY solution.sh` fails the build).

## scenario.yaml

```yaml
spec_version: 1
id: linux/process/runaway-logger      # track/topic/name, matches directory path
title: The log that would not stop    # 3-80 chars
description: |                        # 20-2000 chars, Markdown, no spoilers
  The brief the user reads before starting.
track: linux                          # linux | k8s
topic: process                        # lowercase, digits, dashes
level: intermediate                   # beginner | intermediate | advanced
time_limit: 20m                       # Go duration, whole minutes/hours, 5m-4h (advisory)
type: fix                             # fix | ctf | task | guided
steps:                                # required iff type == guided (2-8 entries)
  - title: Inspect the service        # 3-80 chars
    prompt: Find the process and inspect its logs. # 10-600 chars
hints:                                # 1-10 entries, revealed one at a time
  - First nudge.
  - Second nudge.
privileges: []                        # optional, see Privileges
exams:                                # optional, see Exam tags
  - cka/troubleshooting
```

`time_limit` is advisory: `sev` displays remaining time on shell entry and records whether checks ran within the limit, without killing the session.

### Exam tags

`exams` lists `exam/domain` curriculum references where `exam` is one of `kcna`, `kcsa`, `cka`, `ckad`, `cks`, `ckne`, `lfcs` and `domain` is the lowercase-dashed curriculum heading (e.g. `ckne/service-networking-and-dns`, `lfcs/essential-commands`). Valid values live in `internal/exam`; `sev` rejects unknown tags, duplicates, and more than six entries. `sev list --exam` filters on tags and `sev exam` weights results by them. Tag only domains whose competencies the scenario exercises (name the competency in the PR); tags are an index, not a filing rule. Update [docs/exam-coverage.md](../docs/exam-coverage.md) alongside the scenario.

## Lifecycle

1. `sev start <scenario>` prints the brief, security baseline, and declared privileges, provisions the environment, runs `setup.sh`, and opens a shell (`--no-shell` skips it).
2. `sev shell` re-attaches. On `k8s`, `sev shell --node <node>` attaches directly to a kind node container (exact name or role suffix such as `worker`, `control-plane3`) for node-level faults. `sev hint` reveals the next hint.
3. `sev check` runs `check.sh` (repeatable). For `ctf`, pass `--flag sev{...}`.
4. `sev stop` tears down the environment.

`sev validate <scenario>` enforces the CI loop: `start` -> `check.sh` fails -> `solution.sh` succeeds -> `check.sh` passes -> `stop`. For `ctf`, the first check runs without a flag and the final check receives the flag printed by `solution.sh`.

## Types

| Type | Trainee action | What `check.sh` grades |
|---|---|---|
| `fix` | Repairs a broken environment. | Symptom gone, root cause fixed (not hidden), collateral intact. |
| `ctf` | Investigates, finds a flag, submits via `sev check --flag`. | Flag matches, and brief-specified collateral/evidence remains intact. |
| `task` | Builds or configures what the brief asks in a healthy environment. | Result behaves as requested, meets all brief constraints, collateral unchanged. |
| `guided` | Works through 2-8 ordered `steps` defined in `scenario.yaml`. | Grades each step with `STEP <N>: PASS` / `STEP <N>: FAIL`; exits `0` only when all steps pass. |

### Guided walkthroughs

A `guided` scenario breaks a beginner exercise into 2 to 8 ordered `steps` in `scenario.yaml`, each with a `title` (3-80 chars) and `prompt` (10-600 chars). `steps` is required when `type` is `guided` and rejected for other types.

- `sev start` prints Step 1's title and prompt once the environment is ready.
- `check.sh` grades every step independently and prints `STEP <N>: PASS` or `STEP <N>: FAIL` (1-indexed, optionally followed by a short reason after `-` or `:`), exiting `0` only when all steps pass.
- `sev check` parses those `STEP` lines, renders a step checklist (`[x]` / `[ ]`), and prints the prompt for the first unpassed step until every step passes.
- `sev validate` runs the standard loop (`check-before` fails, `solution.sh` completes all steps, `check-after` passes).

### Tasks

A `task` uses the same files and validation loop as `fix`: `setup.sh` prepares a healthy starting state, `check.sh` fails before the work is done, `solution.sh` builds the result, and `check.sh` passes.

- Brief specifies the desired outcome and every graded name/number (unmentioned requirements are not graded); it does not prescribe the method.
- Grade behavior first (caller logs, `/proc/1/status`, `/proc/mounts`, server-side dry-run admission, job completion). Read spec fields only when nothing observable distinguishes right from wrong (e.g. history limit, concurrency policy).
- For edited objects, verify identity via nonce annotation (not generation) and compare unchanged fields against a single-object manifest via `kubectl create --dry-run=client -o jsonpath` (multi-object manifests produce extra output). Untouched objects are graded by nonce and generation.
- For time-dependent tasks (e.g. CronJob), `check.sh` states what to wait for and `solution.sh` waits within its 3-minute budget. Set `time_limit` to exam pace (`10m`-`15m`).

### Flags

A flag is `sev{` + 16 lowercase hex digits + `}`, derived per session from `SEV_NONCE`:

```bash
flag_of() {
  local digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | sha256sum)
  else
    digest=$(printf '%s:%s' "$SEV_NONCE" "$SEV_SCENARIO_ID" | shasum -a 256)
  fi
  printf 'sev{%s}' "${digest:0:16}"
}
```

`setup.sh` plants the flag; `check.sh` recomputes it and compares against `SEV_FLAG`. Without `--flag`, `SEV_FLAG` is empty and `check.sh` still grades collateral while printing a `FAIL:` line for the missing flag. Passing `--flag` to a `fix` scenario or submitting a malformed flag exits `2` before running scripts.

Never expose `SEV_NONCE` inside a `ctf` environment (process env, annotations, or certificate subjects). Use a one-way identity token (`instance_of`: 16 bytes of `sha256("$SEV_NONCE:instance")`) instead, launch background processes with `env -u SEV_NONCE -u SEV_SESSION_ID ...`, and verify no `/proc/<pid>/environ` retains the nonce. `solution.sh` must discover the flag like a trainee and print it as its final stdout line; never compute it from `SEV_NONCE`.

## Script contract

Scripts stream to `bash -s` over stdin and are never written into the container or cluster. Scripts must not read stdin; detach background processes (`</dev/null`, `setsid`, output redirected) so exec returns while they stay alive.

- **linux**: Runs in the container as the image's `USER` via Docker exec wrapped in `timeout`. No network unless `network` privilege is declared. Image must include `bash` and coreutils (`timeout`, `sleep`). `sev` ignores `ENTRYPOINT`/`CMD` (PID 1 is a sleeper; `setup.sh` starts services).
- **k8s**: Runs on the host as the `sev` user with cwd set to the scenario directory (so `manifests/` resolves relatively). Requires host `kubectl` and is unsandboxed: limit operations to `kubectl` against `$KUBECONFIG` and files under `$SEV_SCENARIO_DIR`. Must be bash 3.2 compatible (macOS).

### Environment variables

| Variable | Available to | Meaning |
|---|---|---|
| `SEV_SCENARIO_ID` | all scripts | Scenario ID (e.g. `linux/process/runaway-logger`). |
| `SEV_SESSION_ID` | all scripts | Session ID (e.g. `runaway-logger-3f9a1c2d`). |
| `SEV_NONCE` | all scripts | Per-session random hex stored only on the host; used to detect deleted/recreated state. |
| `SEV_FLAG` | `ctf` `check.sh` | Trimmed `--flag` value, or empty if omitted. Never set for `fix`. |
| `SEV_SCENARIO_DIR` | k8s scripts | Absolute host path of the scenario directory. |
| `SEV_CLUSTER` | k8s scripts, shell | kind cluster name (e.g. `sev-broken-kubelet-3f9a1c2d`); nodes are `<SEV_CLUSTER>-control-plane`, `<SEV_CLUSTER>-worker`, etc. |
| `KUBECONFIG` | k8s scripts, shell | Session-isolated kubeconfig; `sev` never reads or writes `~/.kube/config`. |

### Exit codes and output

| Script | Exit 0 | Exit 1 | Other | Timeout |
|---|---|---|---|---|
| `setup.sh` | ready | error | error | 2m (linux), 5m (k8s) |
| `check.sh` | pass | fail | check could not run | 2m |
| `solution.sh` | fixed | error | error | 3m |

`check.sh` must be idempotent, read-only, print one actionable `FAIL: <reason>` line per failure, and print `PASS` when clean. Reject shortcuts that hide symptoms by weakening security or destroying evidence: `chmod 777`, world-writable files, stopping required services, deleting required data, `cluster-admin` or wildcard RBAC, over-permissive NetworkPolicies or capabilities, plaintext secrets left beside a Secret, or restarted pods/processes and missing evidence in `ctf`.

## Add-ons

Large shared cluster components are vendored once under `scenarios/k8s/_addons/<name>/`:

| File | Purpose |
|---|---|
| Numbered manifests | Verbatim upstream files below a provenance header, in apply order. Never hand-edited. |
| `install.sh` | Sourced by `setup.sh`; defines `install_<name>` using caller's `k`, `budget`, `mark`, `die`. Includes bash shebang for linters; not executed directly. |
| `README.md` | Versions, upstream origin, sha256 checksums, capabilities provided, and upgrade steps. |
| `values.yaml`, `render.sh` | Chart-only upstreams: Helm values and deterministic render script (random cert generation disabled). Rendered manifest is committed; CI runs `render.sh --check`. |

`setup.sh` sources `$SEV_SCENARIO_DIR/../../_addons/<name>/install.sh` and fails clearly if missing. The leading `_` prevents topic collisions and omitting `scenario.yaml` excludes it from `sev list`. `sev validate --since` finds affected scenarios by matching literal `_addons/<name>` in scenario scripts (never assemble the path from variables; changing `_addons/<name>/README.md` selects nothing). Install time counts against `setup.sh`'s 5m timeout, and `check.sh` treats the add-on as collateral. CNI add-ons (`cilium`) require `networking.disableDefaultCNI: true` in `cluster.yaml`, causing `sev` to skip node-Ready waiting during cluster creation.

## Security baseline

Linux containers run with: non-root `USER` (root images refused), all capabilities dropped + `no-new-privileges`, 1 CPU, 512 MiB memory (no swap), 256 PIDs, `--network none`, no bind mounts/volumes/devices/Docker socket, and a tiny init as PID 1.

### Privileges

Optional `privileges` deviations (printed and confirmed before start):

| Privilege | Effect |
|---|---|
| `network` | Enables default bridge network and egress. |
| `root` | Runs execs and shell as uid 0 (capabilities remain dropped). |

The `k8s` track accepts no privileges; `sev` uses kind's default privileged node container and discloses this before cluster creation.

## Authoring checklist

- Original story, names, scripts, and manifests.
- `setup.sh` creates the exact broken or starting state described in the brief.
- `check.sh` fails before the fix, passes after `solution.sh`, and rejects insecure shortcuts.
- `ctf` scenarios use `flag_of` in `setup.sh`/`check.sh`, discover the flag legitimately in `solution.sh`, and state collateral rules in the brief.
- `shellcheck` clean on all scripts, `hadolint` clean on `Dockerfile`, and `sev validate <id>` exits `0`.

## Question banks

Multiple-choice exams use one file at `quizzes/<exam>.yaml`:

```yaml
spec_version: 1
exam: kcsa                             # matches filename kcsa.yaml
questions:
  - id: kcsa-fundamentals-psa-enforce  # lowercase, dashes, starts with "<exam>-", unique
    domain: kubernetes-security-fundamentals
    question: In which mode does a policy violation cause the Pod to be rejected? # 15-600 chars
    options: [enforce, audit, warn, restricted] # exactly 4 distinct options; real distractors
    answer: 1                          # 1-4
    explanation: In enforce mode policy violations cause the Pod to be rejected. # 20-800 chars
    reference: https://kubernetes.io/docs/concepts/security/pod-security-admission/ # https
```

`sev quiz <exam>` shuffles options and appends `quiz` events (`scenario_id`: `quiz/<exam>/<question id>`, chosen option in `detail`) to `runs.jsonl`. Authoring rules live in [docs/exam-coverage.md](../docs/exam-coverage.md); `go test ./internal/quiz/` validates schema, domain coverage, and varied answer positions.

`sev mock <exam>` draws a curriculum-weighted timed paper from the bank without per-question feedback, recording each `quiz` event plus one `mock` event (`mock/<exam>`, score in `detail`). Hands-on mocks store the timed scenario playlist in `mock.json` under the home directory, grading `start`/`hint`/`check` events inside the window into one `mock` event.
