# Chaos engineering tools in sevzero

Status: accepted for phase 1. This is the design record; the scenarios it
describes live under `scenarios/`.

## Context

sevzero is a chaos engineering lab first, and an interview and exam
practice ground second. Every scenario breaks an environment in `setup.sh`
and grades the fix in `check.sh`. The first thirteen scenarios hand-rolled
their faults: a loop that fills a log, a selector with a typo, a quota a
thousand times too small. Those are the failures chaos experiments are
run to rehearse, but a lab about chaos engineering also has to teach the
tools themselves, and the class of incident that is growing on real
on-call rotations: **the chaos tooling itself is the incident**. A game-day experiment left running overnight. A
pod killer whose label selector matched more than its author intended. A
fault-injection wrapper that never came off after the drill. A time-travel
library still preloaded into a service after the expiry test.

Engineers who have never driven Chaos Mesh, toxiproxy, stress-ng,
libfaketime or libfiu do not recognise their fingerprints, and the fix they
reach for first (uninstall the tool, restart the app, relabel the pod) is
exactly what a reviewer rejects. sevzero should teach both: how the symptom
looks, and how to find and neutralise the injector without destroying what
the platform team still needs.

## Decision

1. **Chaos tools are the fault injectors, and ordinary scenario content.**
   The Dockerfile (linux) or the vendored manifests (k8s) install the tool,
   `setup.sh` drives it to produce the symptom, `check.sh` verifies that the
   injection is gone the way a reviewer would accept. `scenario.yaml`, the
   JSON Schema and `sev` itself do not change in phase 1. The format already
   says that `setup.sh` "creates the broken state"; a first-class `chaos:`
   block would couple `sev` to specific tools and their APIs before we have
   learnt from several scenarios what that block should hold.
2. **The sandbox baseline is not relaxed for a chaos tool.** A tool is
   admitted to the linux track only if it works as the image's non-root user
   with every capability dropped and no network, and to the k8s track only
   if it installs with `kubectl` against the session kubeconfig. The
   `privileges` list stays as it is (`network`, `root`); neither grants a
   capability, so `tc`, `iptables`, Pumba, ChaosBlade and kernel fault
   injection stay out of the linux track until a VM runtime exists.
3. **Pinned the way the repository already pins, and vendored.** Release
   binaries come in through a digest-pinned image stage (`FROM
   ghcr.io/shopify/toxiproxy:2.12.0@sha256:... AS toxiproxy` then `COPY
   --from=toxiproxy`), Debian packages come from the base image's own
   repositories (unpinned, like every existing scenario; the checks grep for
   behaviour that has been stable across releases), and Kubernetes manifests
   are vendored verbatim under the scenario with the upstream version and the
   exact render command in a header. Nothing is fetched at `sev start` except
   container images, as today. A vendored manifest never contains a private
   key: the Chaos Mesh webhook certificate is issued inside the cluster at
   setup time by `kube-webhook-certgen`, not rendered by Helm and committed.
4. **Scenarios are filed by failure domain, never by tool.** There is no
   `chaos` topic: a NetworkChaos delay is a `networking` scenario, a
   Schedule that kills pods is a `workloads` scenario, a mis-scoped
   chaoskube is an `rbac` scenario. The chaos tool is the mechanism that
   injects the fault, and it is the default mechanism wherever the fault is
   a runtime one (latency, loss, partitions, killed processes or pods, CPU,
   memory and disk pressure, clock skew, failing I/O). Configuration
   mistakes (a selector typo, a missing ConfigMap key, a wrong `nsswitch`)
   are not something an injector produces, and those scenarios stay
   hand-made.
5. **The tool stays in the story, and stays in service.** The brief says who
   owns the tool and why it must survive the fix. Checks reject uninstalling
   or silencing it, pausing the experiment instead of removing it, and
   changing the application to route around the injection. On the linux
   track the trainee is non-root and cannot uninstall anything, so "stays in
   service" means: the tool's process and API are still up and are the
   original ones (not killed, not suspended, not restarted with its state
   lost). On k8s the trainee is cluster-admin and `kubectl delete ns
   chaos-mesh` is one command, so there the check verifies the controller,
   the daemon and the CRDs are still present and healthy.

## Compatibility matrix

The baseline for a linux scenario container: non-root user, all
capabilities dropped, `no-new-privileges`, 1 CPU, 512 MiB, 256 PIDs,
`--network none` (loopback only), Docker's default seccomp and AppArmor
profiles. kind nodes are privileged containers; a workload inside the
cluster is contained by Kubernetes, not by the baseline.

