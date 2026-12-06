# Security

sevzero exists to let you break things safely. This document says what the
sandbox does and does not protect, so you can decide what to run.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting on this repository ("Report a
vulnerability" under the Security tab). Please include the version or
commit, the runtime (Docker or kind), your platform, and steps to
reproduce. You will get an acknowledgement within a few days. Please give
us a reasonable window to fix the issue before publishing details.

## Supported versions

Only the `main` branch is supported. There are no backports.

## What the sandbox guarantees

Every Linux scenario container is created with these settings, enforced by
`internal/policy` and verified by `TestContainerIsHardened` against a real
daemon in CI:

- runs as the image's non-root user (images that run as root are refused);
- all Linux capabilities dropped and `no-new-privileges` set, so nothing
  inside can regain them, including setuid binaries;
- Docker's default seccomp and AppArmor profiles, untouched;
- 1 CPU, 512 MiB of memory with swap disabled, 256 processes;
- no network (`--network none`);
- no bind mounts, volumes, devices or Docker socket;
- a minimal init as PID 1 so background processes are reaped.

A scenario can request two deviations in `scenario.yaml`: `network` (the
default bridge network, with egress) and `root` (execs run as uid 0 with
capabilities still dropped). `sev start` prints them and asks before
starting. Anything else is impossible to declare and is rejected by the
loader.

Other properties:

- The reference solution is never copied into the environment. Scripts are
  streamed to `bash -s` over an exec's stdin, and the build context sent to
  Docker excludes `solution.sh`, so a Dockerfile cannot copy it either.
- Each Kubernetes session has its own kubeconfig under `~/.sevzero`.
  `sev` never reads or writes `~/.kube/config`, and scripts run with a
  minimal environment that cannot inherit your `KUBECONFIG`.
- `sev shell --node <node>` is available only on Kubernetes sessions. It
  queries `kind get nodes --name <cluster>` and accepts only node containers
  belonging to that session's cluster, so it can never exec into arbitrary
  containers on the host. It is refused on Linux sessions.
- The per-session nonce used by checks lives only on the host, so a
  trainee inside the container cannot forge a passing state.

## What the sandbox does not guarantee

- **Docker and kind are root-equivalent on your machine.** Anyone who can
  talk to the Docker daemon can escape any container. sevzero reduces
  what a scenario can do once it is running; it does not change what
  Docker itself can do.
- **kind nodes are privileged containers by design.** sevzero uses kind's
  defaults unchanged. A workload inside the cluster is contained by
  Kubernetes and the node's container runtime, not by sevzero's baseline.
  `sev shell --node <node>` attaches an interactive root `bash` shell inside
  one of the session's kind node containers (via `docker exec -it`), so node
  faults such as a stopped kubelet or broken static pod manifest can be
  diagnosed and repaired directly.
- **Image builds run with network access and run the Dockerfile's `RUN`
  steps.** Building is as trusted as running `docker build` yourself.
- **Kubernetes scenario scripts run on the host**, as your user, with
  `kubectl`, `SEV_CLUSTER` and the session kubeconfig. They are not
  sandboxed.
- **Transcripts and run records are stored in plain text** under
  `~/.sevzero`. They contain what your shell showed, including anything
  you typed or printed. Delete them if that matters to you.

In short: only run scenarios you trust, exactly as you would only run
Dockerfiles and shell scripts you trust. Review the scenario directory of
anything you did not write before `sev start`.

## Reporting a scenario that lets an insecure fix pass

That is a bug in the scenario's `check.sh`. Open a normal issue with the
fix you applied and the output of `sev check`; it does not need private
reporting unless it reveals a sandbox weakness.
