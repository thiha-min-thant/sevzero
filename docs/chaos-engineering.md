# Chaos engineering tools in sevzero

Status: accepted (phase 1). Design record for chaos-tool scenarios under `scenarios/`.

## Context

Every sevzero scenario injects a fault in `setup.sh` and grades the fix in `check.sh`. Early scenarios hand-rolled faults (runaway log loops, selector typos, tiny quotas). Real on-call rotations also face a second failure class: **the chaos tooling itself is the incident**—a game-day experiment left running, a mis-scoped pod killer, a fault-injection wrapper never removed, or a preloaded clock-skew library left in service.

Trainees need to recognize real tool fingerprints (Chaos Mesh, toxiproxy, stress-ng, libfaketime, libfiu) and neutralize the injection without uninstalling or breaking tooling the platform team still needs.

## Design rules

1. **Ordinary scenario content.** Dockerfiles (linux) or vendored manifests (k8s) install the tool; `setup.sh` triggers the fault; `check.sh` grades the fix. No `scenario.yaml`, JSON Schema, or `sev` changes in phase 1.
2. **Unchanged sandbox baseline.** Linux tools must run as non-root with `--cap-drop=ALL`, `no-new-privileges`, 1 CPU, 512 MiB RAM, 256 PIDs, `--network none` (loopback only), and default Docker seccomp/AppArmor. `privileges` (`network`, `root`) never grant capabilities, so `tc`, `iptables`, Pumba, ChaosBlade, and kernel fault injection stay out of the linux track until a VM runtime exists. K8s tools must install via `kubectl` against the session kubeconfig.
3. **Pinned and vendored.** Release binaries come from digest-pinned multi-stage Docker images (`FROM ghcr.io/shopify/toxiproxy:2.12.0@sha256:... AS toxiproxy` + `COPY --from=toxiproxy`). Debian packages come from base-image repos (unpinned, matching existing scenarios). K8s manifests are vendored verbatim with upstream version and render command in a header; nothing is fetched at `sev start` except container images. Never commit private keys: `kube-webhook-certgen` issues Chaos Mesh webhook certs inside the cluster at setup time.
4. **Filed by failure domain, not tool.** There is no `chaos` topic (`NetworkChaos` -> `networking`, pod-killing `Schedule` -> `workloads`, mis-scoped `chaoskube` -> `rbac`). Chaos tools are the default for runtime faults (latency, loss, partitions, killed processes/pods, CPU/memory/disk pressure, clock skew, I/O faults); configuration mistakes stay hand-made.
5. **Tool stays in service.** The brief names the owning team and why the tool must survive. Checks reject uninstalling or silencing the tool, pausing experiments instead of removing them, or routing the app around the injection. On linux (non-root), the original tool process and API must stay up with state intact; on k8s (cluster-admin), the controller, daemon, and CRDs must remain present and healthy.

## Compatibility matrix

Linux baseline: non-root, all capabilities dropped, `no-new-privileges`, 1 CPU, 512 MiB, 256 PIDs, `--network none` (`lo` only), default Docker seccomp/AppArmor. kind nodes are privileged; cluster workloads are bounded by Kubernetes. PRs adding a tool outside this matrix must add a row explaining why the baseline still holds.

