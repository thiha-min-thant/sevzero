# check.sh patterns that have survived review (k8s)

## Read several fields in one call and split them

```bash
line=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.metadata.annotations.ledger\.internal/instance}{"|"}{.metadata.generation}{"|"}{.spec.replicas}{"|"}{.spec.template.spec.containers[*].image}' 2>/dev/null)
IFS='|' read -r nonce generation replicas image <<EOT
$line
EOT
```

`metadata.generation` of a Deployment increments on spec and annotation
changes, so after setup's single annotate it is 2; any edit afterwards
is visible without diffing the whole object.

## Pods: exactly the deployed ones

A replayed nonce annotation on a hand-made pod must not count. Require
the expected number of Running pods, each owned by a ReplicaSet of the
Deployment:

```bash
k -n "$NS" get pods -l app=phoenix-api -o jsonpath='{range .items[*]}{.metadata.name}|{.status.phase}|{.metadata.ownerReferences[?(@.controller==true)].kind}/{.metadata.ownerReferences[?(@.controller==true)].name}{"\n"}{end}'
```

## Stability over a window

For "pods stay up", snapshot sorted UIDs, wait 45 s, compare, and
require every pod older than the window. Keep the whole check near 90 s.

## The platform's namespace was not deleted and recreated

`status.phase == Active` is satisfied by a fresh `kubectl create ns`.
Pair it with `metadata.creationTimestamp` not later than the
application Deployment's (setup creates namespaces first; RFC 3339 UTC
strings compare as text, equality allowed) and with a label the
manifest sets.

## Chaos objects: none selecting the namespace, in any state

Iterate over every chaos kind (`networkchaos,podchaos,stresschaos,
timechaos,schedule`) in all namespaces, print name, namespace,
`.spec.selector.namespaces`, the pause annotation and
`metadata.deletionTimestamp`, and fail on any that selects the
application namespace: paused is still present, Terminating with a
finalizer means Chaos Mesh is not healthy enough to remove it. For
NetworkChaos also read `podnetworkchaos` in the target namespace: a
leftover `tcs` entry is the injection still in the pod.

## Chaos Mesh health (uninstalling is rejected)

```bash
k -n chaos-mesh get deploy chaos-controller-manager -o jsonpath='{.status.availableReplicas}'
k -n chaos-mesh get daemonset chaos-daemon -o jsonpath='{.status.numberReady}'
k get crd networkchaos.chaos-mesh.org -o name
```

## RBAC: can and cannot

```bash
can_i() { local out; out=$(kubectl auth can-i "$@" --as="$AS" 2>/dev/null) || true; echo "${out:-no}"; }
[ "$(can_i delete pods -n gameday)" = yes ] || say_fail "..."
[ "$(can_i delete pods -n ledger)" = no ]  || say_fail "..."
```

and the go-template loop from `scenarios/k8s/rbac/forbidden-settings/check.sh`
to prove no ClusterRoleBinding names the ServiceAccount.

## chaoskube keeps working

A tool silenced is not a tool scoped: within the last 60 s its log
(`kubectl logs --since=60s`) must show `terminating pod` with
`namespace=gameday` and no `forbidden`; `--no-dry-run` must be in its
args.

## Validate a Chaos Mesh custom resource offline

```bash
python3 - manifests/chaos-mesh/00-crd.yaml manifests/30-experiment.yaml <<'EOF2'
import sys, yaml, jsonschema
crds = {}
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get('kind') == 'CustomResourceDefinition':
        for v in d['spec']['versions']:
            crds[(d['spec']['group'] + '/' + v['name'], d['spec']['names']['kind'])] = v['schema']['openAPIV3Schema']
for d in yaml.safe_load_all(open(sys.argv[2])):
    errs = list(jsonschema.Draft7Validator(crds[(d['apiVersion'], d['kind'])]).iter_errors(d))
    print(d['kind'], d['metadata']['name'], 'OK' if not errs else [e.message for e in errs])
EOF2
```

(`pip install pyyaml jsonschema` once.)

## Build tasks: grade what it does, then what it is

A `task` check has nothing broken to see repaired, so it needs its own
proof that the built thing works.

