#!/usr/bin/env bash
# Grades linux/permissions/read-only-exports. Exit 0 pass, 1 fail.
# Never modifies the exports; prints one actionable FAIL line per problem.
# Rights are computed from the ACLs the way the kernel does (the check runs
# as the trainee's uid and cannot become another account). Files written
# later are judged on a scratch directory that carries the exports
# directory's default ACL, written to by the nightly writer itself.
set -uo pipefail

: "${SEV_NONCE:?SEV_NONCE must be set}"

EXPORTS=/var/lib/ledger/exports
SCRATCH=""
trap '[ -z "$SCRATCH" ] || rm -rf "$SCRATCH"' EXIT

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}

# --- identity of phoenix-reporter, which carries the baseline ---------------
start_ticks() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null; }
tck=$(getconf CLK_TCK)
init_start=$(start_ticks 1)

rep_pid=""
for p in $(pgrep -f '^([^ ]*/)?bash /usr/local/lib/ledger/phoenix-reporter$' || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -x "PHOENIX_REPORTER_INSTANCE=$SEV_NONCE" >/dev/null; then
    age=$(( ($(start_ticks "$p") - init_start) / tck ))
    if [ "$age" -le 10 ]; then
      rep_pid=$p
    else
      say_fail "phoenix-reporter (pid $p) was started ${age}s after the container came up, so it is a restart; leave it running"
    fi
  fi
done
if [ -z "$rep_pid" ]; then
  say_fail "the original phoenix-reporter is gone; this task is done with ACLs, not by restarting or replacing anything"
  exit 1
fi
case "$(awk '/^State:/ {print $2}' "/proc/$rep_pid/status" 2>/dev/null)" in
  T|t) say_fail "phoenix-reporter (pid $rep_pid) is suspended (SIGSTOP)" ;;
esac
env_val() { tr '\0' '\n' < "/proc/$rep_pid/environ" 2>/dev/null | sed -n "s/^$1=//p"; }
want_dir_inode=$(env_val LEDGER_EXPORTS_INODE)
want_files=$(env_val LEDGER_EXPORTS_FILES)

# --- effective rights, from getfacl -----------------------------------------
# eff <user> <path> prints the effective rights (e.g. "r--") of the user.
eff() {
  local user=$1 path=$2 uid groups line tag qual perm
  local ogroup="" mask="rwx" other="---" uperm="" gperm="" named_u="" have_named_u=0 have_g=0
  uid=$(id -u "$user")
  groups=" $(id -G "$user") "
  while IFS= read -r line; do
    case "$line" in \#*|"") continue ;; esac
    line=${line%%#*}
    tag=${line%%:*}; line=${line#*:}
    qual=${line%%:*}; perm=${line#*:}
    perm=${perm//[[:space:]]/}
    case "$tag:$qual" in
      user:)  uperm=$perm ;;
      group:) ogroup=$perm ;;
      mask:)  mask=$perm ;;
      other:) other=$perm ;;
      user:*) [ "$qual" = "$uid" ] && { named_u=$perm; have_named_u=1; } ;;
      group:*)
        case "$groups" in *" $qual "*) gperm="$gperm$perm"; have_g=1 ;; esac ;;
    esac
  done < <(getfacl -c -n -p "$path" 2>/dev/null)
  if [ "$(stat -c %u "$path")" = "$uid" ]; then echo "$uperm"; return; fi
  local grp_owner_in=0
  case "$groups" in *" $(stat -c %g "$path") "*) grp_owner_in=1 ;; esac
  if [ "$have_named_u" = 1 ]; then
    and_perm "$named_u" "$mask"; return
  fi
  if [ "$grp_owner_in" = 1 ] || [ "$have_g" = 1 ]; then
    local p="$gperm"
    [ "$grp_owner_in" = 1 ] && p="$p$ogroup"
    local r="-" w="-" x="-"
    case "$p" in *r*) r=r ;; esac
    case "$p" in *w*) w=w ;; esac
    case "$p" in *x*) x=x ;; esac
    and_perm "$r$w$x" "$mask"; return
  fi
  echo "$other"
}
and_perm() {
  local a=$1 b=$2 out="" i
  for i in 0 1 2; do
    if [ "${a:$i:1}" != "-" ] && [ "${b:$i:1}" != "-" ]; then out="$out${a:$i:1}"; else out="$out-"; fi
  done
  echo "$out"
}
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
other_bits() { getfacl -c -n -p "$1" 2>/dev/null | sed -n 's/^other::\(.*\)$/\1/p'; }

