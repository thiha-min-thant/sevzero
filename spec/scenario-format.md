# Scenario format

A scenario is one directory under `scenarios/<track>/<topic>/<name>/`. The
directory name must match the `id` field inside `scenario.yaml`, so
`scenarios/linux/process/runaway-logger/scenario.yaml` declares
`id: linux/process/runaway-logger`.

The machine-readable contract for `scenario.yaml` is
[`scenario.schema.json`](scenario.schema.json) (JSON Schema draft 2020-12).
`sev` enforces the same rules in Go and rejects unknown fields.

## Files

| File | Track | Purpose |
|---|---|---|
| `scenario.yaml` | all | Metadata, brief, hints, declared privileges. |
| `setup.sh` | all | Creates the broken state after the environment is up. |
| `check.sh` | all | Grades the environment. Exit 0 pass, 1 fail. |
| `solution.sh` | all | Reference fix. Used only by `sev validate`. Never copied into the environment. |
| `Dockerfile` | linux | Builds the scenario image. Must set a non-root `USER` and provide `bash`. |
| `cluster.yaml` | k8s | kind cluster configuration. Pin the node image by digest. |
| `manifests/` | k8s | Kubernetes manifests applied by `setup.sh`. |

Anything else in the directory is sent to the Docker build context (linux
track), except `solution.sh` and dotfiles, which are always excluded. A
`COPY solution.sh` in a Dockerfile therefore fails the build.

## scenario.yaml

```yaml
spec_version: 1
id: linux/process/runaway-logger      # track/topic/name, equals the directory path
title: The log that would not stop     # 3-80 characters
description: |                         # 20-2000 characters, Markdown, no spoilers
  The brief the user reads before starting.
track: linux                           # linux | k8s
topic: process                         # lowercase, digits, dashes
level: intermediate                    # beginner | intermediate | advanced
time_limit: 20m                        # Go duration, whole minutes or hours, 5m-4h
type: fix                              # fix | ctf | guided (only fix is implemented)
hints:                                 # 1-10 entries, revealed one at a time
  - First nudge.
  - Second nudge.
privileges: []                         # optional, see Privileges
```

`time_limit` is advisory in this phase. `sev` shows the remaining time when
you enter the shell and records whether a check happened inside the limit.
It never kills a session for running over.

## Lifecycle

1. `sev start <scenario>` prints the brief, the security baseline and any
   declared privileges, provisions the environment, runs `setup.sh`, then
   opens a shell (`--no-shell` skips the shell).
2. `sev shell` re-attaches. `sev hint` reveals the next hint.
3. `sev check` runs `check.sh` and reports pass or fail. It can be run as
   often as you like.
4. `sev stop` tears everything down.

`sev validate <scenario>` runs the loop every scenario must survive:
start, `check.sh` must fail, `solution.sh` must succeed, `check.sh` must
pass, stop. Any deviation is a non-zero exit, and CI runs it for every
scenario in the repository.

## Script contract

Scripts are streamed to `bash -s` over standard input. They are never
written into the container or the cluster, which is what keeps
`solution.sh` out of the user's reach and `check.sh` out of their edit path.

Because standard input carries the script itself, scripts must not read
from it. Give background processes their own input (`</dev/null`) and
detach them (`setsid`, output redirected) so the exec can finish while
they keep running.

- linux track: scripts run inside the container, as the image's `USER`,
  through a Docker exec, wrapped in `timeout`. They have no network unless
  the scenario declares the `network` privilege. The image must provide
  `bash` and coreutils (`timeout`, `sleep`). `sev` ignores the image's
  `ENTRYPOINT` and `CMD`: the container's main process is a sleeper, and
  services are started by `setup.sh`.
- k8s track: scripts run on the host, as the user running `sev`, with the
  working directory set to the scenario folder so `manifests/` resolves
  relatively. They need `kubectl` on the host and are not sandboxed, so
  keep them to `kubectl` against `$KUBECONFIG` and files under
  `$SEV_SCENARIO_DIR`. Write them for bash 3.2 so they work on macOS.

### Environment variables

| Variable | Available to | Meaning |
|---|---|---|
| `SEV_SCENARIO_ID` | all scripts | e.g. `linux/process/runaway-logger` |
| `SEV_SESSION_ID` | all scripts | e.g. `runaway-logger-3f9a1c2d` |
| `SEV_NONCE` | all scripts | Random hex generated per session and stored only on the host. `setup.sh` can plant it in the environment and `check.sh` can look for it, which lets checks detect deleted or recreated state without trusting anything the user can edit. |
| `SEV_SCENARIO_DIR` | k8s scripts | Absolute path of the scenario folder on the host. |
| `KUBECONFIG` | k8s scripts and shell | The session's own kubeconfig. `sev` never reads or writes `~/.kube/config`. |

### Exit codes and output

| Script | Exit 0 | Exit 1 | Other | Timeout |
|---|---|---|---|---|
| `setup.sh` | ready | error | error | 2 min (linux), 5 min (k8s) |
| `check.sh` | pass | fail | check could not run | 2 min |
| `solution.sh` | fixed | error | error | 3 min |

`check.sh` prints one `FAIL: <reason>` line per problem it finds, in plain
language the user can act on, and `PASS` when everything is in order. It
must be safe to run repeatedly and must not change the environment.

### What a check must reject

A check passes only for fixes that would survive a code review. Checks must
fail on shortcuts that make the symptom go away by weakening security or
destroying evidence, for example `chmod 777`, world-writable files,
disabling a service that should keep running, deleting the data the task
said to keep, or granting `cluster-admin` and wildcard RBAC verbs.

## Security baseline

Every linux scenario container runs with:

- the image's non-root `USER` (refused if the image runs as root),
- all capabilities dropped and `no-new-privileges`,
- 1 CPU, 512 MiB memory with swap disabled, 256 PIDs,
- no network (`--network none`),
- no bind mounts, no volumes, no device access, no Docker socket,
- a tiny init as PID 1 so background processes are reaped.

### Privileges

`privileges` lists the only deviations a scenario may request. `sev` prints
them before starting and asks for confirmation.

| Privilege | Effect |
|---|---|
| `network` | The container gets the default bridge network and egress. |
| `root` | Execs and the shell run as uid 0. Capabilities stay dropped. |

The k8s track does not accept privileges in this phase. kind runs its node
as a privileged Docker container by design; `sev` uses kind's defaults
unchanged and says so before creating a cluster.

## Authoring checklist

- The story, names, scripts and manifests are your own work.
- `setup.sh` leaves the environment broken in exactly one way the brief describes.
- `check.sh` fails before the fix, passes after `solution.sh`, and rejects the
  insecure shortcuts you can think of. Try them.
- `shellcheck` is clean for every script and `hadolint` for the Dockerfile.
- `sev validate <id>` exits 0 on your machine.
