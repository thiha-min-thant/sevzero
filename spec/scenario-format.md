# Scenario format

A scenario is one directory under `scenarios/<track>/<topic>/<name>/`. The
directory name must match the `id` field inside `scenario.yaml`, so
`scenarios/linux/process/runaway-logger/scenario.yaml` declares
`id: linux/process/runaway-logger`.

The machine-readable contract for `scenario.yaml` is
[`scenario.schema.json`](scenario.schema.json) (JSON Schema draft 2020-12).
`sev` enforces the same rules in Go and rejects unknown fields.

## Files

| File | Track | Purpose |
|---|---|---|
| `scenario.yaml` | all | Metadata, brief, hints, declared privileges. |
| `setup.sh` | all | Creates the broken state after the environment is up. |
| `check.sh` | all | Grades the environment. Exit 0 pass, 1 fail. |
| `solution.sh` | all | Reference fix. Used only by `sev validate`. Never copied into the environment. |
| `Dockerfile` | linux | Builds the scenario image. Must set a non-root `USER` and provide `bash`. |
| `cluster.yaml` | k8s | kind cluster configuration. Pin the node image by digest. |
| `manifests/` | k8s | Kubernetes manifests applied by `setup.sh`. |

Anything else in the directory is sent to the Docker build context (linux
track), except `solution.sh` and dotfiles, which are always excluded. A
`COPY solution.sh` in a Dockerfile therefore fails the build.

## scenario.yaml

```yaml
spec_version: 1
id: linux/process/runaway-logger      # track/topic/name, equals the directory path
title: The log that would not stop     # 3-80 characters
description: |                         # 20-2000 characters, Markdown, no spoilers
  The brief the user reads before starting.
track: linux                           # linux | k8s
topic: process                         # lowercase, digits, dashes
level: intermediate                    # beginner | intermediate | advanced
time_limit: 20m                        # Go duration, whole minutes or hours, 5m-4h
type: fix                              # fix | ctf | task | guided (guided is not implemented)
hints:                                 # 1-10 entries, revealed one at a time
  - First nudge.
  - Second nudge.
privileges: []                         # optional, see Privileges
exams:                                 # optional, see Exam tags
  - cka/troubleshooting
```

`time_limit` is advisory in this phase. `sev` shows the remaining time when
you enter the shell and records whether a check happened inside the limit.
It never kills a session for running over.

### Exam tags

`exams` lists the curriculum domains a scenario is practice for, as
`exam/domain` references: the exam is one of `kcna`, `kcsa`, `cka`, `ckad`,
`cks`, `ckne`, and the domain is the curriculum heading in lowercase with
dashes (`ckne/service-networking-and-dns`, `cka/troubleshooting`). The
registry in `internal/exam` is the list of valid references; `sev` rejects
one it does not know, a duplicate, and more than six. `sev list --exam`
filters on the tags and `sev exam` weighs results by them.

Tag a scenario with a domain only when solving it exercises a competency
printed under that domain's heading, and say which one in the pull
request. The tag is an index, not a filing rule: scenarios stay under
their failure domain. [docs/exam-coverage.md](../docs/exam-coverage.md)
keeps the table of competencies and what covers them; update it with the
scenario.

## Lifecycle

1. `sev start <scenario>` prints the brief, the security baseline and any
   declared privileges, provisions the environment, runs `setup.sh`, then
   opens a shell (`--no-shell` skips the shell).
2. `sev shell` re-attaches. On Kubernetes sessions, `sev shell --node <node>`
   attaches directly to a node container of the session's kind cluster (by
   exact container name or role suffix such as `worker` or `control-plane3`)
   so node-level faults such as a stopped kubelet or broken static pod can be
   diagnosed and repaired. `sev hint` reveals the next hint.
3. `sev check` runs `check.sh` and reports pass or fail. It can be run as
   often as you like. In a `ctf` scenario the flag goes on the command
   line: `sev check --flag sev{...}` (see Flags).
4. `sev stop` tears everything down.

`sev validate <scenario>` runs the loop every scenario must survive:
start, `check.sh` must fail, `solution.sh` must succeed, `check.sh` must
pass, stop. Any deviation is a non-zero exit, and CI runs it for every
scenario in the repository. For a `ctf` scenario the first check runs
without a flag and the last one is given the flag `solution.sh` printed.

## Types

