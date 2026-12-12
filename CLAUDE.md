# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

sevzero is a local-first chaos engineering lab for Linux and Kubernetes
that doubles as interview and exam practice. `sev` (Go, `cmd/sev`) starts
a deliberately broken environment, gives the trainee a shell, and grades
the fix with the scenario's `check.sh`, which only accepts fixes a code
reviewer would sign off on. A `task` scenario starts a healthy environment
instead and grades what the trainee builds in it. Linux scenarios run in a hardened container
(non-root, all capabilities dropped, no network); Kubernetes scenarios run
in a throwaway kind cluster with a session-private kubeconfig.

The project is organized around four core pillars:

1. **Hands-on Linux & Kubernetes troubleshooting** (`fix`, `task`, `ctf`, and `guided` scenarios).
2. **CNCF Kubestronaut exams** (`KCNA`, `KCSA`, `CKA`, `CKAD`, `CKS`, `CKNE`).
3. **Linux Foundation LFCS** — LFCS exam registry and Linux scenarios (Docker-compatible domains first; `systemd`, LVM, and kernel topics via the `v1.0.0` VM runtime).
4. **SRE / DevOps / Platform interview prep** — timed mixed drills and `sev review` transcript post-mortems.

Read these before touching scenarios:

- `spec/scenario-format.md`: the contract (file layout, stdin-streamed
  scripts, exit codes, timeouts, environment variables, privileges).
- `docs/chaos-engineering.md`: how chaos tools inject faults, the
  compatibility matrix against the sandbox, the authoring pattern, the
  coverage table by failure domain.
- `CONTRIBUTING.md`: the originality rule and the pull request checklist.
- `docs/exam-coverage.md`: how material maps to the six Kubestronaut
  exams, what readiness means, and the competency-by-competency gap table.

## Layout

```
cmd/sev/                 one file per command
internal/policy/         the security baseline; every default has a test
internal/grader/         declarative Go scenario grader (optional checks.yaml)
internal/runtime/        docker (linux), kind (k8s), and vm (Lima) runtimes
internal/scenario/       scenario.yaml loader; validate/ runs the loop
internal/exam/           the six exams: domains, weights, competencies
internal/quiz/           question bank loader and the ask loop
internal/scorecard/      readiness per exam from runs.jsonl
internal/mock/           timed sittings: a paper or a playlist drawn by domain weight
scenarios/<track>/<topic>/<name>/   one scenario per directory
scenarios/k8s/_addons/<name>/       vendored software several scenarios install (gateway-api, cilium)
quizzes/<exam>.yaml      multiple-choice questions (kcna, kcsa)
spec/                    JSON Schema and the format document
docs/                    design records
hack/offline-checks/     Go offline tests of check.sh against a stand-in for kubectl (run by CI)
hack/quiz/               add.go, which adds a batch of questions to a bank
hack/tools/              Go CI, release, and scaffolding tools (ciplan, factoryguard, factorylabels, renderformula, scaffold)
.claude/skills/          new-linux-scenario, new-k8s-scenario (scaffold + workflow)
```

## Commands

```bash
make build        # bin/sev
make test         # go test -race
make lint         # gofmt, vet, shellcheck -S style, hadolint, scenario.yaml schema
bin/sev validate <id>   # start, check must fail, solution, check must pass, stop
bin/sev validate --since origin/main [--list]   # what a change can affect; what CI runs for it
bin/sev validate --all  # everything; what CI runs when Go code, go.mod or the workflow changed
```

`make lint test` green locally means a green pull request. `sev validate`
needs Docker; k8s scenarios also need kind and kubectl.

## Rules that are not obvious from the code

- Go is the primary programming language in this repository (CLI, runtimes,
  CI planners, guardrails, release tools, and tests). Use Bash only where
  shell is the best fit: guest-side `setup.sh`, exam-ready `solution.sh`,
  thin shell wrappers, and OS/CLI-heavy scenario checks.