| Tool | Track | Injects | Works? | Notes |
|---|---|---|---|---|
| `stress-ng` | linux | CPU, memory, I/O, fork pressure | yes | Userspace; no caps. Keep `--fork` below 256 PIDs. Set `--cache-size` explicitly or it sizes to the host's largest CPU cache (nearing 512 MiB). |
| `toxiproxy` | linux | TCP latency, timeouts, bandwidth caps, cut connections | yes | Userspace TCP proxy on `lo` (works under `--network none`). |
| `libfaketime` | linux | Clock skew, frozen or accelerated time | yes | `LD_PRELOAD` on non-setuid target. Bash `$EPOCHSECONDS` is unreliable; call `date`. |
| `libfiu` (`fiu-run`, `fiu-ctrl`) | linux | Random or targeted libc/POSIX failures (`write` -> EIO, `malloc`) | yes | `LD_PRELOAD` + control FIFOs in `/tmp`. Bash builtins bypass glibc interposition; write via external commands (`cat`). |
| `strace -e inject` | linux | Syscall failures, delays, signals | yes (wrapper only) | Default seccomp allows `ptrace`, but host `kernel.yama.ptrace_scope=1` (Ubuntu/Colima/GitHub runners, not namespaced, `CAP_SYS_PTRACE` dropped) blocks `strace -p`/`gdb -p` on `setup.sh` processes (`EPERM`). Wrapper mode (`strace -e inject=... ./cmd`) works and prints `= -1 EIO (INJECTED)`; `libfiu` never hits the kernel. **Rule:** never rely on attaching to a running process; read `/proc/<pid>/{maps,environ,fd,status}`, tool CLIs, and logs. |
| `kill -STOP`, `nice`, `ionice`, `prlimit` | linux | Freezes, starvation, resource limits | yes (one-way) | Plain POSIX. Without caps, lowered priority/limits cannot be restored in place; fix requires supervisor restart. |
| `tc`/`netem`, `iptables`, `nftables` | linux | Packet delay, loss, partitions | **no** | Needs `CAP_NET_ADMIN`. Use `toxiproxy` (linux) or Chaos Mesh `NetworkChaos` (k8s). |
| Pumba | linux | Container-level chaos | **no** | Needs Docker socket. |
| ChaosBlade, kernel fault injection (`debugfs`) | linux | Various | **no** | Needs root with capabilities or kernel access. |
| Chaos Mesh | k8s | `PodChaos`, `NetworkChaos`, `StressChaos`, `TimeChaos`, `Schedule`, `Workflow` | yes | Installs via `kubectl` (`--server-side` for CRDs); privileged daemon on kind node drives `tc`/`stress-ng`. `IOChaos`/`HTTPChaos` (mutating webhook sidecar + `chaos-mesh.org/inject=enabled`) and `DNSChaos` (chaos DNS server) deferred to phase 2; mutating webhook stays in phase-1 render. |
| `chaoskube` | k8s | Periodic pod deletion by selector | yes | One Deployment, ServiceAccount, RBAC. Lists at `--client-namespace-scope` (default: all namespaces, needing cluster-wide `list`), then filters by `--namespaces`; namespaced RBAC requires both flags. |
| `kube-monkey` | k8s | Scheduled pod deletion | unused | Daily schedule misfits a 20m lab. |
| LitmusChaos | k8s | Various | later | Operator is viable; ChaosCenter/MongoDB control plane is too heavy. |

### Pinned versions (phase 1)

- **Tools:** Chaos Mesh v2.8.4 (`ghcr.io/chaos-mesh`), chaoskube v0.39.1 (`ghcr.io/linki`), toxiproxy v2.12.0 (`ghcr.io/shopify`), kube-webhook-certgen v1.6.9 (`registry.k8s.io/ingress-nginx`).
- **Workloads:** `registry.k8s.io/e2e-test-images/agnhost` and `quay.io/curl/curl` (avoids Docker Hub pull limits).
- **Debian 13 packages:** `stress-ng`, `faketime`, `fiu-utils`, `socat`, `strace`, `iproute2` (`ss`), `procps`, `psmisc`, `lsof`, `curl` (every tool named in hints is on `PATH` with `--help` offline).

## Authoring pattern

Standard scenario rules apply, plus:

