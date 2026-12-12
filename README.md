# sevzero

[![CI](https://github.com/thiha-min-thant/sevzero/actions/workflows/ci.yml/badge.svg)](https://github.com/thiha-min-thant/sevzero/actions/workflows/ci.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/thiha-min-thant/sevzero/badge)](https://scorecard.dev/viewer/?uri=github.com/thiha-min-thant/sevzero)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/17684/badge)](https://www.bestpractices.dev/projects/17684)
[![Release](https://img.shields.io/github/v/release/thiha-min-thant/sevzero?include_prereleases)](https://github.com/thiha-min-thant/sevzero/releases)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Go 1.27.5+](https://img.shields.io/badge/Go-1.27.5+-00ADD8.svg)](go.mod)

Local-first Linux and Kubernetes practice lab. Scenarios run real chaos tools (`stress-ng`, `toxiproxy`, `libfaketime`, `libfiu`, Chaos Mesh, chaoskube) and build tasks in hardened Docker containers or throwaway [kind](https://kind.sigs.k8s.io/) clusters. Each session provides a shell, a timer, and a behavior-based grader, and never touches `~/.kube/config`.

![sevzero demo](docs/assets/demo.gif)

- **156 scenarios** across 28 topics (`62` `fix`, `85` `task`, `5` `ctf`, `4` `guided`) — see [docs/scenarios.md](docs/scenarios.md)
- **360 multiple-choice questions** (`180` KCNA, `180` KCSA)
- **All 6 Kubestronaut exams + LFCS** mapped with domain scorecards and timed mock sittings

`sevzero` is an independent project and is not affiliated with or endorsed by the CNCF or the Linux Foundation; Kubestronaut, KCNA, KCSA, CKA, CKAD, CKS, CKNE, and LFCS are trademarks of the Linux Foundation.

## Quick start

Requires **Docker** (with BuildKit); **Go 1.27.5+** is only needed when building from source or using `go install`. Kubernetes scenarios also need **[kind](https://kind.sigs.k8s.io/) 0.33+** and **`kubectl` 1.36+** ([Prerequisites](#prerequisites)).

```bash
git clone https://github.com/thiha-min-thant/sevzero.git
cd sevzero
make build        # -> ./bin/sev
```

Or install via Homebrew (`brew install thiha-min-thant/tap/sev`), pull the signed container image (`ghcr.io/thiha-min-thant/sevzero`), download a prebuilt binary from [GitHub Releases](https://github.com/thiha-min-thant/sevzero/releases), or run `go install github.com/thiha-min-thant/sevzero/cmd/sev@latest`. After installing the binary, run `sev init` once to clone the scenarios and quiz banks into `~/.sevzero/repo` (auto-discovered from any directory), then run `sev doctor` to check local prerequisites.

Start a scenario or exam workflow:

```bash
./bin/sev start runaway-logger   # Linux lab (~5s, Docker only)
./bin/sev start missing-key      # Kubernetes lab (~1 min kind cluster)
./bin/sev exam                   # all 6 Kubestronaut exams + LFCS readiness
./bin/sev list --exam cka        # hands-on scenarios (cka, ckad, cks, ckne, lfcs)
./bin/sev quiz kcna              # multiple-choice drill (kcna, kcsa)
./bin/sev mock cks               # timed exam sitting
```

Every scenario uses the same loop (`start`, work in the shell, `check`, `stop`):

```text
$ ./bin/sev start runaway-logger
sev@runaway-logger:~$ lsof /var/log/wren/agent.log
sev@runaway-logger:~$ ps -ef --forest
sev@runaway-logger:~$ kill 3020 3061
sev@runaway-logger:~$ exit
$ ./bin/sev check
PASS: the agent is gone, the log is intact and no longer growing
PASSED  elapsed 4m12s of 20m, hints used 0.
$ ./bin/sev stop
```

Use `./bin/sev hint` for progressive hints or `./bin/sev shell` to re-attach.

## Kubestronaut and LFCS exams

Scenarios and question banks map to all six CNCF Kubestronaut exams, including CKNE (required from 15 February 2027), plus the Linux Foundation Certified System Administrator (LFCS) exam across Docker-compatible Linux domains:

| Exam | Format | Time | Scenarios | Questions | Domains | Name |
|---|---|---|---:|---:|---|---|
| `kcna` | multiple-choice | 90m | 0 | 180 | 4/4 | Kubernetes and Cloud Native Associate |
| `kcsa` | multiple-choice | 90m | 0 | 180 | 6/6 | Kubernetes and Cloud Native Security Associate |
| `cka` | hands-on | 120m | 73 | 0 | 5/5 | Certified Kubernetes Administrator |
| `ckad` | hands-on | 120m | 47 | 0 | 5/5 | Certified Kubernetes Application Developer |
| `cks` | hands-on | 120m | 36 | 0 | 6/6 | Certified Kubernetes Security Specialist |
| `ckne` | hands-on | 120m | 47 | 0 | 5/5 | Certified Kubernetes Network Engineer |
| `lfcs` | hands-on | 120m | 34 | 0 | 5/5 | Linux Foundation Certified System Administrator |

- `sev exam <exam>` shows domain weights and progress.
- `sev mock <exam>` draws a domain-weighted sitting (60 questions for `kcna`/`kcsa`; a playlist filling 90% of the clock for hands-on exams). Pass `--short` to prefer `<= 15m` scenarios while preserving domain weights, `--warm` to reuse a single warm `kind` cluster across compatible scenarios, and use `sev mock next` to advance; cluster and scenario startup time is credited back to the mock clock.
- Readiness and mock scores measure practice on this repository's material, not an exam prediction. See [docs/exam-coverage.md](docs/exam-coverage.md) for the competency map and VM-only topics.

## Commands

| Command | Description |
|---|---|
| `sev list [--json] [--exam <exam>]` | List scenarios and active sessions. |
| `sev start <scenario> [--no-shell] [--yes]` | Build or break the environment and open a shell. |
| `sev shell [--node <node>]` | Re-attach to the session, or attach to a kind node container (`worker`, `control-plane3`, ...). |
| `sev check [--flag sev{...}]` | Grade a fix, build task, or CTF flag. |
| `sev hint [--all]` | Reveal the next hint (recorded in run history). |
| `sev stop [--all]` | Tear down the container or kind cluster. |
| `sev exam [<exam>]` | Show all Kubestronaut and LFCS exams or one exam's domain scorecard. |
| `sev next <exam> [--start] [--short] [--level <lvl>] [--json]` | Recommend (and optionally start) the highest-impact next scenario or quiz domain based on your progress. |
| `sev quiz <exam> [--count N] [--all] [--domain <slug>]` | Practise multiple-choice questions with explanations and doc links. |
| `sev mock [<exam>\|interview] [--minutes N] [--questions N] [--short] [--warm] [--end]` | Start or inspect a timed exam sitting or mixed Linux + Kubernetes interview drill (`interview` defaults to 60 minutes). |
| `sev mock next [--stop-previous] [--no-shell]` | Stop a passed mock session and start the next unpassed scenario. |
| `sev history [--exam <exam>] [--failed] [--limit N] [--json]` | Show recent runs, pass rate, average solve time, and weakest exam domains. |
| `sev review [<session-id\|scenario>] [--tail N] [--raw]` | Review a session's post-mortem summary (outcome, timing, hints, command count, top tools) and recorded shell transcript. |
| `sev init [--dir <path>] [--ref <tag\|branch>]` | Clone or update scenarios and quizzes into `~/.sevzero/repo`. |
| `sev validate <scenario> \| --all \| --since <rev> [--list]` | Verify start -> fail -> solution -> pass -> stop. |
| `sev doctor` | Check local prerequisites (scenarios, quizzes, Docker, kind, kubectl, host tools). |
| `sev version` | Print the `sev` version and Go runtime info. |

Scenarios accept a full ID (`k8s/config/missing-key`), `topic/name`, or an unambiguous short name (`missing-key`). Use `--session` when running multiple sessions. State and logs live in `~/.sevzero` (override with `--home` or `SEV_HOME`).

## Prerequisites

| Resource | Linux scenarios | Kubernetes scenarios |
|---|---|---|
| CPU | 1 core (2 recommended) | 2 cores to Docker (4 recommended) |
| Memory | 512 MiB cap, 2 GiB to Docker | 4 GiB to Docker (8 GiB recommended) |
| Disk | ~150 MiB per image | ~6 GiB (kind, Cilium, Gateway API, Chaos Mesh) |
| Arch | `amd64` or `arm64` | `amd64` or `arm64` |

- **OS:** macOS or Linux (Windows via WSL 2); `script(1)` records shell transcripts. On macOS, allocate Docker Desktop VM resources or run `colima start --cpu 4 --memory 8`.
- **Core tools:** Go 1.27.5+ and Docker with BuildKit (Docker Desktop, Colima with `docker-buildx`, or Docker Engine 23+); respects your active `docker context`. Images are multi-arch and digest-pinned.
- **Kubernetes tools:** `kind` 0.33+, `kubectl` 1.36+, and `bash` 3.2+ (`jq` is not needed). Seven TLS scenarios also use host `openssl`, and `k8s/workloads/install-with-helm` uses `helm` on `PATH` (see [docs/scenarios.md#extra-host-tools](docs/scenarios.md#extra-host-tools)).
- **Linting:** `make lint` falls back to pinned Docker images for `shellcheck`, `hadolint`, and schema validation.

## Security model

Linux scenario containers run as non-root with all capabilities dropped, `no-new-privileges`, 1 CPU, 512 MiB memory (no swap), 256 PIDs, `--network none`, and no host mounts or Docker socket. Extra privileges (`network`, `root`) must be declared in `scenario.yaml` and confirmed before starting. Reference solutions stream over stdin and are never copied into the environment. See [SECURITY.md](SECURITY.md).

## Verification

Every pull request and push to `main` is verified in [GitHub Actions](https://github.com/thiha-min-thant/sevzero/actions/workflows/ci.yml):

- **End-to-end scenarios:** `sev validate` runs affected scenarios (or all 136 when shared code changes) through `start -> check fails -> solution -> check passes -> stop` across Linux containers and live kind clusters.
- **Offline grader suites:** 49 `check.sh` regression suites under `hack/offline-checks/` test edge cases and anti-cheat paths.
- **Go tests and security:** `go vet`, `go test -race` (including live Docker daemon sandbox verification), and `govulncheck`.
- **Static analysis and supply chain:** `shellcheck`, `hadolint`, JSON schema validation, reproducible Cilium add-on rendering, and weekly [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/thiha-min-thant/sevzero) checks.

## Documentation

- [docs/architecture.md](docs/architecture.md) — system architecture, execution flow, and release milestones
- [docs/scenarios.md](docs/scenarios.md) — full 136-scenario catalog and shared Kubernetes add-ons
- [docs/exam-coverage.md](docs/exam-coverage.md) — Kubestronaut and LFCS curriculum mapping and runtime boundaries
- [docs/chaos-engineering.md](docs/chaos-engineering.md) — chaos injector architecture and sandbox compatibility
- [spec/scenario-format.md](spec/scenario-format.md) — scenario directory contract, types, and scripts
- [CONTRIBUTING.md](CONTRIBUTING.md) — originality rule, coding standards, testing policy, and scenario skills
- [GOVERNANCE.md](GOVERNANCE.md) & [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) — project governance, roles, and community standards

## Roadmap

- Deeper two-direction (repair + build) coverage across Kubestronaut and LFCS competencies.
- Full Linux VM runtime (`v1.0.0`) for VM-only topics (AppArmor, `kubeadm` cluster upgrades, `systemd`, LVM, and kernel/sysctl).

## Feedback

- **Questions and ideas:** start a thread in [GitHub Discussions](https://github.com/thiha-min-thant/sevzero/discussions).
- **Try to break a check:** if a shortcut or cheat passes `sev check`, report it with [A shortcut passed the check](https://github.com/thiha-min-thant/sevzero/issues/new?template=shortcut_passed.yml).
- **Bug or flaky scenario:** [open a bug report](https://github.com/thiha-min-thant/sevzero/issues/new?template=bug_report.yml).
- **New scenario:** [propose a scenario](https://github.com/thiha-min-thant/sevzero/issues/new?template=new_scenario.yml).
- **Security vulnerability:** report privately via [GitHub Security Advisories](https://github.com/thiha-min-thant/sevzero/security/advisories/new) — see [SECURITY.md](SECURITY.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