- Scenarios are filed by failure domain (`networking`, `workloads`,
  `rbac`, `load`, `time`, `io`...), never by tool. Wherever the fault is a
  runtime one, the scenario uses the real chaos tool that injects it
  (stress-ng, toxiproxy, libfaketime, libfiu, Chaos Mesh, chaoskube).
  Configuration mistakes stay hand-made. Only tools in the compatibility
  matrix are admitted; the sandbox baseline is never relaxed for a tool.
- Every scenario is original and set in one fictional universe. The
  company is Ledger (namespace `ledger`, `ledger-config`, `ledger-db`,
  `/var/lib/ledger`); its product workloads are `phoenix-<role>`
  (`phoenix-api`, `phoenix-web`, `phoenix-gateway`, `phoenix-reporter`...);
  its platform tooling is `wren-<role>` (the Wren agent, `wren-certd`,
  `wren-soak`) plus `tickd`. Two names, no more. Scenario ids and titles
  stay plain and recognisable; the character is in what the trainee meets
  in `ps`, logs and `kubectl get pods`. No stories or scripts derived from
  training sites or courses.
- `setup.sh` waits for the symptom, not for the tool, under its own
  deadline inside the runtime's kill (120 s linux, 300 s k8s; the kind
  runtime discards a timed-out setup's output).