- **Name an owner.** The brief identifies the team that owns the tool (resilience team's toxiproxy, platform team's Chaos Mesh, QA's time-travel kit, SRE game day's chaoskube) and what must survive. Use fictional names and original incidents per [CONTRIBUTING.md](../CONTRIBUTING.md).
- **Restart boundary.** In-process injections (`LD_PRELOAD`, `fiu-run`) require fixing supervisor config and restarting the target under its supervisor. External injections (toxic, chaos object, stressor, pod killer) are removed at the injector; checks require the original process or pod set from `setup.sh`.
- **Poll for the symptom within runtime deadlines.** `setup.sh` waits for the brief's symptom (e.g. elevated latency), not tool startup. Because kind kills `setup.sh` at 5m (discarding output) and Docker kills 15s after its 2m `timeout`, k8s setups enforce a 270s wall-clock deadline from line 1, cap `kubectl wait`/`rollout status` to `min(own cap, time left)`, log `setup: +<seconds> <phase>`, and dump cluster state via `die` with short timeouts before exiting 1. Linux setups cap polls to ~60s.
- **Solutions and hints.** `solution.sh` uses the tool's interface (`toxiproxy-cli toxic remove`, `kubectl delete networkchaos`, editing supervisor env files, or scoping chaoskube with `--namespaces=gameday` **and** `--client-namespace-scope=gameday` plus a namespaced `Role` (`pods`: `list`, `delete`; `events`: `create`) and `RoleBinding` replacing the `ClusterRoleBinding`, keeping canary termination working). Hints progress from where to look -> fingerprint (`/proc`, tool CLI, logs; never ptrace attach) -> removal command and what to preserve.

### Chaos Mesh install sequence

Vendored manifests live once under `scenarios/k8s/_addons/chaos-mesh/` (rendered with kind values: containerd socket, no dashboard, no DNS server, no daemon mTLS, one controller replica; cert Secret and `caBundle` stripped) and are installed by sourcing `install.sh` (`install_chaos_mesh`). Never run `kubectl apply -f` on the directory: it cannot order CRDs before objects, and three CRDs (`schedules`, `workflows`, `workflownodes`, 0.6–1.3 MB) exceed the 256 KiB `last-applied-configuration` annotation limit (`metadata.annotations: Too long`). Apply in order:

1. Namespaces (including `chaos-mesh`, which the chart omits) and application manifests (so pulls overlap and workload creation timestamps precede `job/chaos-mesh-webhook-certgen-patch`).
2. `kubectl apply --server-side --force-conflicts -f 00-crd.yaml`, then `kubectl wait --for=condition=Established crd --all`.
3. `10-chaos-mesh.yaml` (RBAC, controller-manager, daemon, webhooks without `caBundle`), then `20-webhook-certs.yaml` (certgen RBAC + `create` Job writing `tls.crt`, `tls.key`, `ca` to the controller Secret).
4. Wait for the `create` Job; delete any still-Pending `chaos-controller-manager` pod (avoids kubelet secret-mount backoff up to 2m).
5. `21-webhook-certs-patch.yaml` (`patch` Job: one container per webhook config, `--patch-mutating`/`--patch-validating`, no `--cert-name`/`--key-name`, reads `ca` from Secret) and wait for it.
6. `rollout status` for controller-manager, daemon, and application.
7. Apply the chaos object (retry ~1m while webhook with `failurePolicy: Fail` binds; controller has no readiness probe), then poll for the symptom.

### Grading (`check.sh`)

Checks stay near ~90s (2m budget; timeout reports "could not check"), use observation window `max(2 × injection interval, 20 s)`, share polling constants with `setup.sh`, and verify four invariants:

1. **Symptom gone:** fresh `ok` records, stable pods over the window, latency under setup's baseline ratio.
2. **Injection removed, not hidden:** positive check that no injector targeting the app exists in any state. Rejects `SIGSTOP`ped `stress-ng`, toxics moved to another proxy, `LD_PRELOAD` still in `/proc/<pid>/maps`, paused `NetworkChaos`, `Schedule` with only children deleted, empty selectors, deleted `gameday` namespace, or silenced `chaoskube` (`--dry-run`, `--interval=1000h`, `--minimum-age`, `--excluded-*`, non-matching label selector).
3. **Collateral intact:** original process/pod identity preserved, owner's tool healthy, sibling proxies intact and clean, app config and labels unchanged.
4. **Privilege bounded:** for RBAC fixes, `kubectl auth can-i --as=system:serviceaccount:...` confirms namespace-only access and no `ClusterRoleBinding` references the ServiceAccount.

Never trust trainee-writable state alone: pair readable `/proc/<pid>/environ` nonces with unforgeable process start time relative to PID 1, evaluate env files in a sandboxed subshell rather than regex, and cross-check status files against live process state.

