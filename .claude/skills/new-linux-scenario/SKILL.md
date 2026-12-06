---
name: new-linux-scenario
description: Create a new sevzero Linux scenario, either a troubleshooting one (a broken container the trainee fixes, graded by check.sh) or a capture-the-flag one (a flag hidden where an investigation leads, submitted with sev check --flag), from a story, a symptom or a tool name. Use this whenever someone wants to add, scaffold, draft, generate or write a linux scenario, lab, incident, exercise, challenge or CTF for the linux track, including ones driven by chaos engineering tools (stress-ng, toxiproxy, libfaketime, libfiu, strace), even if they only name a topic like "disk full" or "a cron job that fails". Not for Kubernetes scenarios (use new-k8s-scenario).
---

# New Linux scenario

A sevzero scenario is one directory under `scenarios/linux/<topic>/<name>/`
with a brief, a Docker image, and three scripts: `setup.sh` breaks the
environment, `check.sh` grades the fix, `solution.sh` is the reference fix
`sev validate` runs. The hard part is not the breakage; it is a check that
only accepts a fix a code reviewer would sign off on. Work in this order.

## 1. Pin the incident down before writing files

Get these from the request or the conversation; ask only for what you
cannot infer, and propose defaults for the rest:

- **Topic and name**: lowercase, dashes, filed by failure domain
  (`load`, `network`, `time`, `io`, `disk`, `process`...), never by tool
  name. Run `bin/sev list` and read `docs/scenarios.md` so the new one is
  not a near duplicate of an existing lesson.
- **Story**: who owns the broken thing, what the on-call sees, what must
  survive the fix. Fictional names in the repository's universe, two of them:
  product workloads are `phoenix-<role>` (`phoenix-api`,
  `phoenix-gateway`, `phoenix-reporter`), platform tooling is
  `wren-<role>` (the Wren agent, `wren-certd`, `wren-soak`); the company
  is Ledger (`ledger-db`, `/var/lib/ledger`). The id and title stay
  plain. Original work only (`CONTRIBUTING.md`).
- **The one break** and **the reviewer-grade fix**. Wherever the fault is
  a runtime one (CPU or memory pressure, latency, cut connections, clock
  skew, failing writes, a filled disk), reach for the chaos tool that
  injects it before hand-rolling a bash loop: `docs/chaos-engineering.md`
  has the compatibility matrix (what works under the sandbox: non-root,
  no capabilities, no network), the coverage table by domain, and the
  authoring pattern, which is binding. Configuration mistakes are not an
  injector's job; those scenarios stay hand-made.
- **Where the injection lives** decides whether the application restarts:
  inside the process (`LD_PRELOAD`, `fiu-run`) means the fix restarts it
  from its corrected supervisor configuration; outside it (a toxic, a
  stressor, a bad config read at runtime) means the original process must
  survive untouched.
- **Level and time**: beginner 15m, intermediate 20m, advanced 30m.
- **Type**: `fix` (repair, graded on the state) or `ctf` (a flag found
  where the investigation leads and submitted with `sev check --flag`).
  A ctf still teaches one mechanism (`/proc/<pid>/fd` of a deleted file,
  a loopback listener and its config, a process environment); the flag is
  the proof the trainee got there. It is still filed by failure domain.

Read `spec/scenario-format.md` once: it is the contract (stdin streaming,
exit codes, the 2-minute setup and check timeouts, the environment
variables, the privileges).

## 2. Scaffold

```bash
.claude/skills/new-linux-scenario/scripts/scaffold.sh <topic> <name> <service> "Title" [--ctf]
```

It creates the directory from the templates in `assets/` with every
placeholder filled: a brief with TODOs, a Debian 13 Dockerfile with the
trainee's toolbox (procps, psmisc, lsof, less, vim-tiny, nano), a small
bash service that writes an atomic status file, and the three scripts with
the identity, freshness and shortcut skeletons already in place. Then fill
the TODOs. Keep the service a short bash loop: the point is the symptom,
not the application.

## 3. Write the scripts the way the repository does

- `setup.sh`: `set -euo pipefail`; start the service with the session
  nonce in its environment, `setsid nohup ... </dev/null >/dev/null 2>&1 &`
  (scripts are streamed over stdin, so nothing may read it and nothing may
  hold the exec open); then wait for the **symptom** with a bounded loop
  and exit 1 with `ps -ef --forest` and the status on stderr if it never
  comes. Keep the whole script under about 100 s: sev kills it at 120 s.
- `check.sh`: `set -uo pipefail`; one `say_fail` line per problem; never
  changes the environment; judged in four parts (symptom gone, injection
  removed rather than hidden, collateral intact, nothing the trainee can
  write trusted on its own). The template pairs the nonce with the
  process start time relative to PID 1 because the nonce alone is
  readable in `/proc/<pid>/environ` and replayable. Read
  `references/check-patterns.md` for the snippets (stopped processes,
  anchored `pgrep`, ratios instead of absolute milliseconds, env files
  judged by what sourcing them yields, CPU attribution from `/proc`).
- `solution.sh`: `set -euo pipefail`; the fix through the tool's own
  interface, then wait for recovery with a bounded loop.
- Hints: three, going symptom, fingerprint, command. Fingerprints come
  from `/proc`, `ps`, logs and the tool's CLI; never from attaching a
  debugger to a process the trainee did not start (`strace -p` fails
  under Yama on most hosts).
- Architecture: never hard-code `x86_64-linux-gnu`; resolve library paths
  with a glob at setup time. Users run this on arm64 too.
- For a **ctf** (`--ctf` templates): `setup.sh` and `check.sh` both carry
  the `flag_of` function from the spec (sha256 of `nonce:scenario id`,
  sixteen hex digits inside `sev{}`); setup plants the flag so that
  `grep -r 'sev{' /` finds nothing once it is done, and the check grades
  the flag in `SEV_FLAG` (empty means "none submitted yet", a FAIL line
  that says so) plus the collateral: the process that carried it is the
  original one and the evidence is still there. `solution.sh` finds the
  flag the trainee's way and prints it as its last line; it never
  computes it. Hints go symptom, fingerprint, command like a fix.

## 4. Prove it

```bash
make lint                      # gofmt, vet, shellcheck -S style, hadolint, schema
bin/sev validate linux/<topic>/<name>
```

`validate` must show: start ok, check-before ok (the check fails on the
broken state, or without a flag), solution ok, check-after ok, stop ok. Then start a session
(`bin/sev start --no-shell linux/<topic>/<name>`), act as a careless
trainee, and confirm `bin/sev check` prints an explanatory FAIL line for
each shortcut in `references/shortcuts.md` that applies, plus the ones
specific to your story. A shortcut that passes means the check is too
weak; fix the check, not the shortcut list. Stop the session with
`bin/sev stop --all` afterwards.

## 5. Finish

- Add the row to `docs/scenarios.md` and bump the counts in `README.md` and
  `docs/scenarios.md`. CI picks up the scenario from its directory and deals
  runners automatically, so nothing in `.github/workflows/ci.yml` changes.
- List the shortcuts you tried, and the FAIL line each produced, in the
  pull request (the CONTRIBUTING checklist asks for them) together with
  the `sev validate` output.
