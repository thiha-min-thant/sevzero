# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Declarative Go scenario grader (`internal/grader`, optional `checks.yaml`) supporting `command`, `json_path`, `file`, and `http` assertions with `${SEV_*}` variable expansion and guided step reporting across `docker`, `kind`, and `vm` runtimes.

### Changed

- Ported CI matrix planner (`.github/scripts/plan.sh`), agent factory file-boundary guard (`.github/scripts/factory-guard.sh` and `hack/offline-checks/test-factory-guard.sh`), factory label sync (`.github/scripts/factory-labels.sh`), Homebrew formula renderer (`hack/render-homebrew-formula.sh`), and Linux/Kubernetes scenario scaffolders (`.claude/skills/*/scripts/scaffold.sh`) from Bash to unit-tested Go tools under `hack/tools/` (`ciplan`, `factoryguard`, `factorylabels`, `renderformula`, `scaffold`).
- Documented the Go-first language policy in `AGENTS.md` and `CLAUDE.md` (Go primary for CLI, runtimes, CI, tooling, and tests; Bash reserved for guest-side `setup.sh`, `solution.sh`, and OS/CLI checks).

## [1.0.0] - 2026-12-12

### Added

- Progress-based scenario recommender (`sev next <exam> [--start] [--short] [--level <lvl>] [--json]`) that picks the highest-impact next scenario or quiz domain from your weakest weighted exam domain.
- Full Linux VM runtime (`internal/runtime/vm`, [docs/vm-runtime.md](docs/vm-runtime.md)) powered by Lima (`limactl`, Apple `vz` on macOS / `qemu` on Linux) with SHA-512 pinned Debian 13 cloud images, `mounts: []`, disabled SSH agent and host port forwarding, raw extra block disks, `runtime: vm` and `vm:` schema support (`spec/scenario.schema.json`), `sev doctor` `limactl` detection, and `sev validate --runtime` / `--exclude-runtime` filtering.
- Ten VM-runtime scenarios covering host-kernel, init-system, and storage competencies (closing all remaining open items across all six Kubestronaut exams and achieving 2+ scenarios per competency across CKA, CKAD, CKS, CKNE, and LFCS):
  - `linux/systemd/failed-service-unit`, `linux/scheduling/build-systemd-timer`
  - `linux/storage/extend-lvm-volume`, `linux/storage/configure-swap-volume`
  - `linux/kernel/persistent-sysctl-tuning`, `linux/kernel/fix-sysctl-override`
  - `linux/network/nftables-service-firewall`, `linux/network/harden-sshd-config`
  - `k8s/security/apparmor-profile`, `k8s/upgrades/kubeadm-control-plane-upgrade`
- Eleven additional two-direction Kubernetes and Linux scenarios (`k8s/resources/build-an-autoscaler`, `k8s/dns/partner-host-in-coredns`, `k8s/networking/broken-ingress-route`, `k8s/workloads/fix-container-entrypoint`, `k8s/workloads/diagnose-crash-logs`, `k8s/security/fix-restricted-pod`, `k8s/dns/build-custom-dns-pod`, `k8s/networking/build-readiness-gate`, `k8s/networking/fix-kube-proxy-cidr`, `k8s/networking/fix-node-route-drop`, `linux/files/fix-broken-symlinks`), bringing the catalog to 158 scenarios across 28 topics (70/70 competency rows at 2+ scenarios).
- LFCS Git workflow scenario `linux/files/git-hotfix-release` (branch merge, conflict resolution, annotated tag, and push to a bare remote), bringing the catalog to 141 scenarios across 27 topics.
- Signed multi-arch OCI container package publishing (`packaging/oci/Dockerfile`, `ghcr.io/thiha-min-thant/sevzero`) with keyless Sigstore `cosign` signing and SLSA build provenance in `.github/workflows/release.yml`.

### Fixed

- Retry the initial `wren-probe` ClusterIP check in `k8s/networking/expose-with-ip-pool/setup.sh` while Cilium syncs the new EndpointSlice into its eBPF service map.