| Type | What the trainee does | What `check.sh` grades |
|---|---|---|
| `fix` | Repairs the environment. | The symptom is gone, the cause is removed rather than hidden, the collateral is intact. |
| `ctf` | Finds a flag hidden where an investigation leads and submits it with `sev check --flag`. | The flag is right, and whatever the brief said to leave alone (a process, a pod, the evidence) is still there. |
| `task` | Builds or changes what the brief asks for, in an environment where nothing is broken. | The result behaves as asked, meets every constraint the brief names, and what the brief said to leave alone is unchanged. |
| `guided` | Reserved. | Not implemented; `sev` refuses the scenario. |

### Tasks

The hands-on exams mostly say "create" and "configure", not "repair". A
`task` scenario is the same files and the same loop as a `fix`: `setup.sh`
prepares a healthy starting state and waits for it, `check.sh` fails on
that state (nothing has been built yet), `solution.sh` builds the thing,
and `check.sh` then passes. `sev validate` runs exactly that. What differs
is how the brief and the check are written:

- The brief states the result, not the method, and gives every name and
  number the check will look for (the object's name, a label, a port, a
  limit). A requirement that is not in the brief is not graded.
- The check grades behaviour first: what a caller's log shows, what the
  kernel reports inside the container (`/proc/1/status`, `/proc/mounts`),
  what the API server admits on a server-side dry run, whether a run
  completed. A field is read from the spec only where nothing observable
  distinguishes right from wrong (a history limit, a concurrency policy).
- Where the trainee edits an existing object, its identity is graded (the
  nonce annotation) and not its generation; what must stay the same (image,
  command) is compared with the manifest, read with a client-side dry run.
  That manifest holds the one object and nothing else: `kubectl create
  --dry-run=client -o jsonpath` prints the fields once for every object in
  the file, and a Service behind the Deployment would add an empty second
  answer that the live object never matches. Objects the brief says to
  leave alone are graded as in a `fix`: nonce and generation.