- `check.sh` never changes the environment, prints one actionable
  `FAIL:` line per problem, and grades in four parts: symptom gone,
  injection removed rather than hidden, collateral intact, nothing the
  trainee can write trusted on its own (the session nonce is paired with
  a fact the trainee cannot forge, such as process start time relative to
  PID 1 or a Deployment's generation).
- Scripts are streamed to `bash -s`: they must never read stdin, and
  background processes are started with `setsid ... </dev/null`.
- Scripts run under `pipefail`, and a reader that exits at its first match
  ends a writer that is still writing with SIGPIPE: the pipeline then
  fails although it matched. Write `cmd | grep PATTERN >/dev/null`, never
  `cmd | grep -q PATTERN` (`make lint` refuses it), and put `head -n 1`
  only after a writer that has finished (a variable, `sort`).
- k8s scripts run on the host: bash 3.2 (macOS), `kubectl` only, no `jq`.
  Chaos Mesh CRDs need `kubectl apply --server-side`; the vendored tree
  under `manifests/chaos-mesh/` is never edited by hand, and its
  `kube-webhook-certgen patch` Job carries no `--cert-name`/`--key-name`.
- Never hard-code `x86_64-linux-gnu`; resolve library paths with a glob.
- No hint, fingerprint or check may rely on attaching a debugger to a
  process the trainee did not start (`strace -p` fails under Yama).
- Before declaring a scenario done, start a session and try the
  shortcuts in the skills' `references/shortcuts.md`; each must FAIL.
- Exam tags (`exams:` in `scenario.yaml`) and quiz questions follow the
  curricula in `internal/exam`, which are transcribed from
  github.com/cncf/curriculum; never tag from memory of an older syllabus.
  A quiz question has exactly one right option and an `explanation` that
  the `reference` page supports in its own words; check the page before
  writing the question, not after. Questions are original, like scenarios.
- A `task` scenario (build, not repair) follows "Tasks" in the spec: the
  brief names everything that is graded, the check grades behaviour before
  fields (a caller's log, `/proc` inside the container, a server-side dry
  run), an object the trainee edits is graded on identity (nonce) and on
  what had to stay (image and command, compared with the manifest through
  a client-side dry run), never on generation. That manifest holds the one
  object: the dry run prints the fields once for every object in a file
  (`scheduling/two-and-two`). Shell loops that are PID 1 of a pod the
  trainee will replace carry `trap 'exit 0' TERM`, or the old pod lingers
  for the whole grace period and is still "a pod in the namespace" when
  the check looks.
- A check that counts failed calls in a caller's log needs a log that is
  clean to begin with and that stays the caller's: the caller is quiet
  until its first answer, `setup.sh` rolls the server out before it applies
  the caller, dies if the caller logged a failure and puts a hash of the
  caller pod's UID with the nonce on the namespace. `check.sh` reads the
  whole log of that pod and no other (a replaced pod, or a restarted
  container, fails), so a missed call is not forgiven with time. A server
  whose pods get replaced during the task carries `lifecycle.preStop.sleep`.
  A caller of a name that did not exist yet keeps failing for up to thirty
  seconds after the Service appears (CoreDNS caches the negative answer);
  the FAIL line says so and the solution waits.
- What an account may do is asked of the API server with `kubectl auth
  can-i --as`, and a subresource is named with `--subresource=status`:
  after a slash can-i reads a resource name, so `patch
  reportschedules/status` asks about the ReportSchedule called status and
  answers no although the Role is right (`extensions/never-scheduled`). A
  workload that calls the API with curl sends a user agent of its own
  (`-A wren-operator/1.0`): to one that begins with `curl` the API server
  answers with indented JSON, which patterns written for one line miss.
- Software a scenario needs in the cluster but is not about (a Gateway API
  controller) lives once under `scenarios/k8s/_addons/<name>/` and is
  installed by sourcing its `install.sh` from `setup.sh` ("Add-ons" in the
  spec). The vendored manifests are never edited by hand; a version bump
  replaces all of them from the same upstream tags and updates the
  checksums in the add-on's README. `check.sh` treats the add-on as
  collateral.
- Gateway API scenarios (`k8s/gateway/*`): the controller creates a
  Service `<gateway>-nginx` per Gateway, which is what in-cluster callers
  use; a Gateway or HTTPRoute that must stay untouched is graded on nonce
  and generation 1 (annotations do not move a custom resource's
  generation); what the controller decided is read from status
  (`Programmed` on the Gateway, `Accepted` and `ResolvedRefs` under
  `status.parents` of the route), and the verdict is still the caller's
  log. The controller keeps a Secret of its own beside every Gateway
  (`<gateway>-nginx-agent-tls`, type `kubernetes.io/tls`), so a check that
  looks for a copied private key compares content and never counts the
  Secrets of a type (`gateway/certificate-next-door`).
- Cilium scenarios: `cluster.yaml` sets `networking.disableDefaultCNI:
  true` and `setup.sh` calls `install_cilium` before it waits for any pod.
  `10-cilium.yaml` is generated by the add-on's `render.sh` from the
  pinned chart and `values.yaml` and checked by CI; change the values or
  the pin and re-render, never the manifest. Hubble is read with
  `kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe`
  (no relay, one node). A check that singles out one pod among identical
  ones stores hashes of the others' UIDs with the nonce, never the name or
  UID of the odd one, and its FAIL lines do not name it either.
- A k8s scenario that changes a file on the node does it from a pod that
  names its node itself (`nodeName`, so it runs with no scheduler) and
  mounts the directory by hostPath, and writes the new file beside the
  watched directory before moving it in (`control-plane/pending-forever`).
  What a static pod runs with is read from its mirror pod. Under `set -e`
  a read that can fail while the kubelet replaces a mirror pod, and a
  `grep -c` that may count zero, end in `|| true`. A fault that stops the
  kubelet is out of reach: the scripts have kubectl only.
- The etcd image has `etcdctl` and `etcdutl` and no shell. `snapshot
  status` is `etcdutl`'s since etcd 3.6; `etcdctl`, asked for it, prints
  its help and exits 0. A script reads the revision out of `etcdutl
  snapshot status -w json` and never goes by how a tool in that image
  exits (`control-plane/snapshot-of-etcd`).
- A `cluster.yaml` may list worker nodes (`workloads/agent-on-every-node`:
  a control plane and two workers, the same pinned image on each). kind
  waits for the control plane only, so `setup.sh` waits for every node to
  be Ready; and the control plane keeps its `NoSchedule` taint only when
  it is not alone. A check that grades what nodes look like reads the one
  field it means: the node controller adds taints of its own.
- A scheduling scenario does not depend on the host's CPUs. What is scarce
  is an extended resource that `setup.sh` advertises in the node's status
  (`kubectl patch node --subresource=status`, `status.capacity`) and waits
  to see in `allocatable` (`scheduling/first-in-line`). Replicas are
  gathered on one node by cordoning the others while they are placed
  (`scheduling/fast-disks-only`). A topology spread constraint counts the
  old revision's Pods during a rollout unless it carries `matchLabelKeys:
  [pod-template-hash]` (`scheduling/two-and-two`).
- `kubectl rollout undo` replaces a Deployment's annotations with those of
  the ReplicaSet it returns to. A setup that marks a Deployment and then
  starts a release waits until the controller has copied the marks to the
  current ReplicaSet (`k8s/workloads/stuck-rollout`).
- CI validates what a change can affect, not everything
  (`internal/scenario/affected`, applied by `hack/tools/ciplan`): a
  scenario whose own files changed, the scenarios whose scripts name a
  changed add-on as `_addons/<name>`, and every scenario when Go code,
  `go.mod`, anything under `.github/` or a path the rules do not know
  changed. Documentation, `quizzes/`, `spec/`, `.claude/`, `hack/` and the
  Makefile validate nothing. A file that several scenarios share outside
  an add-on makes the whole track run, so shared software goes into an
  add-on. A push to `main` is compared with the commit before it; `gh
  workflow run ci.yml --ref <branch>` validates everything, and is what to
  run after a change that the rules cannot see (a new runner image, a
  registry that moved).
- A check that grades a launcher, wrapper or script the trainee repairs
  does not stop at the attributes of the process it finds (nice, limits,
  affinity): a hand-started process has the same attributes. It runs the
  launcher the way a real run does, without an environment variable only
  the probe sets, and requires a marker or parent the launcher alone
  produces (`process/batch-at-full-priority`).
- All code, scenarios, tests, and helper scripts use **Go and Bash only**; do not introduce other programming languages.
- `sev exam` readiness and a `sev mock` score are statements about
  practice on this repository's material, never a promise about an exam
  result; keep the wording that way in output and docs. Pass marks in
  `internal/exam` follow the Linux Foundation's FAQ pages, are printed for
  orientation only, and stay 0 where the FAQ states none (CKNE).
- A check that runs `git` in a repository the trainee works in treats
  the repository's config, index and refs as trainee-written: it clears
  the global and system config, ignores replace refs, forces
  `core.fsmonitor=false` and `status.showUntrackedFiles=all`, fails on
  assume-unchanged flags, `core.hooksPath` and a moved push URL, and
  grades history on the bare remote by parents recorded at setup
  (`files/git-hotfix-release`, PR 110).

## Adding a scenario

Use `/new-linux-scenario` or `/new-k8s-scenario`. They scaffold a
conforming directory and walk through the loop above. Add the row to
`docs/scenarios.md` and bump the counts in `README.md` and `docs/scenarios.md`;
tag the exam domains it rehearses and update the table in
`docs/exam-coverage.md`; put the `sev validate` output and the tried shortcuts
in the pull request.

## Factory

- On a `factory/*` branch, the `factory:go` label counts as the request
  to open a draft pull request (the one exception to "Do not open a pull
  request unless asked" below).
- Agents never touch `.github/**`, vendored manifests
  (`manifests/chaos-mesh/`, rendered `scenarios/k8s/_addons/*`), or
  `internal/policy`.
- Agents never merge, approve, or mark pull requests ready.
- See `docs/factory.md` for architecture, guardrails, and rollout phases.

## Git

- Branch from `main`; never commit to `main` directly.
- Commit messages: short imperative subject, optionally prefixed with the
  area, a body that says why, and a DCO `Signed-off-by:` trailer (`git commit -s`).
  No AI/tool attribution trailers. Write the message to a file and read it before
  `git commit -s -F`: a message that has been pushed stays as it is.
- Do not open a pull request unless asked. Squash-merge on GitHub gives
  `main` a signed merge commit.
