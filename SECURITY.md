# Security

What the `sevzero` sandbox enforces and what it does not protect.

## Reporting a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/thiha-min-thant/sevzero/security/advisories/new) ("Report a vulnerability" under the Security tab).
Include the version or commit, runtime (Docker or kind), platform, and reproduction steps.

Vulnerability response process:

1. **Acknowledgement:** Expect an acknowledgement within a few days (typically within 72 hours).
2. **Triage and fix:** The maintainer reproduces the issue, develops and tests a fix in a private GitHub Security Advisory branch, and adds a regression test.
3. **Coordinated disclosure:** Once the fix is merged and released, the advisory is published with upgrade guidance.
4. **Reporter credit:** Reporters are credited in the GitHub Security Advisory and release notes unless they prefer to remain anonymous.

## Supported versions

Only the `main` branch is supported; there are no backports.

## What the sandbox guarantees

Linux scenario containers are enforced by `internal/policy` and verified against a real Docker
daemon by `TestContainerIsHardened` in CI:

- Runs as the image's non-root user (images running as root are refused).
- Drops all Linux capabilities and sets `no-new-privileges` (blocks setuid).
- Keeps Docker's default seccomp and AppArmor profiles unchanged.
- Caps resources to 1 CPU, 512 MiB memory (no swap), and 256 PIDs.
- Disables networking (`--network none`).
- Attaches no bind mounts, volumes, devices, or Docker socket.
- Runs a minimal init as PID 1 to reap background processes.

A scenario may declare two deviations in `scenario.yaml`: `network` (default bridge with egress)
and `root` (uid 0 with capabilities still dropped). `sev start` prints declared privileges and asks
for confirmation; the loader rejects anything else.

Additional guarantees:

- `solution.sh` is never copied into the environment: scripts stream over stdin to `bash -s`, and
  the Docker build context excludes `solution.sh`.
- Kubernetes sessions use a per-session kubeconfig under `~/.sevzero`. `sev` never reads or writes
  `~/.kube/config`, and scripts run with a minimal environment that cannot inherit `KUBECONFIG`.
- `sev shell --node <node>` works only on Kubernetes sessions and validates the target against
  `kind get nodes --name <cluster>`, preventing exec into unrelated host containers. It is refused
  on Linux sessions.
- The per-session nonce used by checks stays on the host, so a trainee inside the container cannot
  forge a passing state.

## What the sandbox does not guarantee

- **Docker and kind are root-equivalent on the host.** `sevzero` constrains what a running Linux
  container can do; it does not restrict the Docker daemon.
- **kind nodes are privileged containers by design.** Cluster workloads are contained by Kubernetes
  and the node runtime, not `sevzero`'s baseline. `sev shell --node <node>` opens a root `bash`
  shell inside the session's kind node (`docker exec -it`) for node-level troubleshooting.
- **Image builds run with network access** and execute Dockerfile `RUN` steps with the same trust
  level as `docker build`.
- **Kubernetes scenario scripts run unsandboxed on the host** as your user with `kubectl`,
  `SEV_CLUSTER`, and the session kubeconfig.
- **Transcripts and run records are plain text** under `~/.sevzero`, including everything typed or
  printed in your shell.

Only run scenarios you trust, and review any third-party scenario directory before running `sev start`.

## Assurance case

`sevzero` is a local-first CLI that runs untrusted trainee commands inside throwaway Linux containers or `kind` clusters. Its security goals and supporting evidence are:

- **Linux container isolation:** `internal/policy` enforces non-root execution, dropped capabilities, `no-new-privileges`, `--network none`, CPU/memory/PID caps, and no host mounts or Docker socket. Every default and rejection is unit-tested (99% statement coverage) and proved against a live Docker daemon (`TestContainerIsHardened`, `TestStartRefusesRootImage`) on every CI run.
- **Input validation:** `internal/scenario` and `spec/scenario.schema.json` validate all `scenario.yaml` fields, privileges, and identifiers before execution; `internal/scenario` and `internal/quiz` include native Go fuzz tests (`FuzzLoad`).
- **Host kubeconfig isolation:** Kubernetes sessions write a per-session kubeconfig under `~/.sevzero` and never read or modify `~/.kube/config`. `sev shell --node` validates targets against `kind get nodes --name <cluster>`.
- **Supply chain and release integrity:** Release archives are built with `CGO_ENABLED=0 -trimpath`, signed with keyless Sigstore `cosign` (`*.sigstore.json`), attested with SLSA build provenance (`*.intoto.jsonl`), and published as immutable GitHub Releases. All GitHub Actions are pinned to 40-character commit SHAs, container images are pinned by `@sha256:` digest, and CI runs `govulncheck`, `golangci-lint`, `shellcheck`, `hadolint`, `actionlint`, CodeQL, Dependabot, and weekly OpenSSF Scorecard checks.
- **Agent factory guardrails:** Automated GitHub workflows forbid `pull_request_target`, skip fork PRs, pass untrusted issue/PR text via files (never shell interpolation), enforce CODEOWNERS allowlists, and run `.github/scripts/factory-guard.sh` after every agent step (`docs/factory.md`).

## Security review

Security-critical components (`internal/policy`, `internal/runtime/docker`, `internal/runtime/kind`, `.github/workflows/*.yml`, and release signing) are reviewed against the threat model above and backed by automated regression and hardening tests in CI.

## Reporting a scenario that accepts an insecure fix

A `check.sh` that accepts an insecure fix is a scenario bug. [Open a shortcut report](https://github.com/thiha-min-thant/sevzero/issues/new?template=shortcut_passed.yml) with the fix you
applied and the `sev check` output; private reporting is only needed for sandbox weaknesses.