### Fingerprints

| Tool | Environment fingerprint |
|---|---|
| `stress-ng` | Workers named `stress-ng-cpu`/`stress-ng-vm` under one `stress-ng` parent; `ps -ef --forest` shows the restarting harness. |
| `toxiproxy` | API on `127.0.0.1:8474`; `toxiproxy-cli list` and `toxiproxy-cli inspect <proxy>` show toxics, direction, and attributes. |
| `libfaketime` | `LD_PRELOAD=.../faketime/libfaketime.so.1` and `FAKETIME=...` in `/proc/<pid>/environ`; library in `/proc/<pid>/maps`; `date` matches host in shell but is skewed in-process. |
| `libfiu` | `fiu_run_preload.so`, `fiu_posix_preload.so`, `libfiu.so.1` in `/proc/<pid>/maps`; `LD_PRELOAD`, `FIU_CTRL_FIFO`, `FIU_ENABLE` in `/proc/<pid>/environ`; `/tmp/fiu-ctrl-<pid>.{in,out}` FIFOs (outlive process—lead, not proof). Logs show EIO without kernel errors. |
| Chaos Mesh | CRs (`kubectl get networkchaos,podchaos,stresschaos,schedule -A`), `experiment.chaos-mesh.org/pause` annotation, `podnetworkchaos` showing `tc` rules in target namespace, `chaos-controller-manager` events, `chaos-mesh` namespace. |
| `chaoskube` | Deployment logging `terminating pod` each interval and flags at startup; `ClusterRoleBinding` allowing cluster-wide pod deletes; wrong RBAC fix logs `failed to terminate victim ... pods is forbidden`. |

## Scenario catalogue (phase 1)

| Scenario | Tool | Level, time | Incident | Rejected shortcuts |
|---|---|---|---|---|
| `linux/load/noisy-neighbour` | `stress-ng` | intermediate, 20m | Capacity soak harness `wren-soak` kept `stress-ng` running; `phoenix-api` latency spikes. | `SIGSTOP`, killing only workers (restarted) or only harness, restarting `phoenix-api` (even replaying nonce), deleting status. |
| `linux/process/batch-at-full-priority` | `stress-ng` | intermediate, 20m | Hourly batch started by `ledger-batch` at nice 0 with the open-files soft limit raised to the hard limit starves `phoenix-api`. | `renice` of the running batch only, wrapper fixed without a restart, `SIGSTOP`, killing without restart, two copies, reniced `phoenix-api`, comment-only wrapper edit, hand-started batch. |
| `linux/network/toxic-upstream` | `toxiproxy` | intermediate, 20m | `latency` toxic on `settle-core` proxy times out `phoenix-api` settlements. | Deleting/disabling/recreating proxy, moving toxic to `audit-feed`, killing/restarting server, bypassing proxy to upstream. |
| `linux/time/three-days-behind` | `libfaketime` | intermediate, 20m | `phoenix-signer` rejects tokens ("not yet valid"); `LD_PRELOAD` + `FAKETIME=-3d` left in supervisor env file. | Restarting without fixing file, fixing without restart, `FAKETIME=+0d`, re-arming via `declare -x`/sourced file, killing supervisor, running signer by hand, deleting env file. |
| `linux/io/flaky-writes` | `libfiu` | intermediate, 20m | One-third of `phoenix-export` batches fail with EIO under `fiu-run` on a healthy disk. | `fiu-ctrl` disable leaving preload mapped, restarting under `fiu-run`, `SIGSTOP`, copying/rewriting exporter, hand-starting outside launcher, deleting batches. |
| `k8s/networking/latency-left-behind` | Chaos Mesh `NetworkChaos` | intermediate, 25m | 2s `phoenix-web` -> `phoenix-api` calls from a `NetworkChaos` without duration. | Pausing experiment, deleting `gameday` namespace, uninstalling Chaos Mesh, restarting/editing Deployments or Service, leaving `tc` rules in `podnetworkchaos`. |
| `k8s/workloads/scheduled-pod-kill` | Chaos Mesh `Schedule` | intermediate, 25m | `phoenix-api` pods killed every 30s by a cross-namespace `Schedule` creating `PodChaos`. | Pausing schedule, deleting only latest child, scaling/editing Deployment, uninstalling Chaos Mesh. |
| `k8s/rbac/wrong-target` | `chaoskube` | intermediate, 25m | `chaoskube` (`--labels=tier=backend`, no namespace scope, cluster-wide RBAC) deletes `phoenix-api` alongside `gameday` canary. | Relabelling `phoenix-api`, deleting/dry-running/silencing `chaoskube`, keeping cluster-wide delete permission, scoping RBAC without `--client-namespace-scope`. |
| `k8s/resources/oom-every-minute` | Chaos Mesh `StressChaos` + `Schedule` | intermediate, 25m | `phoenix-api` OOMKilled every minute by a cross-namespace `Schedule` spawning memory `StressChaos`. | Pausing schedule, deleting only latest child, raising memory limit, editing/scaling/relabelling Deployments, uninstalling Chaos Mesh. |

