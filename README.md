# sevzero

A local-first Linux and Kubernetes practice lab. Real chaos tools (`stress-ng`,
`toxiproxy`, `libfaketime`, `libfiu`, Chaos Mesh, chaoskube) and hands-on build
tasks run in hardened containers or throwaway [kind](https://kind.sigs.k8s.io/)
clusters; you get a shell, a clock, and a grader that only accepts fixes you
could defend in a code review. Everything runs locally and never touches
`~/.kube/config`.

- **123 scenarios** across 25 topics (51 `fix`, 67 `task`, 5 `ctf`) — see the full catalog in [docs/scenarios.md](docs/scenarios.md)
- **360 multiple-choice questions** (`kcna` and `kcsa`, 180 each)
- **All 6 Kubestronaut exams** mapped with scorecards and timed mock sittings

## Quick start

### 1. Build `sev`

Requires **Docker** (with BuildKit) and **Go 1.27+**. Kubernetes scenarios also
need **[kind](https://kind.sigs.k8s.io/) 0.33+** and **`kubectl` 1.36+** (see
[Prerequisites](#prerequisites) for details).

```bash
git clone https://github.com/thiha-min-thant/sevzero.git
cd sevzero
make build        # -> ./bin/sev
```

*(You can also run `go install github.com/thiha-min-thant/sevzero/cmd/sev@latest`,
then run `sev` from a checkout or point `--scenarios` / `--quizzes` at it.)*

### 2. Pick where to start

- **Fastest first lab (Linux, ~5s, Docker only):**
  ```bash
  ./bin/sev start runaway-logger
  ```
- **First Kubernetes lab (~1 min kind cluster):**
  ```bash
  ./bin/sev start missing-key
  ```
- **Practising for a Kubestronaut exam:**
  ```bash
  ./bin/sev exam                 # see all 6 exams and your readiness
  ./bin/sev list --exam cka      # hands-on scenarios for CKA (or ckad, cks, ckne)
  ./bin/sev quiz kcna            # multiple-choice drill (or kcsa)
  ./bin/sev mock cks             # timed exam sitting
  ```

### 3. The loop

Every scenario follows the same four commands: `start` → fix inside the shell →
`check` → `stop`:

```text
$ ./bin/sev start runaway-logger
The log that would not stop  (linux/process/runaway-logger)
Level: intermediate   Time limit: 20m   Type: fix
...
sev@runaway-logger:~$ lsof /var/log/wren/agent.log
sev@runaway-logger:~$ ps -ef --forest
sev@runaway-logger:~$ kill 3020 3061
sev@runaway-logger:~$ exit

$ ./bin/sev check
PASS: the agent is gone, the log is intact and no longer growing
PASSED  elapsed 4m12s of 20m, hints used 0.

$ ./bin/sev stop
```

Stuck? Run `./bin/sev hint` for progressive nudges, or `./bin/sev shell` to
re-attach.

## Kubestronaut exams

`sev` maps its scenarios and question banks to all six CNCF Kubestronaut exams
(including CKNE, required from 15 February 2027):

```text
$ ./bin/sev exam
EXAM  FORMAT           TIME  SCENARIOS  QUESTIONS  DOMAINS  READINESS  NAME
kcna  multiple-choice  90m   0          180        4/4      0%         Kubernetes and Cloud Native Associate
kcsa  multiple-choice  90m   0          180        6/6      0%         Kubernetes and Cloud Native Security Associate
cka   hands-on         120m  66         0          5/5      0%         Certified Kubernetes Administrator
ckad  hands-on         120m  38         0          5/5      0%         Certified Kubernetes Application Developer
cks   hands-on         120m  32         0          6/6      0%         Certified Kubernetes Security Specialist
ckne  hands-on         120m  43         0          5/5      0%         Certified Kubernetes Network Engineer
```

- `sev exam <exam>` shows every domain, its weight, and your progress.
- `sev mock <exam>` runs a timed sitting drawn by domain weight (60 questions
  for `kcna`/`kcsa`; a scenario playlist filling 90% of the clock for
  hands-on exams). Pass `--short` on hands-on mocks to prefer `<= 15m`
  scenarios while preserving domain weights, use `sev mock next` to step
  through the playlist, and cluster/scenario startup time during `sev start`
  or `sev mock next` is automatically credited back to the mock clock.
- Readiness and mock scores measure practice on this repository's material, not
  an exam prediction. See [docs/exam-coverage.md](docs/exam-coverage.md) for the
  competency-by-competency map and the few runtime-bounded topics that require a
  full Linux VM.

## Commands

| Command | What it does |
|---|---|
| `sev list [--json] [--exam <exam>]` | List available scenarios and active sessions. |
| `sev start <scenario> [--no-shell] [--yes]` | Build/break the environment and open a shell. |
| `sev shell [--node <node>]` | Re-attach to the active session, or attach directly to a Kubernetes kind node container (`worker`, `control-plane3`, ...). |
| `sev check [--flag sev{...}]` | Grade your fix, built task, or CTF flag. |
| `sev hint [--all]` | Reveal the next hint (recorded in your run history). |
| `sev stop [--all]` | Tear down the container or kind cluster. |
| `sev exam [<exam>]` | Show the six exams, or one exam's domain scorecard. |
| `sev quiz <exam> [--count N] [--all] [--domain <slug>]` | Practise multiple-choice questions with explanations and doc links. |
| `sev mock [<exam>] [--minutes N] [--questions N] [--short] [--end]` | Start or check a timed mock sitting (`--short` prefers `<= 15m` hands-on scenarios; startup time is credited to the clock). |
| `sev mock next [--stop-previous] [--no-shell]` | Stop a passed mock session and start the next unpassed scenario in the active sitting. |
| `sev validate <scenario> \| --all \| --since <rev> [--list]` | Verify start → fail → solution → pass → stop. |

Scenarios can be named by full id (`k8s/config/missing-key`), `topic/name`, or
short name (`missing-key`) when unambiguous. Pass `--session` when running more
than one session at once. Sessions and run logs live under `~/.sevzero`
(override with `--home` or `SEV_HOME`).

## Prerequisites

### Hardware

| | Linux scenarios | Kubernetes scenarios |
|---|---|---|
| CPU | 1 core (2 recommended) | 2 cores to Docker (4 recommended) |
| Memory | 512 MiB cap, 2 GiB to Docker | 4 GiB to Docker (8 GiB recommended) |
| Disk | ~150 MiB per scenario image | ~6 GiB (kind node, Cilium, Gateway API, Chaos Mesh) |
| Architecture | `amd64` or `arm64` | `amd64` or `arm64` |

On macOS, configure Docker Desktop's VM resources or run
`colima start --cpu 4 --memory 8`. Every image is multi-arch and pinned by
digest.

### Software

- **macOS or Linux** (Windows via WSL 2); `script(1)` records shell transcripts.
- **Go 1.27+** and **Docker with BuildKit** (Docker Desktop, Colima with
  `docker-buildx`, or Docker Engine 23+). `sev` respects your active
  `docker context`.
- **Kubernetes scenarios:** `kind` 0.33+, `kubectl` 1.36+, and `bash` 3.2+
  (stock macOS bash works; `jq` is not needed). Seven TLS scenarios also use
  host `openssl` (macOS LibreSSL works), and `k8s/workloads/install-with-helm`
  uses `helm` on `PATH` (see [docs/scenarios.md](docs/scenarios.md#extra-host-tools)).
- **Local linting:** `make lint` falls back to pinned Docker images for
  `shellcheck`, `hadolint`, and schema validation.

## Security model

Every Linux scenario container runs as a non-root user with all capabilities
dropped, `no-new-privileges`, 1 CPU, 512 MiB memory (no swap), 256 PIDs,
`--network none`, and no host mounts or Docker socket. Extra privileges must be
declared in `scenario.yaml` and confirmed before starting. Reference solutions
are streamed over stdin and never copied into the environment. See
[SECURITY.md](SECURITY.md) for the full threat model.

## Documentation & contributing

- [docs/scenarios.md](docs/scenarios.md) — full 123-scenario catalog and shared add-ons (Gateway API, Cilium/Hubble, Metrics Server)
- [docs/exam-coverage.md](docs/exam-coverage.md) — Kubestronaut curriculum mapping and runtime boundaries
- [docs/chaos-engineering.md](docs/chaos-engineering.md) — chaos injector architecture and sandbox compatibility
- [spec/scenario-format.md](spec/scenario-format.md) — scenario directory contract, types, and scripts
- [CONTRIBUTING.md](CONTRIBUTING.md) — originality rules, checklists, and `/new-linux-scenario` / `/new-k8s-scenario` authoring skills

## Roadmap

- Deeper two-direction ("repair + build") coverage per competency and shared-cluster warm mock sittings (building on `sev mock --short`, `sev mock next`, and startup clock credit)
- A full Linux VM runtime for the remaining VM-only topics (AppArmor and `kubeadm` cluster version upgrades; `sev shell --node` for kind node-level troubleshooting and HA control planes is now shipped)
- The `guided` scenario type (already supported by the schema) and AI tutor / transcript-reviewer agents

## License

Apache-2.0. See [LICENSE](LICENSE).
