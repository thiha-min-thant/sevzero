#!/usr/bin/env bash
# scaffold.sh <topic> <name> <app> <namespace> ["Title"] [--chaos-mesh] [--ctf] [--task]
# Creates scenarios/k8s/<topic>/<name>/ from the templates in ../assets with
# the placeholders filled in: cluster.yaml copied from an existing scenario
# (so the node image stays pinned by digest), manifests/, and the three
# scripts. --chaos-mesh also copies the vendored Chaos Mesh install from an
# existing chaos scenario into manifests/chaos-mesh/. --ctf uses the
# capture-the-flag templates (type: ctf, a flag derived from the nonce,
# SEV_FLAG graded by check.sh). --task marks the scenario as a build task
# (type: task) and leaves the fix templates to be rewritten around a healthy
# starting state. Refuses to overwrite.
set -euo pipefail

usage() { echo "usage: $0 <topic> <name> <app> <namespace> [\"Title\"] [--chaos-mesh] [--ctf] [--task]" >&2; exit 2; }
[ $# -ge 4 ] || usage
topic=$1 name=$2 app=$3 ns=$4; shift 4
title="TODO title (3-80 characters)"; chaos=0; ctf=0; task=0
for arg in "$@"; do
  case "$arg" in
    --chaos-mesh) chaos=1 ;;
    --ctf) ctf=1 ;;
    --task) task=1 ;;
    *) title=$arg ;;
  esac
done
[ "$ctf" -eq 0 ] || [ "$task" -eq 0 ] || { echo "--ctf and --task exclude each other" >&2; exit 2; }
for v in "$topic" "$name" "$app" "$ns"; do
  printf '%s' "$v" | grep -E '^[a-z0-9]+(-[a-z0-9]+)*$' >/dev/null || { echo "'$v' must be lowercase letters, digits and dashes" >&2; exit 2; }
done

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
[ -f "$root/spec/scenario-format.md" ] || { echo "run this inside the sevzero repository" >&2; exit 2; }
dir="$root/scenarios/k8s/$topic/$name"
[ ! -e "$dir" ] || { echo "$dir already exists" >&2; exit 1; }
id="k8s/$topic/$name"

cluster_src=$(find "$root/scenarios/k8s" -name cluster.yaml | sort | head -n 1)
[ -n "$cluster_src" ] || { echo "no existing k8s scenario to copy cluster.yaml from" >&2; exit 1; }

mkdir -p "$dir/manifests"
fill() {
  sed -e "s|__ID__|$id|g" -e "s|__TOPIC__|$topic|g" -e "s|__NAME__|$name|g" \
      -e "s|__APP__|$app|g" -e "s|__NS__|$ns|g" -e "s|__TITLE__|$title|g" "$here/../assets/$1" > "$dir/$2"
}
fill scenario.yaml scenario.yaml
fill 00-namespace.yaml manifests/00-namespace.yaml
fill 10-app.yaml "manifests/10-$app.yaml"
fill 20-client.yaml "manifests/20-$app-client.yaml"
if [ "$ctf" -eq 1 ]; then
  sed -i.bak 's/^type: fix$/type: ctf/' "$dir/scenario.yaml" && rm -f "$dir/scenario.yaml.bak"
  fill setup-ctf.sh setup.sh
  fill check-ctf.sh check.sh
  fill solution-ctf.sh solution.sh
else
  fill setup.sh setup.sh
  fill check.sh check.sh
  fill solution.sh solution.sh
fi
if [ "$task" -eq 1 ]; then
  sed -i.bak -e 's/^type: fix$/type: task/' -e 's/^time_limit: 20m$/time_limit: 12m/' "$dir/scenario.yaml" && rm -f "$dir/scenario.yaml.bak"
  echo "type: task: rewrite the brief as a result to build, make setup.sh wait for the"
  echo "  healthy starting state, and grade behaviour (spec/scenario-format.md, 'Tasks')."
fi
sed -e "1,2s|^# .*|# Single-node kind cluster for $id.|" "$cluster_src" > "$dir/cluster.yaml"
chmod 0755 "$dir/setup.sh" "$dir/check.sh" "$dir/solution.sh"

if [ "$chaos" -eq 1 ]; then
  vendor=$(find "$root/scenarios/k8s" -type d -path '*/manifests/chaos-mesh' | sort | head -n 1)
  [ -n "$vendor" ] || { echo "no vendored Chaos Mesh tree found to copy" >&2; exit 1; }
  cp -r "$vendor" "$dir/manifests/chaos-mesh"
  echo "copied the vendored Chaos Mesh install from $vendor"
  echo "setup.sh must install it in the documented order before any chaos object:"
  echo "  see docs/chaos-engineering.md, 'The vendored chaos tree is applied in order', and"
  echo "  $(dirname "$vendor")/../setup.sh for a working sequence."
fi

echo "created $dir"
echo "finish the TODOs in:"
(cd "$dir" && grep -rln --exclude-dir=chaos-mesh 'TODO' -- * | sed 's/^/  /')
echo "then: make lint && bin/sev validate $id"
