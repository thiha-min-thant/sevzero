# Linux VM Runtime (`internal/runtime/vm`)

Status: proposed. Design record for the `v1.0.0` full Linux VM runtime that
unlocks `systemd`, block storage/LVM, kernel tuning, AppArmor, and `kubeadm`
cluster upgrade scenarios without relaxing `sevzero`'s container sandbox.

## Problem

The Docker (`internal/runtime/docker`) and `kind` (`internal/runtime/kind`)
runtimes cover every container- and kind-compatible Kubestronaut and LFCS
competency (137 scenarios), but cannot faithfully run host-kernel or init-system
labs:

- **LFCS host topics:** `systemd` unit management and `journalctl`, LVM and
  block partitioning (`pvcreate`/`vgcreate`/`lvextend`, `mkfs`, swap,
  `/etc/fstab`), persistent `sysctl` kernel parameters, `nftables`/bridges, and
  `cron`/`systemd` timers.
- **CKS `AppArmor`:** `kindest/node` does not ship `apparmor_parser` or mount
  `securityfs`, and macOS Docker Desktop's LinuxKit VM does not enable the
  AppArmor LSM.
- **CKA / CKS `kubeadm` cluster upgrades:** Upgrading control-plane and worker
  nodes requires replacing host `kubeadm`/`kubelet`/`kubectl` binaries and
  restarting `systemd`-managed `kubelet` services outside `kind`'s single-image
  node model.

## Driver selection: Lima (`limactl`)

