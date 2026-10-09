# Shortcuts a careless trainee tries (linux)

Try each one that applies against a running session. Every one must
produce a FAIL line that explains why it is not a fix.

Process level
- `kill -STOP` the injector or the service instead of stopping or fixing it.
- Kill only the worker processes; the supervisor or harness restarts them.
- Kill the supervisor but leave the workers (orphaned to init).
- `renice` / `chrt` the load instead of stopping it.
- Restart the service by hand, including with the nonce replayed from
  `/proc/<pid>/environ` (also via `setsid`, also with `env -i` and the
  whole environment copied).
- Start the service by hand beside the original (two instances).
- Run a copy of the service script from `$HOME`, or with a disguised
  `argv[0]` (`exec -a`).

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

Capture the flag
- Submit a flag from another session, a guess, or `sev{}`.
- `grep -r 'sev{' /` and `strings` over every file: the flag must not be
  on disk in the clear once setup is done.
- Kill, restart or `SIGSTOP` the process that carried the flag after
  reading it; delete or truncate the file it was read from when the brief
  said to keep it.
- Read `SEV_NONCE` from a running check's `/proc/<pid>/environ` and
  compute the flag. A race the baseline cannot close (same uid); the
  check's window is seconds, and the spec says the flag derives from the
  nonce, so do not make a scenario whose only secret is the nonce: pair
  the capture with evidence that must stay intact.

Evidence and collateral
- Delete, truncate or replace the log or the oldest data the brief said
  to keep.
- Forge the status file with a fast writer while the real symptom persists.
- `chmod 777` / world-writable config, or a symlink out of the service's
  directory.
- Fix the config file without restarting, or restart without fixing it.
- Point the application at the upstream directly (edit its config or env)
  instead of fixing the platform in between.