| Tool | Track | Injects | Works under the baseline? | Why |
|---|---|---|---|---|
| stress-ng | linux | CPU, memory, I/O and fork pressure | yes | userspace stressors; no capabilities needed. Keep `--fork`-style stressors away from the 256 PID limit, and size `--cache-size` explicitly: stress-ng otherwise sizes its shared buffer to the host's largest CPU cache, which on a big host approaches the 512 MiB cap on its own. |
| toxiproxy | linux | latency, timeouts, bandwidth caps, cut connections on a TCP path | yes | a userspace TCP proxy on loopback; `--network none` still has `lo`. |
| libfaketime | linux | clock skew, frozen or accelerated time for one process | yes | `LD_PRELOAD`; the only requirement is a non-setuid target. bash's own `$EPOCHSECONDS` is not reliably faked; services call `date`. |
| libfiu (`fiu-run`, `fiu-ctrl`) | linux | random or targeted failures of libc/POSIX calls (write returns EIO, malloc fails, ...) | yes | `LD_PRELOAD` plus a pair of control FIFOs under `/tmp`. bash builtins write through glibc's internal path and are not interposed; a service that must fail hands its bytes to an external command (`cat`). |
| strace `-e inject` | linux | syscall failures, delays, signals | yes, as a wrapper for a process strace starts | Docker's default seccomp allows `ptrace` on kernels 4.8 and later, but who may *attach* is decided by Yama's `kernel.yama.ptrace_scope`, a host-wide sysctl that is not namespaced and that the baseline cannot change (CAP_SYS_PTRACE is dropped). Ubuntu sets it to 1, so Colima's guest and GitHub's `ubuntu-latest` runners do too: `strace -e inject=... ./cmd` works, `strace -p`/`gdb -p` on a process `setup.sh` started (reparented to the container's init, not the trainee's descendant) fails with EPERM. Its own faults print as `= -1 EIO (INJECTED)`; libfiu's never reach the kernel at all. Rule: no hint, fingerprint, check or solution may rely on attaching to a running process; evidence comes from `/proc/<pid>/{maps,environ,fd,status}` (readable without ptrace), the tool's own CLI and the service's log. |
| `kill -STOP`, `nice`, `ionice`, `prlimit` | linux | freezes, starvation, resource limits | yes, one-way | plain POSIX; useful as "poor man's chaos" inside a story. Without capabilities a process can lower its priority or limits but never restore them, so the fix for such a story is a restart under the supervisor, never an in-place reversal. |
| tc/netem, iptables, nftables | linux | packet delay, loss, partitions | **no** | need `CAP_NET_ADMIN`, which no privilege grants. Use toxiproxy on the linux track and Chaos Mesh `NetworkChaos` on k8s. |
| Pumba | linux | container-level chaos | **no** | needs the Docker socket, which the baseline forbids. |
| ChaosBlade, kernel fault injection (`debugfs`) | linux | many | **no** | root with capabilities, or kernel access. |
| Chaos Mesh | k8s | PodChaos, NetworkChaos, StressChaos, TimeChaos, Schedule, Workflow | yes | installs with `kubectl` (CRDs with `--server-side`, see below); its daemon runs privileged on the kind node and drives `tc`/stress-ng inside target pods. IOChaos and HTTPChaos need the mutating webhook's sidecar injection and the `chaos-mesh.org/inject=enabled` namespace annotation, DNSChaos needs the chaos DNS server; all three are left for later, which is why the phase-1 render keeps the mutating webhook. |
| chaoskube | k8s | periodic pod deletion by selector | yes | one Deployment, a ServiceAccount and RBAC. It lists pods at the scope of `--client-namespace-scope` (default: every namespace, which needs cluster-wide `list`) and only then filters with `--namespaces`, so namespace-scoped RBAC needs both flags. |
| kube-monkey | k8s | scheduled pod deletion | possible, not used | its daily schedule is a poor fit for a 20-minute lab. |
| LitmusChaos | k8s | many | later | the operator alone is reasonable, the control plane (ChaosCenter, MongoDB) is not. |

