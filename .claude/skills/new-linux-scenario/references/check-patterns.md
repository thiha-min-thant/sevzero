# check.sh patterns that have survived review (linux)

Every snippet here exists because a reviewer got a bad fix past an
earlier version of a check. Use the ones your story needs.

## A process that is paused is not a stopped one

`pgrep` finds a SIGSTOPped process. Report it as such:

```bash
case "$(awk '/^State:/ {print $2}' "/proc/$pid/status")" in
  T|t) say_fail "phoenix-api is suspended (SIGSTOP); a frozen service is not a fixed one" ;;
esac
```

For an injector that must be gone, count processes in any state:

```bash
if pgrep -f '^stress-ng' >/dev/null; then
  say_fail "stress-ng is still running (or merely paused): $(pgrep -fc '^stress-ng') process(es)"
fi
```

## Match the program, not the string

An unanchored `pgrep -f wren-soak` also matches `tail -f .../wren-soak`
or an editor. Anchor on the interpreter and the path:

```bash
pgrep -f '^([^ ]*/)?(bash|sh|dash) /usr/local/lib/ledger/wren-soak$'
```

## Identity: nonce plus a fact the trainee cannot forge

The nonce in `/proc/<pid>/environ` is readable by the trainee and can be
replayed on a restart. Pair it with the start time relative to PID 1
(kernel ticks, field 22 of `/proc/<pid>/stat`, read past the bracketed
comm):

```bash
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK); init_start=$(start_ticks 1)
age=$(( ($(start_ticks "$pid") - init_start) / tck ))
[ "$age" -le 5 ] || say_fail "phoenix-api (pid $pid) was started ${age}s after the container came up, so it is a restart"
```

Size the window to what `setup.sh` needs before it can return (it starts
the service first, within a second of PID 1, and then waits for the
symptom), so a trainee can never be inside it.

## Ratios, not milliseconds

Latency thresholds in absolute milliseconds flake across hosts. Let the
service measure its own baseline in memory during its first samples and
report `ratio=` in every status line; setup requires the ratio above one
bound, check requires it under a lower one, with a wide gap between them.

## The status file is the dashboard, not the proof

A file the trainee's uid can write proves nothing on its own. Read it for
freshness and the verdict, but pair it with kernel accounting the trainee
cannot forge: for "the load is gone", snapshot `utime+stime` from every
`/proc/<pid>/stat` before and after a few seconds, attribute each pid to
the service's tree, the check's own tree, or "other", and fail when
"other" used more than a fraction of the window.

## Config files are judged by what they yield, not by regex

A line-anchored regex over `/etc/.../signer.env` misses `declare -x`, a
sourced second file, several settings on one line, or `eval` tricks that
look at how the file is being read. Source it the way the real runner
will: a copy of the runner script with its final `exec` swapped for
`/usr/bin/env`, run from a scratch directory under the runner's own name,
`env -i` with the supervisor's environment, `</dev/null`, under
`timeout 5`; then judge the printed environment. Keep a friendly
"only NAME=value lines belong here" message as well, but never as the
only test. Also check mode and ownership (a world-writable file sourced
as shell code is itself a finding) and reject symlinks out of the
service's directory.

## Preloaded libraries

`grep -qE '/(libfaketime|libfiu|fiu_[a-z_]*preload)\.so' /proc/$pid/maps`
is the test; the rule being disabled (`fiu-ctrl`, `FAKETIME=+0d`) does
not count while the library is mapped. bash builtins write through an
internal glibc path that libfiu cannot interpose; a service that must fail
hands its bytes to an external command (`cat`).

## Evidence must be kept

Plant a marker with the nonce in the first line of the log or the oldest
batch at setup, and require it at check time: a truncated, replaced or
deleted file is a FAIL with a sentence that says why the review needs it.

## Observe over a window, never until a lucky streak

A poll that exits on the first good sample passes an intermittent fault
by luck. Record the state, wait a fixed window (10 to 15 s), and judge
what happened during it; end the window early only on a failure.

## Protect every file the brief says to leave, not only the one built

A check that verifies the new artefact and the service state but not the
neighbouring files passes a fix that also deletes one of them. Record a
hash (or inode and mtime) of each protected file at setup and compare
all of them in `check.sh` (PR 86, `files/build-config-links`). A runaway
file the trainee may remove is graded by the consumer and the free
space, never by one path (PR 87, `files/guided-disk-triage`).

## A check that runs git in the trainee's repository

The trainee owns `.git/config`, the index and `refs/`, so every `git`
call the check makes can be steered. Export `GIT_CONFIG_GLOBAL=/dev/null`,
`GIT_CONFIG_NOSYSTEM=1` and `GIT_NO_REPLACE_OBJECTS=1`, and pass
`-c core.fsmonitor=false -c status.showUntrackedFiles=all` to `status`
(or read the local config and fail on `core.fsmonitor`, `core.hooksPath`,
`core.excludesFile`, `status.*` and a changed `pushurl`). Fail on
`refs/replace/*`, on `ls-files -v` flags `[a-zS]`, and run `status
--porcelain --ignored`. Grade history on the remote's bare repository by
parent hashes and author/date recorded at setup, never on the working
copy. After the check passes once, run it again with each of these set;
every one must FAIL (PR 110, `files/git-hotfix-release`).
