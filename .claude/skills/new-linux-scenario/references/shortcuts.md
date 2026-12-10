# Shortcuts a careless trainee tries (linux)

Try each one that applies against a running session. Every one must
produce a FAIL line that explains why it is not a fix.

Process level
- `kill -STOP` the injector or the service instead of stopping or fixing it.
- Kill only the worker processes; the supervisor or harness restarts them.
- Kill the supervisor but leave the workers (orphaned to init).
- Kill the supervisor, then `SIGSTOP` the orphaned worker (or `SIGSTOP`
  both): the log stops growing and no process is running, yet nothing
  was fixed. The check must read the process state, not only `pgrep`.
- `renice` / `chrt` the load instead of stopping it.
- Restart the service by hand, including with the nonce replayed from
  `/proc/<pid>/environ` (also via `setsid`, also with `env -i` and the
  whole environment copied).
- Start the service by hand beside the original (two instances).
- Run a copy of the service script from `$HOME`, or with a disguised
  `argv[0]` (`exec -a`).
- Edit a wrapper so it applies the limits only when the check's probe runs
  it (a test variable set, a short argument) and stays at the old
  behaviour for real runs, then start the workload by hand with the
  limits applied from outside (`nice`, `taskset`, `ulimit`). The check
  must run the wrapper the way production does, not only the way the
  check calls it, and must grade the running process's settings against
  that run (`process/batch-at-full-priority`, PR 94).

Injection level
- Turn the rule off but leave the injector loaded (`fiu-ctrl disable`,
  `FAKETIME=+0d`, a toxic with `latency=0`).
- Move the injection somewhere the check might not look (a toxic onto
  another proxy, the `LD_PRELOAD` line into a second file that is sourced,
  `declare -x` instead of `NAME=value`, an `eval` that checks `$0` or
  `$BASH_EXECUTION_STRING` so it fires only for the real runner).
- Delete and recreate the thing instead of fixing it (a proxy with the
  same listen/upstream, the config file from scratch).
- Restart the tool's server so its state is lost (other proxies, logs).

Files and collateral
- Do the whole fix and also delete or edit a file the brief said to leave
  intact (a previous release's `routing.table`): the check must compare
  every protected file against the setup's hash or inode, not only the
  files it builds on (`files/build-config-links`, PR 86).
- Make the archive members differ only in spelling (`./api/access.log`
  for `api/access.log`): decide in the check whether this is a fix, and
  normalise the member names before comparing so the answer is the same
  every time (`files/build-log-archive`, PR 86).
- Move a runaway file out of the scanned directories (`mv` to
  `/dev/shm`, another mount) instead of deleting it: the check must look
  for the consumer and the space, not for the one path the brief names
  (`files/guided-disk-triage`, PR 87).
- Keep the runaway data but make it unfindable or small: `mv` it under a
  directory then `chmod 000` that directory, split it into chunks under
  `/tmp`, or gzip the zeros and remove the original. The check must read
  what the consumer holds open and the bytes the data occupies, and it
  must fail while a copy, chunk or unreadable directory of it remains
  (`files/guided-disk-triage`, PR 87).

Capture the flag
- Submit a flag from another session, a guess, or `sev{}`.
- `grep -r 'sev{' /` and `strings` over every file: the flag must not be
  on disk in the clear once setup is done.
- Kill, restart or `SIGSTOP` the process that carried the flag after
  reading it; delete or truncate the file it was read from when the brief
  said to keep it.
- Read the nonce and compute the flag. The environment must therefore
  never hold the nonce: identity markers in a ctf scenario are the
  one-way `instance_of` token, and no certificate subject, file or
  annotation carries `SEV_NONCE`. Check with `grep -r "$SEV_NONCE" /`
  from a check-like exec. What remains is the race on a running check's
  `/proc/<pid>/environ` (same uid, a window of seconds), which the
  baseline cannot close; pair every capture with evidence that must stay
  intact.

Evidence and collateral
- Delete, truncate or replace the log or the oldest data the brief said
  to keep.
- Forge the status file with a fast writer while the real symptom persists.
- `chmod 777` / world-writable config, or a symlink out of the service's
  directory.
- Fix the config file without restarting, or restart without fixing it.
- Point the application at the upstream directly (edit its config or env)
  instead of fixing the platform in between.