## [0.4.1] - 2026-12-11

### Security

- Bump Go minimum and toolchain version from `1.27.4` to `1.27.5` (`go.mod`, `hack/*/go.mod`, `README.md`) to address stdlib vulnerabilities `GO-2026-7052`, `GO-2026-7051`, `GO-2026-7049`, and `GO-2026-7038`.
- Sign release tags (`git tag -s`) with SSH signing keys in addition to keyless Sigstore `cosign` and SLSA build provenance.

### Added

- `SECURITY.md` assurance case (`#assurance-case`), vulnerability response process, reporter credit policy, and security review scope.
- `GOVERNANCE.md`, `CODE_OF_CONDUCT.md` (Contributor Covenant v2.1), `docs/architecture.md`, and standard `GOFLAGS`, `LDFLAGS`, `PREFIX`, and `DESTDIR` support in `Makefile`.

## [0.4.0] - 2026-12-11

### Added

- Three new LFCS Linux scenarios: `linux/permissions/read-only-exports` (ACLs), `linux/process/batch-at-full-priority` (`nice`/`ulimit` wrapper with `stress-ng`), and `linux/io/slowest-endpoints-report` (plain and `.gz` rotated logs top-5 report) — bringing the catalog to 136 scenarios across 26 topics.
- Two beginner `guided` walkthroughs: `linux/files/guided-disk-triage` (runaway spool file triage and service recovery) and `k8s/networking/guided-service-triage` (Service selector mismatch, endpoints inspection, and live traffic verification).
- Linux Foundation Certified System Administrator (`lfcs`) exam in `internal/exam` with all 5 weighted domains (`operations-deployment` 25%, `networking` 25%, `storage` 20%, `essential-commands` 20%, `users-and-groups` 10%), full CLI support (`sev exam lfcs`, `sev list --exam lfcs`, `sev mock lfcs`), and `lfcs/*` tags across 19 existing Docker-compatible Linux scenarios.
- Two new non-root Linux `task` scenarios for LFCS: `linux/files/build-log-archive` and `linux/files/build-config-links`.
- Mixed Linux and Kubernetes timed interview drills (`sev mock interview [--minutes N] [--short] [--warm]`) with a 60-minute default clock, balanced track selection across distinct failure domains, and full `sev mock next`, `sev mock --end`, and `sev history` integration.
- Post-mortem summary header in `sev review` showing session outcome (`PASSED`, `FAILED`, or `IN PROGRESS`), elapsed time vs limit, hints used, approximate command count, and top diagnostic/fix commands observed in the transcript (omitted when `--raw` is set).
- Fresh-install smoke test (`hack/smoke/fresh-install.sh`) that resolves the latest release tag (or `SEV_VERSION`), verifies its SHA-256 checksum, and runs the `sev init`, `sev doctor`, `sev list`, Linux (`runaway-logger`), and Kubernetes (`k8s/config/missing-key`) loop in an isolated `SEV_HOME`.
- Terminal demo GIF and `make demo` target for recording the `sev` workflow.
- Issue template for community-reported grader escapes (`.github/ISSUE_TEMPLATE/shortcut_passed.yml`, labelled `scenario` and `escape:reported` for maintainer triage to `factory:escape`), GitHub Discussions contact link in `.github/ISSUE_TEMPLATE/config.yml`, and `escape-issues.json` snapshot in the `factory-retro` workflow.
- Formal `## Coding standards` and `## Testing policy` sections in `CONTRIBUTING.md`, pinned `golangci-lint` v2.15.0 (`.golangci.yml`), `make coverage` (`>= 80.0%` statement coverage gate in CI), and Go unit test suites raising statement coverage to 88.3%.

### Changed

- Added an independent-project disclaimer to `README.md` and `docs/exam-coverage.md` clarifying that `sevzero` is not affiliated with or endorsed by the CNCF or the Linux Foundation.
- Ported all 49 offline `check.sh` regression suites (`hack/offline-checks/`) and `hack/quiz/` from Python to parallel Go tests (`t.Parallel()`), making the repository pure Go and Bash.
- Removed checked-in `packaging/homebrew/sev.rb` from the main repository (keeping `hack/render-homebrew-formula.sh` to render directly into a dedicated Homebrew tap).