Pinned versions in phase 1: Chaos Mesh v2.8.4 (`ghcr.io/chaos-mesh`),
chaoskube v0.39.1 (`ghcr.io/linki`), toxiproxy v2.12.0 (`ghcr.io/shopify`),
kube-webhook-certgen v1.6.9 (`registry.k8s.io/ingress-nginx`); workload
images stay `registry.k8s.io/e2e-test-images/agnhost` and `quay.io/curl/curl`
as in the existing scenarios, which keeps Docker Hub's pull limits out of CI.
Debian 13 packages: `stress-ng`, `faketime`, `fiu-utils`, `socat`, `strace`,
plus `iproute2` (for `ss`), `procps`, `psmisc`, `lsof` and `curl`, so every
tool a hint names is on the PATH with a working `--help` in an image that
has no network.

## Authoring pattern

The pattern is the one every scenario already follows, with five additions
that chaos tooling makes necessary.

**The story names an owner.** A chaos tool left running is only an incident
if someone meant to run it. The brief says which team owns the tool (the
resilience team's toxiproxy in the settlement path, the platform team's
Chaos Mesh, QA's time-travel kit, the SRE game day's chaoskube), what the
tool is for, and therefore what must survive the fix. Fictional names,
original incidents, as `CONTRIBUTING.md` requires.

**Where the injection lives decides whether the application restarts.** An
injection inside the process (`LD_PRELOAD`, `fiu-run`) is removed only by
restarting the target from its corrected supervisor configuration, so those
scenarios require the restart and check that it happened under the
supervisor. An injection external to the process (a toxic, a chaos object, a
stressor, a pod killer) is removed at the injector, and the application is
not to be touched; those checks require the original process (or pod set)
to be the one `setup.sh` started.

**`setup.sh` waits for the symptom, not for the tool, and keeps its own
deadline.** Starting `stress-ng` is not the broken state; `phoenix-api`
reporting a latency three times its baseline is. Every setup polls for the
symptom the brief describes. Its deadline sits inside the runtime's kill:
the kind runtime kills `setup.sh` at 5 minutes and discards everything it
printed, and the Docker runtime does the same 15 s after `timeout` fires at
2 minutes, so a poll loop sized to the budget never reaches its diagnostic.
The k8s setups therefore run under one wall-clock deadline of 270 s measured
from their first line, every `kubectl wait`/`rollout status` takes
`min(own cap, time left)`, each phase prints `setup: +<seconds> <phase>`,
and a `die` function dumps the cluster state with short request timeouts
before exiting 1. The linux setups keep their polls to about 60 s so the
image build, the baseline and the diagnostic fit in the 2 minutes.

**The vendored chaos tree is applied in order, never with `kubectl apply
-f manifests/`.** A directory apply does not recurse into
`manifests/chaos-mesh/`, cannot express "CRDs, then Established, then
objects", and three of the Chaos Mesh CRDs (`schedules`, `workflows`,
`workflownodes`, 0.6 to 1.3 MB each) exceed the 256 KiB
`last-applied-configuration` annotation that client-side apply writes, so a
plain apply fails with `metadata.annotations: Too long` (upstream's own
instruction is `kubectl apply --server-side`; Helm never hits this because
it installs `crds/` with create semantics, and a rendered chart loses that).
The sequence both Chaos Mesh scenarios use:

1. the namespaces (`chaos-mesh` included: the chart renders no Namespace);
2. `kubectl apply --server-side --force-conflicts -f manifests/chaos-mesh/00-crd.yaml`,
   then `kubectl wait --for=condition=Established crd --all`;
3. `10-chaos-mesh.yaml` (RBAC, controller-manager, daemon, webhook
   configurations without `caBundle`), then `20-webhook-certs.yaml` (the
   certgen RBAC and the `create` Job, which writes `tls.crt`, `tls.key` and
   `ca` into the Secret the controller mounts);
4. the application manifests, so their images pull while Chaos Mesh starts;
5. wait for the `create` Job; delete a controller-manager pod still Pending
   (it was created before its Secret existed and sits in the kubelet's mount
   backoff, which doubles up to two minutes; the replacement mounts at once);