# --- the exports directory is the original --------------------------------
if [ -L "$EXPORTS" ] || [ ! -d "$EXPORTS" ]; then
  say_fail "$EXPORTS is missing or replaced by a link; the original directory has to stay"
  exit 1
fi
if [ "$(stat -c %i "$EXPORTS")" != "$want_dir_inode" ]; then
  say_fail "$EXPORTS is a different directory than the one phoenix-reporter writes to (inode changed); set the ACL on the original instead of replacing it"
fi
if [ "$(stat -c %U "$EXPORTS")" != "sev" ]; then
  say_fail "$EXPORTS no longer belongs to sev"
fi

# --- existing exports: still the same files, unchanged ----------------------
listed=""
for entry in $want_files; do
  name=${entry%%:*}; rest=${entry#*:}; ino=${rest%%:*}; sha=${rest#*:}
  f="$EXPORTS/$name"
  listed="$listed $name"
  if [ -L "$f" ] || [ ! -f "$f" ]; then
    say_fail "export $name is missing or replaced; every export has to stay"
    continue
  fi
  [ "$(stat -c %i "$f")" = "$ino" ] || say_fail "export $name is a different file than the original (inode changed); change its ACL in place, do not copy it"
  [ "$(sha256sum "$f" | awk '{print $1}')" = "$sha" ] || say_fail "export $name was modified; the exports must stay as the reporter wrote them"
  [ "$(stat -c %U "$f")" = "sev" ] || say_fail "export $name no longer belongs to sev"
done

# --- who may do what on the directory and on every export -------------------
check_object() {
  local path=$1 kind=$2 a i o own
  o=$(other_bits "$path")
  [ "$o" = "---" ] || say_fail "$path gives everyone (other) '$o'; the exports are for the auditor account only, so keep 'other' at --- and grant the auditor by name"
  a=$(eff auditor "$path")
  i=$(eff intern "$path")
  if [ "$kind" = dir ]; then
    if ! has "$a" r || ! has "$a" x; then
      say_fail "auditor cannot list and enter $path (effective '$a'); it needs r-x on the directory"
    fi
    has "$a" w && say_fail "auditor can write to $path (effective '$a'); that includes deleting exports, and it is meant to be read-only"
  else
    has "$a" r || say_fail "auditor cannot read $path (effective '$a')"
    has "$a" w && say_fail "auditor can modify $path (effective '$a'); it is meant to be read-only"
  fi
  [ "$i" = "---" ] || say_fail "intern, who has no business with the exports, gets '$i' on $path"
  if [ "$kind" = dir ]; then
    own=$(eff sev "$path")
    [ "$own" = "rwx" ] || say_fail "sev (phoenix-reporter's account) lost access to $path (effective '$own'); it needs rwx"
  else
    own=$(eff sev "$path")
    { has "$own" r && has "$own" w; } || say_fail "sev (phoenix-reporter's account) lost read/write on $path (effective '$own')"
  fi
}
check_object "$EXPORTS" dir
for f in "$EXPORTS"/*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  if [ -L "$f" ]; then say_fail "$f is a symbolic link; the exports directory holds regular files"; continue; fi
  [ -f "$f" ] && check_object "$f" file
done

# --- exports written later: a new file under the nightly writer -------------
SCRATCH=$(mktemp -d /var/lib/ledger/.probe.XXXXXX 2>/dev/null) || { say_fail "cannot create a scratch directory to test new exports"; exit 1; }
chmod "$(stat -c %a "$EXPORTS")" "$SCRATCH"
getfacl -d -p "$EXPORTS" 2>/dev/null | setfacl -d -M- "$SCRATCH" 2>/dev/null
if /usr/local/lib/ledger/wren-soak "$SCRATCH" probe-export.csv; then
  new="$SCRATCH/probe-export.csv"
  o=$(other_bits "$new")
  a=$(eff auditor "$new")
  i=$(eff intern "$new")
  has "$a" r || say_fail "an export written tomorrow night is not readable by auditor (effective '$a'): the ACL on $EXPORTS needs a default entry so new files inherit it"
  has "$a" w && say_fail "an export written tomorrow night is writable by auditor (effective '$a'); the default entry must be read-only too"
  [ "$o" = "---" ] || say_fail "an export written tomorrow night would give everyone (other) '$o'; keep 'other' closed in the default ACL"
  [ "$i" = "---" ] || say_fail "an export written tomorrow night would give intern '$i'"
else
  say_fail "the nightly writer could not create a file under the exports' default ACL"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: auditor reads every export, present and future, and cannot write or delete; everyone else is still shut out"