- A task can depend on time (a CronJob's first run). The check then says
  what to wait for instead of failing silently, and `solution.sh` waits
  inside its three minutes.
- The time limit follows the exam's pace, not an incident's: ten to
  fifteen minutes.

### Flags

A flag is `sev{` followed by sixteen lowercase hex digits and `}`. It is
derived from the session nonce, so every session has its own and a flag
copied from someone else's run is wrong:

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

`setup.sh` computes it with that function and plants it; `check.sh`
computes it again and compares it with `SEV_FLAG`, which `sev check` sets
from `--flag`. Without `--flag` the variable is empty: the check still
grades the collateral and prints a `FAIL:` line saying a flag is due, so
`sev check` is useful before the flag is found. `sev check --flag` on a
`fix` scenario, and a value not shaped like a flag, are refused before
anything runs (exit 2).

Because the flag derives from the nonce, a `ctf` environment must never
hold the nonce itself: not in a process environment, not in an annotation,
not in a certificate subject. Where a `fix` scenario plants `SEV_NONCE` as
an identity marker, a `ctf` scenario plants a one-way token derived from
it instead (the skills' templates call it `instance_of`: sixteen bytes of
`sha256("$SEV_NONCE:instance")`), and `check.sh` recomputes that token.
Background processes inherit `setup.sh`'s environment, `SEV_NONCE`
included, so a `ctf` setup starts them with `env -u SEV_NONCE -u
SEV_SESSION_ID ...` and verifies that no `/proc/<pid>/environ` holds the
nonce once it is done.

`solution.sh` finds the flag the way a trainee would and prints it as its
last line of standard output; `sev validate` hands that line to the final
check. A `solution.sh` that cheats (computes the flag from the nonce
instead of finding it) proves nothing and must not be written.

## Script contract

Scripts are streamed to `bash -s` over standard input. They are never
written into the container or the cluster, which is what keeps
`solution.sh` out of the user's reach and `check.sh` out of their edit path.

Because standard input carries the script itself, scripts must not read
from it. Give background processes their own input (`</dev/null`) and
detach them (`setsid`, output redirected) so the exec can finish while
they keep running.

- linux track: scripts run inside the container, as the image's `USER`,
  through a Docker exec, wrapped in `timeout`. They have no network unless
  the scenario declares the `network` privilege. The image must provide
  `bash` and coreutils (`timeout`, `sleep`). `sev` ignores the image's
  `ENTRYPOINT` and `CMD`: the container's main process is a sleeper, and
  services are started by `setup.sh`.
- k8s track: scripts run on the host, as the user running `sev`, with the
  working directory set to the scenario folder so `manifests/` resolves
  relatively. They need `kubectl` on the host and are not sandboxed, so
  keep them to `kubectl` against `$KUBECONFIG` and files under
  `$SEV_SCENARIO_DIR`. Write them for bash 3.2 so they work on macOS.

### Environment variables

| Variable | Available to | Meaning |
|---|---|---|
| `SEV_SCENARIO_ID` | all scripts | e.g. `linux/process/runaway-logger` |
| `SEV_SESSION_ID` | all scripts | e.g. `runaway-logger-3f9a1c2d` |
| `SEV_NONCE` | all scripts | Random hex generated per session and stored only on the host. `setup.sh` can plant it in the environment and `check.sh` can look for it, which lets checks detect deleted or recreated state without trusting anything the user can edit. |
| `SEV_FLAG` | `check.sh` of a `ctf` scenario | The flag submitted with `sev check --flag`, trimmed; empty when none was submitted. Never set for a `fix` scenario. |
| `SEV_SCENARIO_DIR` | k8s scripts | Absolute path of the scenario folder on the host. |
| `SEV_CLUSTER` | k8s scripts and shell | The session's kind cluster name (e.g. `sev-broken-kubelet-3f9a1c2d`). Node containers are named `<SEV_CLUSTER>-control-plane`, `<SEV_CLUSTER>-worker`, etc. |
| `KUBECONFIG` | k8s scripts and shell | The session's own kubeconfig. `sev` never reads or writes `~/.kube/config`. |

### Exit codes and output

| Script | Exit 0 | Exit 1 | Other | Timeout |
|---|---|---|---|---|
| `setup.sh` | ready | error | error | 2 min (linux), 5 min (k8s) |
| `check.sh` | pass | fail | check could not run | 2 min |
| `solution.sh` | fixed | error | error | 3 min |

`check.sh` prints one `FAIL: <reason>` line per problem it finds, in plain
language the user can act on, and `PASS` when everything is in order. It
must be safe to run repeatedly and must not change the environment.

### What a check must reject

A check passes only for fixes that would survive a code review. Checks must
fail on shortcuts that make the symptom go away by weakening security or
destroying evidence, for example `chmod 777`, world-writable files,
disabling a service that should keep running, deleting the data the task
said to keep, or granting `cluster-admin` and wildcard RBAC verbs.

A `task` check holds the same line for what gets built: an object that
has the right name and does not do its job fails, and so does one that
does its job by loosening what the brief constrained (a NetworkPolicy
whose selectors let in more than was asked, a hardened pod that still has
its capabilities, a Secret next to the clear-text value instead of in
place of it).

A `ctf` check holds the same line on the way to the flag: the process or
pod that carried it must be the original one, not a restart, and the
evidence the brief said to keep must still be there. Finding the flag by
destroying the thing it lived in is not a capture.

## Add-ons

Some scenarios need software in the cluster that is neither the subject of
the scenario nor small: a Gateway API controller, later a CNI or a runtime
security agent. Such software is vendored once, under
`scenarios/k8s/_addons/<name>/`, and shared:

| File | Purpose |
|---|---|
| numbered manifests | Upstream files, verbatim below a provenance header, in apply order. Never edited by hand. |
| `install.sh` | A bash file that `setup.sh` sources. It defines one function, `install_<name>`, which applies the manifests in order and waits for each stage, using the caller's `k`, `budget`, `mark` and `die`. It has a bash shebang so that the linters read it; it is not run on its own. |
| `README.md` | Versions, origin and checksum of every file, what a scenario gets, and how to move to a new upstream release. |
| `values.yaml`, `render.sh` | Only where upstream publishes a chart and no manifest: the values, and the script that renders the manifest from the pinned chart. The rendered file is committed; CI runs `render.sh --check` so that it can never drift from the chart and the values. A render must be reproducible, so the values switch off anything the chart would generate at random (certificates). |

A scenario's directory is always `<root>/k8s/<topic>/<name>`, so its
`setup.sh` reaches an add-on at `$SEV_SCENARIO_DIR/../../_addons/<name>`
and dies with a clear message if it is not there. The directory has no
`scenario.yaml`, so `sev` does not list it; the leading underscore keeps
it from ever being a topic. An add-on's install comes out of the five
minutes `setup.sh` has, so it states how long it takes. In `check.sh` the
add-on is collateral: uninstalling or stopping it fails the check.

That path is also how an add-on's users are found. When a file of an
add-on changes, `sev validate --since` (and so CI) validates every scenario
of the track whose scripts name it as `_addons/<name>`; the add-on's
`README.md` is documentation and selects nothing. A scenario must
therefore spell the add-on's name out in `setup.sh`, as above, and not
assemble it from variables.

An add-on that is the cluster's CNI (`cilium`) needs the scenario's
`cluster.yaml` to set `networking.disableDefaultCNI: true`. The node of
such a cluster is NotReady until `setup.sh` has installed the add-on, so
`sev` creates it without waiting for readiness.

Chaos Mesh predates this and is still copied into each scenario that
uses it (`manifests/chaos-mesh/`).

## Security baseline

Every linux scenario container runs with:

- the image's non-root `USER` (refused if the image runs as root),
- all capabilities dropped and `no-new-privileges`,
- 1 CPU, 512 MiB memory with swap disabled, 256 PIDs,
- no network (`--network none`),
- no bind mounts, no volumes, no device access, no Docker socket,
- a tiny init as PID 1 so background processes are reaped.

### Privileges

`privileges` lists the only deviations a scenario may request. `sev` prints
them before starting and asks for confirmation.

| Privilege | Effect |
|---|---|
| `network` | The container gets the default bridge network and egress. |
| `root` | Execs and the shell run as uid 0. Capabilities stay dropped. |

The k8s track does not accept privileges in this phase. kind runs its node
as a privileged Docker container by design; `sev` uses kind's defaults
unchanged and says so before creating a cluster.

## Authoring checklist

- The story, names, scripts and manifests are your own work.
- `setup.sh` leaves the environment broken in exactly one way the brief describes.
- `check.sh` fails before the fix, passes after `solution.sh`, and rejects the
  insecure shortcuts you can think of. Try them.
- In a `ctf` scenario the flag comes from `flag_of` in both `setup.sh` and
  `check.sh`, `solution.sh` finds it rather than computes it, and the brief
  says what must stay intact.
- `shellcheck` is clean for every script and `hadolint` for the Dockerfile.
- `sev validate <id>` exits 0 on your machine.

## Question banks

The two multiple-choice exams are practised with questions, not sandboxes.
A bank is one file, `quizzes/<exam>.yaml`:

```yaml
spec_version: 1
exam: kcsa                             # the file must be named kcsa.yaml
questions:
  - id: kcsa-fundamentals-psa-enforce  # lowercase, dashes, starts with "<exam>-", unique
    domain: kubernetes-security-fundamentals   # a domain of that exam
    question: In which mode does a policy violation cause the Pod to be rejected?   # 15-600 characters
    options:                           # exactly four, all different
      - enforce
      - audit
      - warn
      - restricted                     # a level, not a mode: wrong options are real things
    answer: 1                          # the number of the right option, 1-4
    explanation: In enforce mode policy violations cause the Pod to be rejected. ...   # 20-800 characters
    reference: https://kubernetes.io/docs/concepts/security/pod-security-admission/   # https
```

`sev quiz <exam>` shuffles the options, so the position of the right one
in the file does not matter to the trainee; the tests still require that
it varies. Every answer is appended to `runs.jsonl` as a `quiz` event whose
`scenario_id` is `quiz/<exam>/<question id>`, with the chosen option in
`detail`.

The rules a question must satisfy (original wording, exactly one right
option, an explanation the reference page supports, real distractors) are
in [docs/exam-coverage.md](../docs/exam-coverage.md). `go test
./internal/quiz/` loads the banks in `quizzes/` and fails on a malformed
one, on an exam domain without a question, and on a bank whose right
answer always sits in the same position.

`sev mock <exam>` draws a paper from the same bank in the proportions of
the curriculum and asks it under one clock, with no word on any answer
until the paper is handed in. Each answer is a `quiz` event like any
other; the paper itself is one `mock` event (`scenario_id` `mock/<exam>`,
the score in `detail`). For a hands-on exam the sitting, a playlist of
scenarios with a start and a deadline, is kept in `mock.json` under the
home directory and graded from the `start`, `hint` and `check` events
that fall inside it; when it is over, one `mock` event records the result.
