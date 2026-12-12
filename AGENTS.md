# AGENTS.md

Project-level guidance for AI agents working in `sevzero`. See `CLAUDE.md` for full architecture, layout, and scenario authoring invariants.

## Four core pillars of `sevzero`

1. **Hands-on Linux & Kubernetes troubleshooting** — real chaos tools (`stress-ng`, `toxiproxy`, `libfaketime`, `libfiu`, Chaos Mesh, `chaoskube`) and realistic `fix`, `task`, `ctf`, and `guided` scenarios graded by behavior.
2. **CNCF Kubestronaut exams** — full curriculum mapping, quizzes, and timed mocks across all six certifications (`KCNA`, `KCSA`, `CKA`, `CKAD`, `CKS`, `CKNE`).
3. **Linux Foundation LFCS** — LFCS exam registry and Linux scenarios (Docker-compatible domains first; `systemd`, LVM, and kernel topics via the `v1.0.0` Linux VM runtime).
4. **SRE / DevOps / Platform interview prep** — timed mixed drills (`sev mock`), run analytics (`sev history`), and `sev review` shell transcript post-mortems.

## Key boundaries

- Never push directly to `main`; always use draft PRs and wait for green CI before merging.
- Go is the primary language for all CLI, runtime, CI, tooling, and test code; use Bash only where shell is the best fit (guest-side `setup.sh`, `solution.sh`, thin CLI wrappers, and OS/CLI-heavy scenario checks).
- Keep public repository docs (`README.md`, `CHANGELOG.md`, `docs/*.md`) in plain, direct engineering prose with no emoji or AI filler.
- Readiness and mock scores measure practice on this repository's material only — never exam score predictions.
