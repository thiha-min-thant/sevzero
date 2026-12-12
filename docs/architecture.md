# Architecture

Status: accepted. High-level architecture and key milestones of `sevzero`.

## Overview

`sevzero` is a local-first Go CLI (`cmd/sev`) that orchestrates isolated Linux
(Docker) and Kubernetes (`kind`) practice environments and grades fixes by live
behavior.

```text
cmd/sev/                    CLI entry points (start, shell, check, hint, stop, exam, quiz, mock, history, review, init, doctor, validate)
  ├── internal/scenario/    scenario.yaml loader, JSON schema checks, affected-path planner, validation runner
  ├── internal/policy/      hardened Linux container baseline (non-root, drop ALL caps, no-new-privileges, --network none, resource caps)
  ├── internal/runtime/     Runtime interface
  │     ├── docker/         Linux track: Docker Engine API client, image build, hardened container lifecycle, stdin script streaming
  │     ├── kind/           Kubernetes track: throwaway kind cluster lifecycle, session-private kubeconfig, node shell
  │     └── vm/             VM runtime: disposable Lima VMs (vz/qemu), SHA-512 pinned Debian 13 images, extra disks, zero host mounts
  ├── internal/session/     session state, countdown clock, shell transcripts (script(1)), runs.jsonl persistence
  ├── internal/exam/        curriculum registry (KCNA, KCSA, CKA, CKAD, CKS, CKNE, LFCS) with domain weights
  ├── internal/quiz/        YAML multiple-choice question bank loader and interactive ask loop
  ├── internal/scorecard/   domain coverage and practice readiness calculation from runs.jsonl
  ├── internal/mock/        timed exam sittings and mixed SRE interview playlists (--short, --warm)
  └── internal/history/     run analytics and sev review post-mortem transcript summaries
```

## Execution flow

1. **Discovery (`internal/scenario`):** Resolves scenario directories from the
   current repository or `~/.sevzero/repo` (initialized by `sev init`), validates
   `scenario.yaml` metadata, and enforces privilege declarations (`network`,
   `root`).
2. **Provisioning (`internal/runtime` + `internal/policy`):**
   - **Linux:** Builds the scenario image (excluding `solution.sh` from the
     build context), creates a hardened container via `internal/policy`, and
     streams `setup.sh` over stdin to `bash -s` with a host-generated
     `SEV_NONCE`.
   - **Kubernetes:** Creates a throwaway `kind` cluster with a session-private
     kubeconfig under `~/.sevzero/sessions/<id>/kubeconfig` (never touching
     `~/.kube/config`) and runs `setup.sh` against that kubeconfig.
3. **Interactive session (`internal/session`):** Opens a recorded shell via
   `script(1)` (or attaches to a `kind` node via `sev shell --node`), tracks
   elapsed time and hint usage, and stores transcripts locally.
4. **Behavior grading (`sev check`):** Streams `check.sh` over stdin (never
   mutating the environment) and verifies four properties: symptom gone,
   injection removed rather than hidden, collateral intact, and unforgeable
   session identity.
5. **Teardown (`sev stop`):** Removes managed containers or deletes the
   throwaway `kind` cluster and records the run outcome in `~/.sevzero/runs.jsonl`.

## Verification and quality architecture

- **Go unit and race tests:** 88.3% statement coverage across all 14 packages,
  enforced at `>= 80.0%` by `make coverage` and CI.
- **Offline grader suites:** 49 parallel Go test suites (`hack/offline-checks/`)
  exercise Kubernetes `check.sh` scripts against a stub `kubectl` state by state.
- **Affected-only live CI:** `internal/scenario/affected` selects only scenarios
  affected by a PR diff (or all 136 scenarios when shared Go code or workflows
  change) and runs `sev validate` end-to-end.
- **Supply chain:** Static `CGO_ENABLED=0` binaries signed with keyless Sigstore
  `cosign` (`*.sigstore.json`), SLSA build provenance (`*.intoto.jsonl`), and
  immutable GitHub Releases.

## Project milestones

- **v0.1.0:** Core `sev` CLI, hardened Docker baseline, 123 scenarios, 360 KCNA/KCSA quiz questions, Kubestronaut scorecards, and timed mocks.
- **v0.2.0 / v0.2.1:** Warm shared-cluster mocks (`--warm`), `sev history`, `sev review`, `sev init`, and keyless Sigstore + SLSA release signing.
- **v0.3.0:** `guided` walkthrough engine, two-direction Kubestronaut scenarios, and OpenSSF Best Practices Passing badge.
- **v0.4.0:** LFCS exam registry and 24 Linux scenarios, mixed SRE interview drills (`sev mock interview`), `sev review` post-mortem summaries, 136 total scenarios, pure Go and Bash codebase, `>= 80%` CI coverage gate (88.3%), and `thiha-min-thant/homebrew-tap`.
- **v1.0.0:** Lima Linux VM runtime (`internal/runtime/vm`), ten VM scenarios (`systemd`, timers, LVM, swap, `sysctl`, `nftables`, `sshd`, `AppArmor`, `kubeadm` v1.34-to-v1.35 upgrade), two-direction coverage (`>= 2` scenarios per competency across all five hands-on exams, `158` total scenarios, zero open items across all six Kubestronaut exams), and signed multi-arch GHCR OCI packages (`ghcr.io/thiha-min-thant/sevzero`).