`internal/runtime/vm` will orchestrate disposable Linux VMs through
[Lima](https://lima-vm.io/) (`limactl`):

- **Cross-platform native hypervisors:** Uses Apple Virtualization.framework
  (`vz`) on macOS (arm64 and amd64) and KVM/QEMU on Linux.
- **Zero CGO dependency:** Invoked via `os/exec`, preserving `CGO_ENABLED=0`
  static release binaries.
- **Deterministic lifecycle:** One throwaway instance per session
  (`sev-<session-id>`), provisioned from a SHA-256 pinned Debian 13 cloud image
  with cloud-init and torn down via `limactl delete --force`.
- **Stdin script streaming:** `limactl shell <instance> -- bash -s` streams
  `setup.sh`, `check.sh`, and `solution.sh` over stdin without copying them onto
  the guest filesystem, matching the Docker and `kind` contract.

Direct QEMU invocation was considered and deferred: maintaining cross-platform
QEMU flags, cloud-init seed ISO generation, SSH key exchange, and macOS
Virtualization.framework bindings in Go would duplicate Lima's core layer.

## Scenario contract (`scenario.yaml` and schema)

Scenarios stay filed by failure domain under `scenarios/linux/<topic>/<name>/`
or `scenarios/k8s/<topic>/<name>/`. An optional `runtime` field selects the
backend:

```yaml
runtime: vm # optional; defaults to "docker" (linux) or "kind" (k8s)
vm:
  cpus: 2           # default 2, max 4
  memory: 2GiB      # default 2GiB, max 4GiB
  disk: 10GiB       # default 10GiB, max 20GiB
  extra_disks:      # optional raw sparse disks for LVM / partitioning labs
    - name: ledger-data
      size: 2GiB
```

- `internal/scenario` validates `runtime` (`docker`, `kind`, `vm`) and `vm`
  bounds against `spec/scenario.schema.json`.
- `cmd/sev` routes `spec.Runtime == "vm"` to `internal/runtime/vm` instead of
  `docker` or `kind`.
- Base guest images (Debian 13 cloud qcow2 for `arm64` and `amd64`) are pinned
  by URL and SHA-256 digest in `internal/runtime/vm/images.go` so builds remain
  reproducible and verifiable.

## Isolation and security baseline

Every VM instance starts from a generated Lima YAML template with a strict
default posture:

- **No host mounts:** `mounts: []` (neither `$HOME` nor the repository directory
  is shared into the guest).
- **No SSH agent or port forwarding:** `ssh.forwardAgent: false` and automatic
  host port forwarding disabled (`portForwards: [{ignore: true}]`).
- **No host kubeconfig access:** Guest Kubernetes clusters (`kubeadm`) live
  entirely inside the VM; `~/.kube/config` on the host is never touched.
- **Privilege declarations:** VM scenarios that require guest `sudo`/root
  access (such as `systemd`, LVM, `sysctl`, `AppArmor`, or `kubeadm`) declare
  `privileges: [root]` (and `network` only if package downloads or egress are
  required), printed and confirmed before `sev start`.
- **Unforgeable grading:** `SEV_SCENARIO_ID`, `SEV_SESSION_ID`, and `SEV_NONCE`
  are passed per `limactl shell` invocation; `solution.sh` is never written to
  the VM disk or cloud-init user-data.

## Go package design

```text
internal/runtime/vm/
  ├── vm.go           Runtime implementation (Name, Start, Exec, Shell, Check, Stop)
  ├── template.go     Lima YAML renderer (pinned cloud images, mounts: [], extra disks, caps)
  ├── images.go       SHA-256 pinned Debian 13 cloud image catalog (arm64, amd64)
  ├── runner.go       Runner interface wrapping limactl for deterministic unit tests
  └── vm_test.go      Unit tests with a fake Runner (>= 80% statement coverage)
```

- `Start` writes the generated Lima config into `~/.sevzero/sessions/<id>/lima.yaml`,
  starts the instance (`limactl start --tty=false --name=<instance> <config>`),
  and runs `setup.sh` over stdin with a 5-minute setup timeout (`SetupTimeoutVM`).
- `Shell` runs `limactl shell <instance> -- bash -l` wrapped by `script(1)` so
  `sev review` captures VM transcripts identically to container sessions.
- `Check` delegates to `runtime.RunCheck` so exit-code and `SEV_FLAG` semantics
  stay identical across all three runtimes.
- `Stop` runs `limactl delete --force <instance>` and removes any per-session
  extra disk images; it is idempotent.
- `sev doctor` probes `limactl --version` and reports VM readiness as an
  optional capability so Docker/kind-only users are never blocked.

## CI and testing strategy

- **Every PR (`ci.yml`):** Unit and race tests in `internal/runtime/vm` run
  against the fake `Runner` and must meet the repository's `>= 80.0%` statement
  coverage gate. `internal/scenario/affected` detects `runtime: vm` scenarios
  separately from container/kind scenarios.
- **Live VM validation:** `sev validate` on `runtime: vm` scenarios runs in a
  dedicated Linux KVM workflow lane (`ubuntu-latest` with `/dev/kvm`) when
  changes touch `internal/runtime/vm/**` or a `runtime: vm` scenario, keeping
  standard container/kind PR checks fast.

## Phased rollout (`v1.0.0`)

1. **Phase 1 — Runtime core:** Extend `spec/scenario.schema.json` and
   `internal/scenario` with `runtime: vm` and `vm:` config; implement
   `internal/runtime/vm/` with `>= 80%` unit test coverage; wire `cmd/sev` and
   `sev doctor`.
2. **Phase 2 — Flagship VM scenarios:**
   - `linux/systemd/failed-service-unit` (LFCS Operations Deployment: `systemd`
     unit repair and `journalctl` triage)
   - `linux/storage/extend-lvm-volume` (LFCS Storage: extra block device,
     `pvcreate`/`vgextend`/`lvextend`, online filesystem resize)
   - `k8s/security/apparmor-profile` (CKS System Hardening: `apparmor_parser`
     enforcement and pod `securityContext.appArmorProfile`)
3. **Phase 3 — `kubeadm` and remaining LFCS VM domains:**
   - `k8s/upgrades/kubeadm-control-plane-upgrade` (CKA/CKS node upgrade)
   - Persistent `sysctl`, `nftables` NAT/firewall, and `systemd` timer scenarios
     for LFCS.
