# Security

What the `sevzero` sandbox enforces and what it does not protect.

## Reporting a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/thiha-min-thant/sevzero/security/advisories/new) ("Report a vulnerability" under the Security tab).
Include the version or commit, runtime (Docker or kind), platform, and reproduction steps. Expect an
acknowledgement within a few days, and allow a reasonable fix window before public disclosure.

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

## Reporting a scenario that accepts an insecure fix

A `check.sh` that accepts an insecure fix is a scenario bug. [Open a regular issue](https://github.com/thiha-min-thant/sevzero/issues/new?template=bug_report.yml) with the fix you
applied and the `sev check` output; private reporting is only needed for sandbox weaknesses.