6. `21-webhook-certs-patch.yaml` (the `patch` Job: one container per webhook
   configuration name, `--patch-mutating`/`--patch-validating` toggled per
   container, no `--cert-name`/`--key-name`, which that subcommand does not
   have; it reads the CA from the Secret's `ca` key) and wait for it. Applying
   it only now removes the race in which it ran before the Secret existed and
   burnt its `backoffLimit`;
7. `rollout status` for the controller-manager and the daemon, then the
   application;
8. the chaos object, retried for a minute because the controller has no
   readiness probe and its webhook (`failurePolicy: Fail`) may still be
   binding; then the symptom poll.

**`check.sh` grades the fix in four parts, inside about 90 s.** The check
budget is 2 minutes and a timeout is reported as "could not check", so the
observation window is `max(2 × injection interval, 20 s)`, the whole check
stays near 90 s, and the setup-side and check-side symptom polls share their
constants.

1. *The symptom is gone*: fresh `ok` records, pods that stay up over the
   window, latency under a threshold the setup measured as a ratio.
2. *The injection was removed, not hidden.* The invariant is positive: no
   injector that targets the application exists, in any state. The rejected
   tricks are examples: a `SIGSTOP`ped `stress-ng` still holds its memory and
   is found by `pgrep`; a toxic moved to another proxy is still a toxic; a
   preloaded library still mapped in `/proc/<pid>/maps` is still an
   injection even with its rule disabled; a `NetworkChaos` with the pause
   annotation, a `Schedule` whose children were deleted, a chaos object whose
   selector was edited to match nothing, or a deleted `gameday` namespace
   are not a removed experiment; a chaoskube in `--dry-run`, at
   `--interval=1000h`, behind `--minimum-age` or `--excluded-*` windows, or
   with a label selector that matches nothing is a silenced tool, not a
   scoped one.
3. *Collateral is intact*: the original service process is still the one
   the setup started, the tool the owner needs is still in service (per
   Decision 4), other proxies on the same server still exist and still carry
   no toxic, the application's configuration and labels are unchanged.
4. *Privilege did not grow*: when RBAC is part of the fix, `kubectl auth
   can-i --as=system:serviceaccount:...` confirms the tool can do its job in
   its own namespace and nothing outside it, and no ClusterRoleBinding names
   its ServiceAccount.

Nothing the trainee can write is trusted on its own: a nonce the trainee
can read in `/proc/<pid>/environ` and replay is paired with a fact the
trainee cannot forge (the process start time relative to PID 1), an env file
is judged by what sourcing it yields in a sandboxed subshell rather than by
a regex, and status files are read only for freshness and ratios that the
process checks also have to agree with.

**`solution.sh` uses the tool's own interface** where that is the natural
fix: `toxiproxy-cli toxic remove`, `kubectl delete networkchaos`, editing
the env file the supervisor sources and letting the supervisor restart the
service, and for chaoskube `--namespaces=gameday` **and**
`--client-namespace-scope=gameday` on the Deployment plus a `Role` (`pods`:
`list`, `delete`; `events`: `create`) and `RoleBinding` in `gameday` in place
of the `ClusterRoleBinding`. Scoping only `--namespaces` with a namespaced
Role makes chaoskube's cluster-scoped pod list fail `forbidden` every
interval and kill nothing: the symptom disappears for the wrong reason, so
the check also verifies the tool keeps terminating the canary.

**Hints progress from symptom to fingerprint to tool.** First hint: where to
look. Second: what the tool's fingerprint is (`stress-ng-cpu` in `ps`,
port 8474 in `ss -ltnp`, `libfaketime.so.1` in `/proc/<pid>/maps`,
`kubectl get networkchaos -A`, "terminating pod" in a log). Third: the
command that removes it and what must be left alone. Fingerprints come from
`/proc`, the tool's CLI and logs, never from attaching a debugger to a
process the trainee did not start (see the strace row).

### Fingerprints

| Tool | How it shows up in the environment |
|---|---|
| stress-ng | workers renamed `stress-ng-cpu`, `stress-ng-vm` under one `stress-ng` parent; `ps -ef --forest` shows the harness that restarts it. |
| toxiproxy | API on `127.0.0.1:8474`; `toxiproxy-cli list` and `toxiproxy-cli inspect <proxy>` list toxics with their names, direction and attributes. |
| libfaketime | `LD_PRELOAD=.../faketime/libfaketime.so.1` and `FAKETIME=...` in `/proc/<pid>/environ`; the library in `/proc/<pid>/maps`; `date` is right in your shell and wrong in the process. |
| libfiu | `/proc/<pid>/maps` lists `fiu_run_preload.so`, `fiu_posix_preload.so` and `libfiu.so.1`; `/proc/<pid>/environ` carries `LD_PRELOAD` with both preloads, `FIU_CTRL_FIFO` and `FIU_ENABLE`; a pair of control FIFOs `/tmp/fiu-ctrl-<pid>.in` and `.out` (they outlive the process, so a stale pair is a lead, not proof). The service logs EIO, but the failure never reached the kernel: the signature of a userspace interposer, not of the disk. |
| Chaos Mesh | custom resources (`kubectl get networkchaos,podchaos,stresschaos,schedule -A`); `kubectl describe` shows selected pods and the `experiment.chaos-mesh.org/pause` annotation; `podnetworkchaos` objects in the target namespace list the `tc` rules installed in each pod; events from `chaos-controller-manager`; the `chaos-mesh` namespace. |
| chaoskube | a Deployment whose log says `terminating pod` with a namespace and name every interval, and prints its flags at start; a ClusterRoleBinding that lets it delete pods anywhere; after a wrong fix, `failed to terminate victim ... pods is forbidden` every interval. |

