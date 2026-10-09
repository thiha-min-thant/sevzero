#!/usr/bin/env bash
# scaffold.sh <topic> <name> <service> ["Title"]
# Creates scenarios/linux/<topic>/<name>/ from the templates in ../assets with
# the placeholders filled in, and prints the files to finish. Refuses to
# overwrite an existing scenario.
set -euo pipefail

usage() { echo "usage: $0 <topic> <name> <service-name> [\"Title\"]" >&2; exit 2; }
[ $# -ge 3 ] || usage
topic=$1 name=$2 svc=$3 title=${4:-"TODO title (3-80 characters)"}
for v in "$topic" "$name" "$svc"; do
  printf '%s' "$v" | grep -qE '^[a-z0-9]+(-[a-z0-9]+)*$' || { echo "'$v' must be lowercase letters, digits and dashes" >&2; exit 2; }
done

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
[ -f "$root/spec/scenario-format.md" ] || { echo "run this inside the sevzero repository" >&2; exit 2; }
dir="$root/scenarios/linux/$topic/$name"
[ ! -e "$dir" ] || { echo "$dir already exists" >&2; exit 1; }
id="linux/$topic/$name"
svc_env=$(printf '%s' "$svc" | tr 'a-z-' 'A-Z_')_INSTANCE

mkdir -p "$dir"
fill() {
  sed -e "s|__ID__|$id|g" -e "s|__TOPIC__|$topic|g" -e "s|__NAME__|$name|g" \
      -e "s|__SVC__|$svc|g" -e "s|__SVC_ENV__|$svc_env|g" -e "s|__TITLE__|$title|g" "$here/../assets/$1" > "$dir/$2"
}
fill scenario.yaml scenario.yaml
fill Dockerfile Dockerfile
fill service "$svc"
fill setup.sh setup.sh
fill check.sh check.sh
fill solution.sh solution.sh
chmod 0755 "$dir/$svc" "$dir/setup.sh" "$dir/check.sh" "$dir/solution.sh"

echo "created $dir"
echo "finish the TODOs in:"
(cd "$dir" && grep -ln 'TODO' -- * | sed 's/^/  /')
echo "then: make lint && bin/sev validate $id"