- **What had to stay, compared with the manifest.** The trainee edits the
  Deployment, so its generation says nothing. Read the field that must not
  change from the manifest itself, with a client-side dry run, and compare:

  ```bash
  from_manifest() { kubectl create --dry-run=client -f "$1" -o jsonpath="$2" 2>/dev/null; }
  live=$(k -n "$NS" get deploy phoenix-api -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].command[2]}')
  reference=$(from_manifest manifests/10-phoenix-api.yaml '{.spec.template.spec.containers[0].command[2]}')
  ```

  Keep such a manifest to one document; `check.sh` must `cd
  "$SEV_SCENARIO_DIR"` first.
- **The container as the kernel sees it.** A securityContext is graded
  from inside: `id -u`, and from `/proc/1/status` the lines `CapEff` and
  `CapBnd` (all zeros once every capability is dropped; a non-root user
  alone empties `CapEff` and leaves `CapBnd` full), `NoNewPrivs` (1 with
  `allowPrivilegeEscalation: false`) and `Seccomp` (2 with a filter); the
  mount options of `/` in `/proc/mounts` for a read-only root. Reading
  `/proc` changes nothing; never probe by writing a file.
- **What admission accepts.** `kubectl run ... --dry-run=server` and
  `kubectl apply --dry-run=server -f probes/<pod>.yaml` ask the API server
  without storing anything. Pod Security only judges pods as they are
  created; to have the running pods judged, dry-run the namespace's
  `pod-security.kubernetes.io/enforce-version` label to another version
  (`v1.25`, or `latest` if that is what is set): a changed policy makes
  the API server list the violators in a warning. The same label value
  again is a no-op and lists nothing.
- **A sub-object as JSON.** `-o jsonpath` prints a map with its keys
  sorted, so `"name":"logs","readOnly":true` or `"drop":["ALL"]` can be
  matched with `case` on the printed `volumeMounts` or `securityContext`
  of one container.
- **Things that take time.** A CronJob's first run starts at the next
  full minute. The check says so in its FAIL line; `solution.sh` waits
  for a Job with `.status.succeeded` inside its three minutes. Count only
  Jobs whose owner is the CronJob.
- **A replaced pod lingers.** PID 1 ignores SIGTERM unless it handles it,
  so a shell loop without `trap 'exit 0' TERM` keeps its old pod
  Terminating for thirty seconds after a rollout, and the old pod still
  counts wherever the check looks at "the pods of the namespace".
- **The pod that runs now.** `kubectl logs deploy/NAME` and `kubectl exec
  deploy/NAME` pick one pod, and prefer the one that has been ready
  longest: right after a rollout that is the pod being removed. A check
  that reads a log once, or looks inside a container, takes the pod
  without a `deletionTimestamp` (`live_pod` in
  `storage/claim-for-the-journal` and `security/runs-as-root`); a check
  that waits for a line may loop instead.
- **"The caller must not miss a call."** The check counts `unreachable`
  in the caller's last 150 lines (`workloads/rolling-without-a-dip`,
  `workloads/blue-to-green`). That only holds if the log is clean to begin
  with: `setup.sh` rolls the server out first, applies the caller after
  it and dies if the caller has logged one failure. The server carries
  `lifecycle.preStop.sleep`, or a pod that is being replaced refuses a
  call the Service still sent it and a correct update fails the check.
  The FAIL line says how long an old failure stays in the window.
- **A Service the trainee edits.** A Service has no generation. Its
  identity is the nonce plus a creation time that is not later than that
  of an untouched object which setup created after it; RFC 3339 times in
  UTC compare as strings.
- **One mount among several.** `mount_at "$json" /path` splits the printed
  `volumeMounts` on `{` and greps the one entry, so that `readOnly` or
  `name` is read from that mount and not from a neighbour.
- **A restart as proof.** For probes, the proof is a pod with one restart
  whose previous run (`kubectl logs --previous`) had reached the failure
  the probe is for (`probes/restart-when-stuck`); a probe that kills a
  healthy or a loading container leaves a previous run without it.
  Whether the restarted container is ready again is read from the pod's
  own `containerStatuses`, in a loop: the Deployment's status follows the
  pod's a moment later, so just after a restart `kubectl rollout status`
  can still report a rollout that is complete.
