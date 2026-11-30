#!/usr/bin/env bash
# Grades k8s/tls/stale-bundle. Exit 0 pass, 1 fail. One FAIL line per
# problem; never changes the cluster; stays inside 2 minutes. Host script:
# bash 3.2, kubectl, openssl.
#
# Rejects:
#   - the gateway or the archive edited, restarted or recreated (they serve
#     what the PKI team issued; a pod that reloaded a swapped Secret is not it)
#   - a bundle without both roots, or with anything that is not a root
#   - the reporter still mounting the bundle through subPath (works today,
#     breaks on the next rotation), or verifying nothing (--insecure)
#   - the reporter Deployment recreated instead of fixed
set -uo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${SEV_NONCE:?SEV_NONCE must be set}"
NS=ledger
k() { kubectl --request-timeout=20s "$@"; }

fail=0
say_fail() {
  echo "FAIL: $*"
  fail=1
}
# RFC3339 to epoch: BSD date (macOS) first, since GNU date has no -j and
# BSD date would take -d as its daylight-saving flag; then GNU date.
epoch() {
  date -j -u -f %Y-%m-%dT%H:%M:%SZ "$1" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null || echo 0
}
work=$(mktemp -d)
pf_pid=""
cleanup() {
  [ -n "$pf_pid" ] && kill "$pf_pid" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# 1. The gateway and the archive are the deployed objects (nonce), untouched
#    (generation 2), each with one pod that has not been replaced or
#    restarted since setup, so what they serve is what the PKI team issued.
for app in phoenix-gateway phoenix-archive; do
  line=$(k -n "$NS" get deploy "$app" -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}' 2>/dev/null)
  nonce=${line%%|*}; generation=${line#*|}
  if [ "$nonce" != "$SEV_NONCE" ]; then
    say_fail "Deployment $app is not the one that was deployed (recreated or missing); it was not to be touched"
    continue
  fi
  if [ "$generation" != "2" ]; then
    say_fail "Deployment $app was edited after it was deployed (generation ${generation:-unset}); it was not to be touched"
  fi
  rs_created=$(k -n "$NS" get rs -l "app=$app" -o jsonpath='{.items[0].metadata.creationTimestamp}' 2>/dev/null)
  pods=$(k -n "$NS" get pods -l "app=$app" -o jsonpath='{range .items[*]}{.metadata.name}|{.metadata.creationTimestamp}|{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null)
  n=$(printf '%s\n' "$pods" | grep -c '|')
  if [ "$n" != "1" ]; then
    say_fail "$app has $n pod(s); it was deployed with one and not to be touched"
    continue
  fi
  IFS='|' read -r _ created restarts <<EOP
$pods
EOP
  if [ "${restarts:-0}" != "0" ]; then
    say_fail "$app's container restarted ${restarts} time(s); it was not to be touched"
  fi
  if [ $(( $(epoch "$created") - $(epoch "$rs_created") )) -gt 180 ]; then
    say_fail "$app's pod is not the one setup rolled out (created $(( $(epoch "$created") - $(epoch "$rs_created") ))s after its ReplicaSet); it was not to be replaced"
  fi
done

# 2. The bundle: exactly two certificates, each a self-signed CA (a root),
#    and what each server actually sends verifies against it.
k -n "$NS" get configmap ledger-ca-bundle -o jsonpath='{.data.ca\.crt}' > "$work/bundle.pem" 2>/dev/null
count=$(grep -c 'BEGIN CERTIFICATE' "$work/bundle.pem" 2>/dev/null || echo 0)
if [ "$count" != "2" ]; then
  say_fail "ConfigMap ledger-ca-bundle holds $count certificate(s); it must hold the old and the new Ledger root, nothing else"
else
  awk '/BEGIN CERT/{n++} {print > ("'"$work"'/bundle." n ".pem")}' "$work/bundle.pem"
  for c in "$work"/bundle.?.pem; do
    subj=$(openssl x509 -in "$c" -noout -subject 2>/dev/null)
    issuer=$(openssl x509 -in "$c" -noout -issuer 2>/dev/null)
    if [ "${subj#subject=}" != "${issuer#issuer=}" ] || ! openssl x509 -in "$c" -noout -text 2>/dev/null | grep 'CA:TRUE' >/dev/null; then
      say_fail "the bundle holds a certificate that is not a root (${subj#subject=}); a trust store carries roots, not leaves or issuing CAs"
    fi
  done
fi
served() { # served <service>: writes what the server sends to $work/<service>.pem
  local svc=$1 port=""
  kubectl -n "$NS" port-forward "svc/$svc" :8443 </dev/null >"$work/pf.$svc" 2>&1 &
  pf_pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) -> 8443.*/\1/p' "$work/pf.$svc" | head -n 1)
    [ -n "$port" ] && break
    sleep 1
  done
  if [ -n "$port" ]; then
    echo | openssl s_client -connect "127.0.0.1:$port" -servername "$svc.$NS.svc.cluster.local" -showcerts 2>/dev/null \
      | awk '/BEGIN CERT/,/END CERT/' > "$work/$svc.pem"
  fi
  kill "$pf_pid" 2>/dev/null; wait "$pf_pid" 2>/dev/null; pf_pid=""
}
for svc in phoenix-gateway phoenix-archive; do
  served "$svc"
  if ! grep -q 'BEGIN CERTIFICATE' "$work/$svc.pem" 2>/dev/null; then
    say_fail "$svc sends no certificate (is it serving?)"
    continue
  fi
  awk '/BEGIN CERT/{n++} n==1' "$work/$svc.pem" > "$work/$svc.leaf.pem"
  awk '/BEGIN CERT/{n++} n>=2' "$work/$svc.pem" > "$work/$svc.rest.pem"
  if [ "$count" = "2" ] && ! openssl verify -CAfile "$work/bundle.pem" -untrusted "$work/$svc.rest.pem" "$work/$svc.leaf.pem" >/dev/null 2>&1; then
    say_fail "what $svc sends does not verify against the bundle; $( [ "$svc" = phoenix-archive ] && echo 'the old root has to stay until Friday' || echo 'the new root has to be trusted')"
  fi
done

# 3. The reporter: the same Deployment, fixed so that bundle updates reach
#    it: the bundle ConfigMap mounted as a directory (no subPath), the pod's
#    file equal to the ConfigMap, and the pull still verifying.
nonce=$(k -n "$NS" get deploy phoenix-reporter -o jsonpath='{.metadata.annotations.ledger\.internal/instance}' 2>/dev/null)
if [ "$nonce" != "$SEV_NONCE" ]; then
  say_fail "Deployment phoenix-reporter is not the one that was deployed (recreated or missing); fix it, do not replace it"
else
  spec=$(k -n "$NS" get deploy phoenix-reporter -o json 2>/dev/null)
  if ! printf '%s' "$spec" | grep '"name": "ledger-ca-bundle"' >/dev/null; then
    say_fail "phoenix-reporter no longer mounts ConfigMap ledger-ca-bundle; the bundle is what it must trust"
  fi
  if printf '%s' "$spec" | grep '"subPath"' >/dev/null; then
    say_fail "phoenix-reporter mounts the bundle through subPath, which is copied once and never updated; the next rotation would page you again"
  fi
  if printf '%s' "$spec" | grep -E -- '--insecure|"-k"| -k |--cacert /dev/null' >/dev/null; then
    say_fail "phoenix-reporter was told to stop verifying; it must keep verifying against the bundle"
  fi
  pod=$(k -n "$NS" get pods -l app=phoenix-reporter --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -z "$pod" ]; then
    say_fail "no running phoenix-reporter pod"
  else
    k -n "$NS" exec "$pod" -- cat /etc/ledger-ca/ca.crt > "$work/inpod.pem" 2>/dev/null
    if ! cmp -s "$work/inpod.pem" "$work/bundle.pem"; then
      say_fail "the bundle inside the reporter's pod differs from ConfigMap ledger-ca-bundle; updates are not reaching it"
    fi
  fi
fi

# 4. The symptom is gone: both pulls ok in the reporter's recent log.
ok=0
for _ in $(seq 1 8); do
  recent=$(k -n "$NS" logs deploy/phoenix-reporter --tail=4 2>/dev/null || true)
  if printf '%s\n' "$recent" | grep 'phoenix-gateway ok' >/dev/null && printf '%s\n' "$recent" | grep 'phoenix-archive ok' >/dev/null \
     && ! printf '%s\n' "$recent" | grep 'FAIL' >/dev/null; then
    ok=1
    break
  fi
  sleep 3
done
if [ "$ok" -ne 1 ]; then
  say_fail "the reporter still fails a pull: $(printf '%s\n' "$recent" | grep FAIL | tail -n 1)"
fi

if [ "$fail" -ne 0 ]; then
  exit 1
fi
echo "PASS: the reporter trusts both roots, picks up bundle updates, and verifies the gateway and the archive"
