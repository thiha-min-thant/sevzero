# Contributing

This guide covers working on `sev`, adding scenarios, and authoring quiz questions. All participants agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md); project roles and decision-making are described in [GOVERNANCE.md](GOVERNANCE.md), and the system design is outlined in [docs/architecture.md](docs/architecture.md).

New contributors looking for small, self-contained starter tasks can browse issues labelled [`good first issue`](https://github.com/thiha-min-thant/sevzero/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22) or [`factory:proposed`](https://github.com/thiha-min-thant/sevzero/issues?q=is%3Aissue+is%3Aopen+label%3A%22factory%3Aproposed%22), or add an offline check test under `hack/offline-checks/` or a quiz question under `quizzes/`.

## Originality rule

Every scenario and quiz question must be original work. Do not copy or paraphrase stories, names, scripts, manifests, or check logic from training sites, courses, books, or other repositories. Use fictional service names. Pull requests derived from existing material will be closed.

## Working on `sev`

```bash
make build        # build ./bin/sev
make test         # unit tests with -race
make coverage     # unit tests with -race and >= 80.0% statement coverage gate
make test-docker  # container hardening proof (needs Docker)
make lint         # gofmt, go vet, golangci-lint, shellcheck, pipes, hadolint, actionlint, schema
make vuln         # govulncheck
make validate     # sev validate --all (needs Docker, kind, kubectl)
make changed      # sev validate --since origin/main
```

`make lint` uses local `golangci-lint`, `shellcheck`, `hadolint`, `actionlint`, and `check-jsonschema` when installed, and falls back to pinned tool versions or digest-pinned container images otherwise. CI validates scenarios affected by your diff (changed scenarios, scenarios using a changed add-on, or all scenarios when Go code, `go.mod`, or CI workflows change). Run `bin/sev validate --since origin/main --list` to preview what will run.

Repository layout:

```text
cmd/sev/                  CLI commands (one file per command)
internal/runtime/         Runtime interface; docker/ (Linux) and kind/ (Kubernetes)
internal/scenario/        scenario.yaml loader, schema checks, validate/ runner
internal/policy/          container security baseline (every default and rejection tested)
internal/session/         sessions, timer, transcript, run records
internal/exam/            Kubestronaut exam definitions, domains, and weights
internal/quiz/            question banks and quiz loop
internal/scorecard/       exam readiness calculation
internal/mock/            timed exam sittings and playlists drawn by domain weight
quizzes/<exam>.yaml       multiple-choice question banks
scenarios/<track>/<topic>/<name>/
scenarios/k8s/_addons/    vendored cluster add-ons shared by scenarios (gateway-api, cilium)
spec/                     scenario.yaml JSON Schema and format specification
```

## Coding standards

`sevzero` uses **Go** and **Bash** only. All CLI code, scenarios, tests, and helper scripts must be written in Go or Bash (do not introduce other programming languages). Automated enforcement runs locally via `make lint` and on every push and pull request in `.github/workflows/ci.yml`.

- **Go**: Follow [Effective Go](https://go.dev/doc/effective_go) and [Go Code Review Comments](https://go.dev/wiki/CodeReviewComments). Keep code `gofmt`-clean, pass `go vet` and `golangci-lint` (`.golangci.yml`), and keep third-party dependencies minimal (`cobra`, Docker SDK, YAML, `x/term`; open an issue before adding one).
- **Shell / Bash**: Follow the [Google Shell Style Guide](https://google.github.io/styleguide/shellguide.html). Scripts must enable strict mode (`set -euo pipefail`), pass `shellcheck -S style`, and avoid pipelines ending in `| grep -q` (which trigger SIGPIPE failures under `pipefail`; write `cmd | grep PATTERN >/dev/null` instead).
- **Dockerfiles**: Follow [Dockerfile Best Practices](https://docs.docker.com/build/building/best-practices/). Pin all base images by immutable SHA-256 digest (`FROM image@sha256:...`), run Linux scenarios as a non-root `USER`, and pass `hadolint`.
- **GitHub Actions**: Pin every third-party action to a full 40-character commit SHA, declare minimal `permissions`, and pass `actionlint`.
- **Commits**: Write commit messages with a short imperative subject (optional area prefix such as `fix(scenario): ...`) and a body explaining why.

Automated enforcers run by `make lint` and CI:

| Check | Make target | CI job | Scope |
|---|---|---|---|
| `gofmt -l .` | `make fmt` | `test` | Go formatting |
| `go vet ./...` | `make vet` | `test` | Go static correctness |
| `golangci-lint` (`.golangci.yml`: `govet`, `ineffassign`, `misspell`, `staticcheck`, `unused`) | `make golangci-lint` | `test` | Go coding style and static analysis |
| `shellcheck -S style` | `make shellcheck` | `lint` | Bash scripts across `scenarios/`, `.github/scripts/`, `hack/` |
| `pipes` check | `make pipes` | `lint` | Rejects `\| grep -q` under `pipefail` |
| `hadolint` | `make hadolint` | `lint` | Scenario `Dockerfile` linting |
| `actionlint` | `make actionlint` | `lint` | GitHub Actions workflow linting |
| `check-jsonschema` | `make schema` | `lint` | `scenario.yaml` validation against `spec/scenario.schema.json` |

## Testing policy

Automated tests are required for all substantive changes to `sevzero`:

- **Major new functionality**: Every new CLI command, runtime capability, exam/quiz feature, or scenario MUST include automated tests. Go changes require unit or integration tests (`go test -race ./...`); scenarios require passing `sev validate <id>` and, where applicable, offline grader tests under `hack/offline-checks/`. Security-sensitive changes in `internal/policy` must test every default and rejection.
- **Regression tests for bug fixes**: Every bug fix MUST include an automated regression test (a Go unit test or an offline grader test under `hack/offline-checks/`) that reproduces the bug before the fix and verifies the fix afterward. At least 50% of bug fixes (targeting 100%) must add automated regression tests.
- **Statement coverage threshold**: Go automated test statement coverage MUST remain at or above **80.0%** across the module. This threshold is enforced locally by `make coverage` (`MIN_COVERAGE=80.0`) and automatically on every push and pull request in the CI `test` job.
- **Integration and hardening tests**: CI runs `make test-docker` (container hardening proof), `hack/offline-checks/run.sh`, and `sev validate` against all scenarios affected by a change.

## Adding a scenario

Claude Code skills `/new-linux-scenario` and `/new-k8s-scenario` in `.claude/skills/` walk through these steps and include standalone `scripts/scaffold.sh` generators.

1. Create `scenarios/<track>/<topic>/<name>/` (`track` is `linux` or `k8s`).
2. Write `scenario.yaml`: brief describing the symptom, constraints, and target state without revealing the fix, plus 1–10 progressive hints. Tag exam competencies under `exams:` and move them from Open to Covered in [docs/exam-coverage.md](docs/exam-coverage.md). Declare any `network` or `root` privilege and justify it in the PR.
3. Add environment files: a `Dockerfile` (non-root `USER`, `bash`, coreutils) for Linux, or `cluster.yaml` and `manifests/` for Kubernetes.
4. Write `setup.sh`, `check.sh`, and `solution.sh` per [spec/scenario-format.md](spec/scenario-format.md):
   - `fix`: `setup.sh` breaks the environment; `check.sh` verifies behavior; `solution.sh` applies the fix.
   - `task`: `setup.sh` prepares a healthy starting state; `check.sh` fails initially and grades the built behavior.
   - `ctf`: `setup.sh` hides a nonce-derived flag; `check.sh` grades `SEV_FLAG` and collateral; `solution.sh` recovers and prints the flag last.
   - Chaos faults: use tools from [docs/chaos-engineering.md](docs/chaos-engineering.md), wait for the symptom in `setup.sh`, and reject pausing, silencing, uninstalling, or routing around the tool in `check.sh`.
5. Make `check.sh` reject shortcuts (broad permissions, disabling services, deleting required state, over-broad RBAC, modifying the app instead of the platform). Test at least two shortcuts against a live session and verify clear failure messages.
6. Keep Linux scenarios inside the container; keep Kubernetes scripts restricted to `kubectl` against `$KUBECONFIG` and files under `$SEV_SCENARIO_DIR`.
7. Run `sev validate <id>` and `make lint`.

## Adding quiz questions

KCNA and KCSA banks live in `quizzes/<exam>.yaml` (see [spec/scenario-format.md](spec/scenario-format.md)). The originality rule applies in full.

1. Read the official documentation page first and record it as `reference`.
2. Ensure exactly one option is defensible; rewrite if another option could pass review.
3. Ground `explanation` in the reference, explaining why the answer is right and, where helpful, why distractors are wrong.
4. Run `go test ./internal/quiz/`.

## Developer Certificate of Origin (DCO)

All commits must be signed off under the [Developer Certificate of Origin (DCO) 1.1](https://developercertificate.org/) by including a `Signed-off-by:` trailer with your name and email address:

```bash
git commit -s -m "fix(scenario): ..."
```

CI enforces the `Signed-off-by:` trailer on every non-merge commit in a pull request.

## Pull request checklist

- [ ] Commits are signed off with `git commit -s` (`Signed-off-by:` DCO trailer).
- [ ] The scenario or question is original and uses fictional names.
- [ ] Major new functionality includes automated tests.
- [ ] Bug fix includes a regression test (Go unit test or `hack/offline-checks/`).
- [ ] `make lint`, `make test`, and `make coverage` (>= 80% Go statement coverage) pass.
- [ ] `sev validate <id>` passes locally and the output is included in the PR.
- [ ] `check.sh` rejects at least two insecure or destructive shortcuts (listed in the PR).
- [ ] Quiz questions: `reference` was read and supports the answer and explanation; no second option is defensible.
- [ ] No new dependencies, or an issue agreeing to one.
- [ ] Security-relevant changes (`internal/policy`, runtimes, script handling) are noted in the PR and covered by tests.

## Reporting security issues

Do not open public issues for security vulnerabilities. See [SECURITY.md](SECURITY.md).