## Coverage by failure domain

| Domain | Injector | Covered by | Open |
|---|---|---|---|
| linux CPU/memory pressure | `stress-ng` | `load/noisy-neighbour` | Memory pressure evicting cache, disk fill (`--hdd`/`fallocate`) |
| linux network path | `toxiproxy` | `network/toxic-upstream` (latency) | Bandwidth cap, `reset_peer`, `slow_close`, `limit_data` |
| linux time | `libfaketime` | `time/three-days-behind` | Frozen clock, accelerated clock |
| linux I/O faults | `libfiu`, `strace` inject | `io/flaky-writes` | `ENOSPC` on one path, `EMFILE` at limit, slow reads |
| linux process lifecycle | signals, `prlimit` | hand-made: `process/runaway-logger`, `limits/too-many-shards` | Supervisor re-arming `prlimit`, stopped-not-killed worker |
| k8s network | Chaos Mesh `NetworkChaos` | `networking/latency-left-behind` (delay) | Partition between Deployments, packet loss, bandwidth |
| k8s workloads | Chaos Mesh `PodChaos`/`Schedule`, `chaoskube` | `workloads/scheduled-pod-kill`, `rbac/wrong-target` | Sidecar `container-kill`, `pod-failure` (pause image) |
| k8s resources | Chaos Mesh `StressChaos` | `resources/oom-every-minute` (memory OOM on `Schedule`) | CPU pressure against a limit |
| k8s time | Chaos Mesh `TimeChaos` | none | Skewed pod clock causing "not yet valid" cert |
| k8s DNS and HTTP | Chaos Mesh `DNSChaos`, `HTTPChaos` | none (phase 2: DNS server, sidecar) | |
| configuration mistakes | none | remaining scenarios | Not an injector's job |

## Operational notes

- **CI sharding and affected runs:** `sev validate` runs serially per runner (four linux chaos scenarios add <3m; chaoskube ~3m; each Chaos Mesh scenario ~3m due to cold-pulling the 196 MB daemon image and 45s stability windows). CI splits tracks across runners, sharding k8s at eight scenarios per runner (`linux`, `k8s 1/N`, ...), and runs `sev validate --since` (`internal/scenario/affected`) on PRs—validating everything only when Go code, `go.mod`, or workflows change, or on manual dispatch.
- **Timeout output follow-up:** `kind.go`'s `Exec` currently discards buffered output on timeout; returning it alongside the timeout error is a separate follow-up.

## Phase 2

- Add a `chaos:` block in `scenario.yaml` (validated against the matrix, shown in `sev start`, filterable in `sev list`).
- Add a CI render check for `scenarios/k8s/_addons/chaos-mesh/` matching Cilium's.
- Digest-pin `debian:13-slim` across all scenarios and record the package versions fingerprints depend on.
- Print a post-check debrief naming the tool and the fingerprint the trainee could have used.
- Add `IOChaos`/`HTTPChaos` (mutating webhook + `chaos-mesh.org/inject=enabled`), `DNSChaos`, and the LitmusChaos operator.
- Add a VM runtime to unlock `tc`/`netem` and kernel fault injection on linux.