- **A name that did not exist.** CoreDNS caches a negative answer for up to
  thirty seconds. A caller that was failing on a missing Service keeps
  failing that long after the Service is created; the FAIL line says so
  and `solution.sh` waits for it (`networking/service-for-the-api`).

## Gateway API: status says what the controller decided, the caller says whether it works

```bash
gateway_is() { k -n "$2" get gateway "$1" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}"; }
route_is()   { k -n "$2" get httproute "$1" -o jsonpath="{.status.parents[*].conditions[?(@.type==\"$3\")].status}"; }
[ "$(gateway_is phoenix-edge ledger Programmed)" = True ] || say_fail "..."
[ "$(route_is phoenix-api ledger Accepted)" = True ]      || say_fail "..."   # NotAllowedByListeners, NoMatchingListenerHostname
[ "$(route_is phoenix-api ledger ResolvedRefs)" = True ]  || say_fail "..."   # RefNotPermitted, BackendNotFound
```

- A Gateway or route that is not the trainee's to edit: nonce annotation
  and `metadata.generation` 1. Annotating a custom resource does not move
  its generation, so setup's mark leaves it at 1.
- Count the Gateways (`kubectl get gateway -A`) when the task is to use
  the existing one: a second Gateway of the trainee's own is the shortcut.
- Print rules and listeners as one line each and match with `case`:
  `{range .spec.listeners[*]}{.name}|{.port}|{.protocol}|{.hostname}|{.tls.mode}|{.tls.certificateRefs[*].name}{"\n"}{end}`.
  Weights are a proportion: accept 9 and 1 where 90 and 10 was meant.
- ReferenceGrants: read every grant in the namespace; a `to` entry
  without a name opens every object of that kind there.
- The controller is collateral: Deployment `nginx-gateway` available and
  GatewayClass `nginx` present.

## The control plane's own pods

- **What a static pod runs with** is in its mirror pod:
  `kubectl -n kube-system get pod kube-scheduler-<node> -o
  jsonpath='{.spec.containers[0].command}'`. A check that wants the
  manifest back as it was compares a hash of that, made with the nonce
  before the fault went in, with a hash of what runs now
  (`control-plane/pending-forever`).
- **Ready comes late.** A control plane component works a second after it
  starts and is reported ready when its startup probe has passed, some ten
  seconds later. A check waits for it in a loop; `CrashLoopBackOff` ends
  the wait at once.
- **One of them.** `kubectl get pods -A -l component=kube-scheduler` must
  list the static pod and nothing else, and the leader lease
  (`kubectl -n kube-system get lease kube-scheduler`) must be held by
  `<node>_...`: a second scheduler in a Deployment holds it under its pod's
  name.
- **Reaching the node** from `setup.sh` and `solution.sh`: a pod with
  `nodeName` set (it needs no scheduler), root, and the directory mounted
  by hostPath. Write the new file next to a watched directory and `mv` it
  in, so the kubelet never reads half a file; `cp -p` first keeps the mode.

## Host scripts on macOS: BSD tools are not GNU tools

k8s scripts run on the host, so a check that passes on the Ubuntu CI
runner can still be wrong on a Mac, where awk, date and sed are BSD. Three
traps that cost an hour each, with the portable form:

- **awk redirection targets must be parenthesised.** BSD awk rejects
  `print > "dir/part." n ".pem"` with a syntax error; both awks take
  `print > ("dir/part." n ".pem")`.
- **BSD `date -d` is not a parser.** It is the daylight-saving flag, and
  `date -u -d "2026-10-09T17:51:09Z" +%s` prints the current time instead
  of failing, so a GNU-first fallback silently compares two "now"s. Try
  the BSD form first, since GNU date has no `-j` and fails cleanly:
  `date -j -u -f %Y-%m-%dT%H:%M:%SZ "$ts" +%s 2>/dev/null || date -u -d "$ts" +%s`.
  Prefer comparing RFC 3339 strings as text when only order matters.
- **curl's verification errors span several lines.** A client that logs
  `$err` after `curl -sS ... 2>&1` writes three lines for a certificate
  problem; `--tail=N` then misses the line you grep for. Log
  `$(printf '%s\n' "$err" | head -n 1)`.

Run the check once from a Mac before calling it done, not only through
`sev validate` on Linux; `check-after` passing proves the Linux half.