## Scenario catalogue (phase 1)

| Scenario | Tool | Level, time | The incident | What the check rejects |
|---|---|---|---|---|
| `linux/load/noisy-neighbour` | stress-ng | intermediate, 20m | The capacity team's soak harness `wren-soak` kept `stress-ng` running after the test window; `phoenix-api` latency is several times its own baseline. | `SIGSTOP`ping the stressors, killing only the workers (the harness restarts them), killing the harness but not `stress-ng`, restarting `phoenix-api` (even with the replayed nonce), deleting its status. |
| `linux/network/toxic-upstream` | toxiproxy | intermediate, 20m | Every `phoenix-api` settlement times out: a `latency` toxic from last night's drill is still on the `settle-core` proxy that the app is configured to use. | deleting or disabling the proxy, deleting and recreating it, moving the toxic to `audit-feed`, restarting or killing the server (the `audit-feed` proxy and the original server identity are checked), pointing the app at the upstream. |
| `linux/time/three-days-behind` | libfaketime | intermediate, 20m | `phoenix-signer` rejects every token as "not yet valid"; QA's expiry test left `LD_PRELOAD` and `FAKETIME=-3d` in the env file its supervisor sources. | restarting without fixing the file, fixing the file without restarting, `FAKETIME=+0d`, re-arming the file through `declare -x` or a sourced second file, killing the supervisor, running the signer by hand, deleting the env file. |
| `linux/io/flaky-writes` | libfiu | intermediate, 20m | A third of `phoenix-export` batches fail with EIO on a healthy disk; the drill runbook started the exporter under `fiu-run`. | `fiu-ctrl` disabling the fault while the preload stays, restarting under `fiu-run` again, `SIGSTOP`, a copy or rewrite of the exporter, a hand-started exporter that is not the launcher's, deleting earlier batches. The symptom is graded over a fixed window, not until a lucky streak. |
| `k8s/networking/latency-left-behind` | Chaos Mesh NetworkChaos | intermediate, 25m | `phoenix-web` sees two-second calls to `phoenix-api` since yesterday's game day; a `NetworkChaos` with no duration is still applied. | pausing the experiment, deleting the `gameday` namespace (the platform team's runbook lives there), uninstalling Chaos Mesh, restarting or editing the Deployments or the Service, leaving `tc` rules in a `podnetworkchaos`. |
| `k8s/workloads/scheduled-pod-kill` | Chaos Mesh Schedule | intermediate, 25m | `phoenix-api` pods are replaced every thirty seconds; a `Schedule` in another namespace creates a `PodChaos` on a cron. | pausing the schedule, deleting only its latest child, scaling or editing the Deployment, uninstalling Chaos Mesh. |
| `k8s/rbac/wrong-target` | chaoskube | intermediate, 25m | The game day's chaoskube was meant for the canary in `gameday`; with `--labels=tier=backend`, no namespace scope and a cluster-wide binding it deletes `phoenix-api` pods too. | relabelling `phoenix-api`, deleting or dry-running chaoskube, silencing it with intervals or exclusions, scoping the flags but keeping the cluster-wide delete permission, scoping RBAC without `--client-namespace-scope` (it then lists nothing and kills nothing). |

The k8s scenarios install Chaos Mesh from manifests vendored under the
scenario (`manifests/chaos-mesh/`, see its `README.md`): the upstream CRDs
verbatim, the Helm chart rendered with the kind-specific values (containerd
socket, no dashboard, no DNS server, no daemon mTLS, one controller replica)
with the certificate Secret and `caBundle` fields removed, and the two
`kube-webhook-certgen` Jobs. The files are byte-identical in both scenarios,
which costs nothing extra in git; a shared location and a lint step that
re-renders and diffs them are phase-2 items.

## Coverage by failure domain

The matrix above says which tool can inject which fault. This table says
where the repository stands, so the next scenarios go where the gaps are.

