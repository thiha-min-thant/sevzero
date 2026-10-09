# sevzero

A local-first chaos engineering lab for Linux and Kubernetes. Real chaos
tools (stress-ng, toxiproxy, libfaketime, libfiu, Chaos Mesh, chaoskube)
break a deliberately isolated environment; you get a shell, a clock, and a
grader that only accepts fixes you could defend in a code review. The same
scenarios double as practice for SRE, platform and DevOps interviews and for
hands-on exams.

```
$ sev start runaway-logger
The log that would not stop  (linux/process/runaway-logger)
Level: intermediate   Time limit: 20m   Type: fix
...
sev@runaway-logger:~$ lsof /var/log/wren/agent.log
sev@runaway-logger:~$ ps -ef --forest
sev@runaway-logger:~$ kill 3020 3061
sev@runaway-logger:~$ exit

$ sev check
PASS: the agent is gone, the log is intact and no longer growing
PASSED  elapsed 4m12s of 20m, hints used 0.
```

Linux scenarios run in a hardened container. Kubernetes scenarios run in a
throwaway [kind](https://kind.sigs.k8s.io/) cluster with its own kubeconfig.
Everything is local; nothing phones home.

## Scenarios

Twenty-three scenarios across seventeen topics, each an original incident
with a check that only accepts a fix a reviewer would sign off on. Three
are capture-the-flag scenarios: the flag sits where an investigation leads
(a deleted file a process still holds open, a loopback listener nobody
wrote down, a value a container snapshotted before it was rotated) and is
submitted with `sev check --flag`; the check still grades what had to stay
intact. Scenarios are
filed by failure domain, never by tool; wherever the fault is something a
chaos tool injects (latency, lost packets, killed pods, CPU and memory
pressure, clock skew, failing writes) the scenario uses the real tool:
stress-ng, toxiproxy, libfaketime, libfiu, Chaos Mesh or chaoskube. The
remaining scenarios are configuration mistakes, which no injector produces.
The design is in [docs/chaos-engineering.md](docs/chaos-engineering.md).

| Scenario | Level | Time | The incident |
|---|---|---|---|
| `linux/process/runaway-logger` | intermediate | 20m | A telemetry agent with a stuck debug flag is filling the disk, and something keeps restarting it. Stop it without losing the log the review needs. |
| `linux/disk/phantom-space` | intermediate | 20m | Space keeps disappearing but `du` finds nothing: a writer holds a deleted log open. Reclaim it without restarting the writer. |
| `linux/scheduling/works-by-hand` | beginner | 15m | A scheduled job fails every time but works by hand. The scheduler's environment is not your shell's. |
| `linux/dns/name-not-found` | intermediate | 20m | A pinned hostname in `/etc/hosts` stops resolving. The name service switch has been "simplified". Needs the `root` privilege. |
| `linux/permissions/too-open-to-start` | beginner | 15m | An API refuses to start after a config push left its credentials file readable by everyone. |
| `linux/config/invisible-character` | beginner | 15m | A worker cannot resolve `localhost`. A settings file edited on a laptop carries invisible characters. |
| `linux/limits/too-many-shards` | intermediate | 20m | A daemon that keeps a file open per shard hits "Too many open files" after the shard count grew. |
| `linux/process/gone-but-not-forgotten` | intermediate | 20m | CTF. A settlement replay is waiting on the partner; its single-use resume token was on the first line of a checkpoint file the cleanup job deleted. The run still holds it open. Recover the token without touching the run. |
| `linux/network/port-nobody-wrote-down` | intermediate | 20m | CTF. A maintenance endpoint listens on loopback on a port chosen at start, behind a header whose key is in a config file; the runbook page is gone. Pull the receipt and leave the endpoint up. |
| `k8s/rbac/forbidden-settings` | intermediate | 25m | A Deployment never becomes Ready because its ServiceAccount cannot read one ConfigMap. Fix it with least privilege. |
| `k8s/probes/healthy-but-not-ready` | beginner | 15m | The pod runs and logs happily, yet the Service has no endpoints. The readiness probe asks the wrong port. |
| `k8s/networking/no-endpoints` | beginner | 15m | A Service forwards nothing because its selector does not match the pods it is meant for. |
| `k8s/resources/over-quota` | intermediate | 20m | A Deployment shows 0/1 with no pods at all. The namespace quota rejects a request made a thousand times too large. |
| `k8s/storage/unbound-claim` | intermediate | 20m | A pod stays Pending on a claim for a StorageClass this cluster does not have, and most of a claim is immutable. |
| `k8s/config/missing-key` | beginner | 15m | A container never starts because the Deployment asks the ConfigMap for a key that is not there. |
| `linux/load/noisy-neighbour` | intermediate | 20m | The capacity team's soak harness kept `stress-ng` running after the test window; `ledger-api` is several times slower than its baseline. Stop the load for good without touching the API. |
| `linux/network/toxic-upstream` | intermediate | 20m | Every settlement times out: last night's resilience drill left a latency toxic on the toxiproxy the app is configured to use. Take the toxic off; the proxy layer stays. |
| `linux/time/three-days-behind` | intermediate | 20m | A signer rejects every token as "not yet valid" while the host clock is right. QA's time-travel kit is still preloaded into the service through the env file its supervisor sources. |
| `linux/io/flaky-writes` | intermediate | 20m | A third of export batches fail with I/O errors on a healthy disk. The drill runbook started the exporter under libfiu's `fiu-run`, and nobody started it the normal way since. |
| `k8s/networking/latency-left-behind` | intermediate | 25m | Since yesterday's game day every call to `ledger-api` takes two seconds. A Chaos Mesh `NetworkChaos` with no duration is still applied; remove it, do not pause it, and leave Chaos Mesh installed. |
| `k8s/workloads/scheduled-pod-kill` | intermediate | 25m | `ledger-api` pods are replaced every thirty seconds without crashing. A Chaos Mesh `Schedule` in another namespace spawns a `PodChaos` on a cron. |
| `k8s/config/stale-environment` | intermediate | 20m | CTF. The platform team rotated a token in the ConfigMap; last night's batches went out under the previous value, which now exists only in the environment of the pod that is still running. Recover it without restarting or replacing the pod. |
| `k8s/rbac/wrong-target` | intermediate | 25m | The game day's chaoskube was meant for the canary in `gameday`; without a namespace scope and with a cluster-wide binding it deletes `ledger-api` pods too. Scope the tool and its permissions; it must keep running. |

`sev list` prints them; `sev check` tells you what a reviewer would reject
(`chmod 777`, `cluster-admin`, deleting the evidence, pausing instead of
stopping, editing the application instead of the platform...).

## Prerequisites

- Go 1.27 or newer to build `sev`.
- Docker with BuildKit: Docker Desktop, or [Colima](https://github.com/abiosoft/colima)
  with the `docker-buildx` plugin (`brew install docker docker-buildx`, then
  link the plugin as the formula's caveat says).
- For Kubernetes scenarios: [kind](https://kind.sigs.k8s.io/) 0.33 or newer
  and `kubectl`.

`sev` talks to whatever `docker context` is current, so Colima and other
non-default sockets work without configuration.

## Install

```bash
go install github.com/thiha-min-thant/sevzero/cmd/sev@latest
```

Or from a checkout:

```bash
make build        # -> bin/sev
```

`sev` looks for scenarios in `./scenarios` (override with `--scenarios` or
`SEV_SCENARIOS`), so run it from the repository root or point it at your
copy of the `scenarios` directory.

## Commands

| Command | What it does |
|---|---|
| `sev list [--json]` | Scenarios available, and your active sessions. |
| `sev start <scenario> [--no-shell] [--yes]` | Print the brief and the sandbox baseline, build the environment, break it, open a shell. Extra privileges a scenario declares are shown and must be confirmed. |
| `sev shell` | Re-attach to the running session. |
| `sev check [--flag sev{...}]` | Grade the fix, or the flag in a capture-the-flag scenario. Exit 0 passed, 1 not yet, 2 could not check. |
| `sev hint [--all]` | Reveal the next hint (counted in your run record). |
| `sev stop [--all]` | Tear the environment down. |
| `sev validate <scenario> \| --all [--keep]` | Prove a scenario works: start, check must fail, solution must pass, stop. |

A scenario can be named by its full id, by `topic/name`, or by `name` when
that is unambiguous. With more than one active session, pass `--session`.

## Where things live

Sessions and run records are stored under `~/.sevzero` (override with
`--home` or `SEV_HOME`):

```
~/.sevzero/sessions/<id>/session.json   state, timer, hints used
~/.sevzero/sessions/<id>/transcript.log what your shell showed
~/.sevzero/sessions/<id>/kubeconfig     Kubernetes sessions only
~/.sevzero/runs.jsonl                   one line per start, check, hint, stop, validate
```

Your `~/.kube/config` is never read or written.

## Security model, briefly

Every Linux scenario container runs as a non-root user with all capabilities
dropped, `no-new-privileges`, 1 CPU, 512 MiB, 256 PIDs, no network, no host
mounts and no Docker socket. A scenario may declare extra privileges in its
`scenario.yaml`; `sev start` prints them before anything runs. Reference
solutions are streamed to the grader over stdin and never copied into the
environment. The full threat model is in [SECURITY.md](SECURITY.md).

## Writing scenarios

See [spec/scenario-format.md](spec/scenario-format.md) for the file layout,
the script contract and the environment variables,
[docs/chaos-engineering.md](docs/chaos-engineering.md) for how scenarios use
chaos engineering tools as fault injectors (which tools work under the
sandbox, the authoring pattern, what checks must reject), and
[CONTRIBUTING.md](CONTRIBUTING.md) for the originality rule and the
checklist. `sev validate` is the gate, locally and in CI.

## Roadmap

- AI agents: a scenario generator, a tutor, a reviewer that reads the
  transcript, and a solver to validate difficulty.
- The `guided` scenario type (the schema already allows it).
- A VM runtime for kernel, boot and storage scenarios.

## License

Apache-2.0. See [LICENSE](LICENSE).