## [0.3.0] - 2026-12-08

### Added

- `guided` scenario type (`spec/scenario.schema.json`, `internal/scenario`, `sev start`, `sev check`) with structured `steps` checkpoints, live `[x]`/`[ ]` progress output, and next-step prompts.
- Two flagship guided walkthroughs: `linux/process/guided-first-triage` and `k8s/workloads/guided-first-deployment`.
- Four two-direction Kubestronaut exam scenarios: `k8s/probes/broken-liveness-loop` (`fix`), `k8s/resources/build-limit-range` (`task`), `k8s/security/build-hardened-pod` (`task`), and `k8s/rbac/build-least-privilege-role` (`task`) — bringing the catalog to 129 scenarios.

## [0.2.1] - 2026-12-08

### Security

- Sign all release archives and `checksums.txt` with keyless Sigstore `cosign` (`*.sigstore.json`) and attach SLSA provenance (`*.intoto.jsonl`) directly to GitHub Releases.

## [0.2.0] - 2026-12-08

### Added

- Warm shared-cluster mock sittings (`sev mock <exam> --warm`), reusing a single kind cluster across compatible single-node scenarios with namespace cleanup between tasks and automatic isolated fallback for custom-cluster or Linux scenarios.
- Study analytics (`sev history [--exam] [--failed] [--limit] [--json]`) summarizing recent runs, clean pass rate, average solve time, and weakest exam domains.
- Shell transcript review (`sev review [<session|scenario>] [--tail] [--raw]`) with ANSI/control-sequence stripping by default.
- Zero-friction setup (`sev init [--dir] [--ref] [--repo]`) and automatic `~/.sevzero/repo` discovery for scenarios and quizzes from any working directory.
- Homebrew formula (`packaging/homebrew/sev.rb`) and release renderer (`hack/render-homebrew-formula.sh`).

## [0.1.0] - 2026-12-08

### Added

- `sev` CLI for running local Linux (Docker) and Kubernetes (kind) chaos engineering and incident-response labs, with hardened Linux container defaults (`internal/policy`), per-session kubeconfigs, transcripts, progressive hints, and reviewer-grade grading (`check.sh`).
- 123 original scenarios across Linux and Kubernetes tracks (`fix`, `task`, and `ctf` formats), including real chaos-tool faults (`stress-ng`, `toxiproxy`, `libfaketime`, `libfiu`, Chaos Mesh, `chaoskube`) and shared cluster add-ons (Gateway API, Cilium).
- 360 original multiple-choice quiz questions across KCNA and KCSA banks (`sev quiz`).
- Curriculum mapping and practice readiness tracking (`sev exam`) for all 6 Kubestronaut exams (KCNA, KCSA, CKA, CKAD, CKS, CKNE).
- Timed mock exam sittings (`sev mock`), including `--short` playlists and `sev mock next` progression.
- Node-level Kubernetes troubleshooting via `sev shell --node <node>` (restricted to the active session's kind nodes).
- Local environment diagnostics via `sev doctor` (Docker, kind, kubectl, and platform checks).
- Offline `check.sh` test harness (`hack/offline-checks/run.sh`) and affected-only CI validation (`sev validate --since`).
- Release workflow with cross-platform archives (`darwin`/`linux`, `amd64`/`arm64`), SHA-256 checksums, and SLSA build provenance attestation.

[Unreleased]: https://github.com/thiha-min-thant/sevzero/compare/v0.4.1...HEAD
[0.4.1]: https://github.com/thiha-min-thant/sevzero/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/thiha-min-thant/sevzero/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/thiha-min-thant/sevzero/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/thiha-min-thant/sevzero/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/thiha-min-thant/sevzero/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/thiha-min-thant/sevzero/releases/tag/v0.1.0
