# Contributing

Thanks for helping people get better at fixing broken systems. This file
covers how to work on `sev` itself and how to add scenarios.

## The originality rule

Every scenario in this repository is original work. Do not copy stories,
names, scripts, manifests or check logic from training sites, courses,
books or other repositories, and do not paraphrase their exercises. Write
the incident you have seen or can imagine, with your own fictional service
names. Pull requests that look derived from existing material will be
closed, however good they are.

## Working on sev

```bash
make build        # bin/sev
make test         # unit tests, race detector on
make test-docker  # the container hardening proof (needs Docker)
make lint         # gofmt, go vet, shellcheck, hadolint, scenario.yaml schema
make vuln         # govulncheck
make validate     # sev validate --all (needs Docker, kind, kubectl)
make changed      # sev validate --since origin/main: what your change can affect
```

`make lint` uses local `shellcheck`, `hadolint` and `check-jsonschema` when
they are installed and falls back to pinned container images otherwise.
CI runs the same steps, so a green `make lint test validate` locally means
a green pull request. For a pull request CI validates what the change can
affect and says which scenarios and why in the summary of its first job:
the scenarios whose own files changed, the ones that install a changed
add-on, and all of them when Go code, `go.mod` or the workflow changed.
`make changed` does the same on your machine, and
`bin/sev validate --since origin/main --list` only prints the list.

Layout:

```
cmd/sev/                  one file per command
internal/runtime/         the Runtime interface both runtimes implement
internal/runtime/docker/  Linux scenarios in a hardened container
internal/runtime/kind/    Kubernetes scenarios in a kind cluster
internal/scenario/        scenario.yaml loader and validation; validate/ runs the loop
internal/policy/          the security baseline; changes here need tests
internal/session/         sessions, timer, transcript, run records
internal/exam/            the six Kubestronaut exams: domains and weights
internal/quiz/            question banks and the ask loop
internal/scorecard/       readiness per exam from the run records
quizzes/<exam>.yaml       multiple-choice questions
scenarios/<track>/<topic>/<name>/
spec/                     scenario.yaml JSON Schema and the format document
```

Guidelines:

- `gofmt`, `go vet` and the race detector must be clean.
- New behaviour comes with tests. The policy package in particular has a
  test for every default and every rejection; keep it that way.
- Dependencies are deliberately few (cobra, the Docker SDK, a YAML library,
  `x/term`). Open an issue before adding one.
- Commit messages: a short imperative subject, optionally prefixed with the
  area (`feat(runtime/kind): ...`, `fix(scenario): ...`), and a body that
  says why.

## Adding a scenario

Two Claude Code skills in `.claude/skills/` walk through the steps below
and scaffold a conforming directory: `/new-linux-scenario` and
`/new-k8s-scenario` (their `scripts/scaffold.sh` also works on its own).

1. Pick a track (`linux` or `k8s`), a topic (`process`, `rbac`, `disk`,
   `networking`...) and a short name. Create
   `scenarios/<track>/<topic>/<name>/`.
2. Write `scenario.yaml`. The brief should read like the message that
   paged you: what is wrong, what must not be done, what "fixed" means. It
   must not reveal the fix. Add one to ten hints that get progressively
   more specific.
3. Build the environment: a `Dockerfile` (Linux: non-root `USER`, `bash`,
   coreutils) or `cluster.yaml` plus `manifests/` (Kubernetes).
4. Write `setup.sh` to create the broken state, `check.sh` to grade it and
   `solution.sh` with the reference fix. The contract (stdin streaming,
   environment variables, exit codes, timeouts) is in
   [spec/scenario-format.md](spec/scenario-format.md). A capture-the-flag
   scenario (`type: ctf`) follows the same files: `setup.sh` hides a flag
   derived from the session nonce, `check.sh` grades the flag it gets in
   `SEV_FLAG` together with the collateral, and `solution.sh` finds the
   flag the trainee's way and prints it last (the "Flags" section of the
   spec). A build task (`type: task`) also follows the same files: `setup.sh`
   prepares a healthy starting state, `check.sh` fails on it because
   nothing is built yet and afterwards grades what was built by how it
   behaves, and `solution.sh` builds it (the "Tasks" section of the spec).
   If the fault is injected by a chaos engineering tool (stress-ng,
   toxiproxy, libfaketime, libfiu, Chaos Mesh, chaoskube, ...), follow
   [docs/chaos-engineering.md](docs/chaos-engineering.md): only tools in its
   compatibility matrix work under the sandbox, the setup waits for the
   symptom with its own deadline, and the check rejects pausing, silencing
   or uninstalling the tool as well as routing the application around it.
5. Make `check.sh` reject the shortcuts: loosening permissions, disabling
   what should keep running, deleting what the brief said to keep,
   granting broad RBAC, changing the application instead of the platform.
   Try each one against a running session and confirm `sev check` fails
   with a message that explains why.
6. Run `sev validate <id>` until it passes, then `make lint`.
7. Do not touch anything on the host from a Linux scenario; the container
   is the sandbox. Kubernetes scripts run on the host, so keep them to
   `kubectl` against `$KUBECONFIG` and files under `$SEV_SCENARIO_DIR`.

Declare any extra privilege (`network`, `root`) in `scenario.yaml` and
explain in the pull request why the scenario cannot work without it.

If the scenario rehearses a competency of one of the six Kubestronaut
exams, tag it (`exams:` in `scenario.yaml`, see "Exam tags" in the spec)
and move that competency from "Open" to "Covered by" in
[docs/exam-coverage.md](docs/exam-coverage.md).

## Adding quiz questions

KCNA and KCSA are multiple-choice exams; their material is in
`quizzes/<exam>.yaml` (format: "Question banks" in
[spec/scenario-format.md](spec/scenario-format.md)). The originality rule
applies in full: write your own question about a fact, never reproduce or
paraphrase one from an exam, a course or a question collection. For every
question:

1. Open the page of the official documentation that settles the answer
   first, and write the question from it. That page is the `reference`.
2. Exactly one option is right. If a second option could be defended in a
   review, change the question until it cannot.
3. The `explanation` says why the right option is right in words the
   reference supports, and where it helps, why the tempting one is wrong.
4. `go test ./internal/quiz/` passes.

## Pull request checklist

- [ ] The scenario is original and the names are fictional.
- [ ] `make lint test` is green.
- [ ] `sev validate <id>` passes on your machine, and the output is in the PR.
- [ ] `check.sh` fails on at least two insecure or destructive shortcuts, and
      you list which ones you tried.
- [ ] Quiz questions: the reference page was read and supports the answer
      and the explanation; no second option is defensible.
- [ ] No new dependencies, or an issue agreeing to one.
- [ ] Security-relevant changes (policy, runtimes, script handling) are
      called out in the description and covered by tests.

## Reporting security issues

Please do not open public issues for vulnerabilities. See
[SECURITY.md](SECURITY.md).