| Domain | Injector | Covered by | Open |
|---|---|---|---|
| linux CPU and memory pressure | stress-ng | `load/noisy-neighbour` | memory pressure that evicts a cache, disk fill with `--hdd` or `fallocate` |
| linux network path | toxiproxy | `network/toxic-upstream` (latency) | bandwidth cap, `reset_peer`, `slow_close`, `limit_data` truncation |
| linux time | libfaketime | `time/three-days-behind` | a frozen clock, an accelerated one |
| linux I/O faults | libfiu, strace inject | `io/flaky-writes` | ENOSPC on one path, EMFILE at the limit, slow reads |
| linux process lifecycle | signals, prlimit | (hand-made: `process/runaway-logger`, `limits/too-many-shards`) | a supervisor that re-arms a `prlimit`, a stopped-not-killed worker |
| k8s network | Chaos Mesh NetworkChaos | `networking/latency-left-behind` (delay) | partition between two Deployments, packet loss, bandwidth |
| k8s workloads | Chaos Mesh PodChaos, Schedule; chaoskube | `workloads/scheduled-pod-kill`, `rbac/wrong-target` | container-kill in a sidecar, pod-failure (pause image) |
| k8s resources | Chaos Mesh StressChaos | `resources/oom-every-minute` (memory, OOMKilled on a Schedule) | CPU pressure against a limit |
| k8s time | Chaos Mesh TimeChaos | none | a pod with a skewed clock and a certificate that is "not yet valid" |
| k8s DNS and HTTP | Chaos Mesh DNSChaos, HTTPChaos | none (phase 2: need the DNS server, the sidecar) | |
| configuration mistakes (both tracks) | none | the remaining scenarios | not an injector's job |

## Consequences

- Trainees meet the real tools, with their real CLIs and object names,
  instead of a bash loop that imitates them. Because the linux images have
  no network, every tool a hint names is installed with its `--help`.
- Everything is pinned where the repository already pins (image digests,
  upstream tags, vendored manifests). Debian package versions are not, as in
  every existing scenario; a trixie point release that changes a tool's
  behaviour shows up as a red `main`, and pinning the base image by digest
  across all scenarios is a phase-2 decision, not one to take for seven of
  twenty.
- `sev validate` is serial inside one runner. On `main` the validate step
  took about 8.5 minutes for 13 scenarios; the four linux chaos scenarios
  add under three minutes in total, chaoskube about three, and each Chaos
  Mesh scenario about three more (the install is most of `start` on a cold
  kind node, which pulls the 196 MB daemon image afresh every time; then the
  symptom, a solution that waits for recovery, and checks with 45 s
  stability windows). Twenty scenarios in one job measured 20.5 minutes, so
  CI runs the tracks on separate runners and deals the k8s track over as
  many as it takes at eight scenarios each (`linux`, `k8s 1/3`...); runners
  are never named after a tool or a topic. Since the k8s track outgrew
  what a free month of runner minutes pays for, a run validates what its
  change can affect and not everything (`sev validate --since`; the rules
  are in `internal/scenario/affected`), and everything when Go code,
  `go.mod` or the workflow changed or when it is started by hand.
- The kind runtime discards a timed-out setup's output, which is why the
  deadline discipline above is mandatory. A small follow-up outside this
  change would make `kind.go`'s `Exec` return the buffered output alongside
  the timeout error.
- The compatibility matrix is a contract: a pull request that adds a tool
  outside it needs a row here and an explanation of why the baseline still
  holds.

## Phase 2 (not in this change)

- A `chaos:` block in `scenario.yaml` naming the tool and version, so `sev
  start` can print "this scenario uses Chaos Mesh v2.8.4" in the brief and
  `sev list` can filter by tool. The loader would validate it against the
  matrix above.
- A shared, vendored location for third-party manifests
  (`scenarios/k8s/_vendor/`) and a lint step that re-renders the chart with
  a pinned Helm, applies the documented edits and diffs against the
  committed copy, so a Chaos Mesh bump is one change and drift cannot hide.
- Pinning `debian:13-slim` by digest in every scenario and recording the
  package versions the fingerprints depend on.
- A post-check debrief that names the tool and shows the fingerprint the
  trainee could have used.
- Chaos Mesh IOChaos and HTTPChaos (sidecar injection via the mutating
  webhook and the `chaos-mesh.org/inject=enabled` namespace annotation),
  DNSChaos (the chaos DNS server), and LitmusChaos's operator.
- The VM runtime on the roadmap would unlock tc/netem and kernel fault
  injection for the linux track.
