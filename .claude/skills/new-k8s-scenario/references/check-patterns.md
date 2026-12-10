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
- **"The caller must not miss a call."** The caller's log is the record,
  and the check reads all of it (`workloads/rolling-without-a-dip`,
  `workloads/blue-to-green`): one `unreachable` since the scenario started
  fails the session, with the times of the first and the last, and the
  FAIL line says to start again. A window of recent lines would let the
  trainee wait a failure out. Three things make the record hold:
  - it starts clean. The caller is quiet until its first answer (its
    first call can go out before the cluster's DNS or the Service's rules
    are in place); `setup.sh` rolls the server out first, applies the
    caller after it and dies, printing the lines, if one failure is there;
  - it stays the caller's. `setup.sh` puts a hash of the caller pod's UID
    with the nonce on the namespace, and `caller_pod` in the check accepts
    only that pod, not being deleted, with no restart: a replaced pod
    starts a new, clean log;
  - a correct change adds nothing to it. The server carries
    `lifecycle.preStop.sleep`, or a pod that is being replaced refuses a
    call the Service still sent it.
  The record is read last in the check, after every wait, and also when
  something else has failed: a missed call cannot be put right, so the
  trainee hears of it at once.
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

## More than one node

`cluster.yaml` may list workers after the control plane, each with the
same pinned image (`workloads/agent-on-every-node`). What follows from it:

- kind waits for the control plane only: `setup.sh` starts with
  `kubectl wait --for=condition=Ready nodes --all`.
- The control plane keeps its `NoSchedule` taint when it is not alone. A
  witness that must not move (the caller in
  `scheduling/drain-for-maintenance`) is pinned there with a nodeSelector
  and a toleration.
- A node is named by the brief by what kind guarantees ("the worker whose
  name ends in -worker2"), and by the check through a hash of its name
  with the nonce that setup left on the namespace: a label or a taint the
  trainee can move does not then move the answer
  (`scheduling/nowhere-to-run`).
- A check reads the one taint or label it means. The node controller adds
  taints of its own to a node in trouble, so a hash over all of a node's
  taints fails on a busy laptop.
- A DaemonSet's generation moves with its spec only (a Deployment's also
  moves with its annotations): untouched is nonce and generation 1, and
  `setup.sh` asserts that after tagging (`networking/stay-on-the-node`).
- Where a pod has to land on a certain node to make the task real, setup
  steers it with a preference and dies with the pod list if the scheduler
  decided otherwise; it does not pin, or the pod could not move later.

## Asking the API server instead of trusting a field

For an admission policy the verdict is what the API server would do:
`kubectl run ... --dry-run=server` (and `kubectl create --dry-run=server
-f -` for a Pod with an init container) goes through admission and stores
nothing, so the check stays read-only (`supply-chain/only-known-registries`).
Probe both sides, what must be refused and what must still be admitted,
and a namespace the policy must not reach; wait for the first refusal,
because a new policy takes a few seconds to come into force; and require
that the refusal names the policy, or something else did the refusing.

## The node's disk, and etcd, with kubectl only

`storage/volume-by-hand` seeds a directory on the node from a pod that
names its node and mounts `/var/lib` by hostPath (as root, in
`kube-system`, gone when setup returns). The proof that a volume really
is that directory is a line derived from the nonce that the workload can
only show if it reads it. `control-plane/snapshot-of-etcd` runs etcd's own
tools in the etcd Pod with `kubectl exec`: the image has no shell, so one
binary per call; `etcdutl snapshot status -w json` is read-only and gives
the revision, which is compared with the `resourceVersion` of an object
written by setup (a resourceVersion is etcd's revision at that write).

## Pipelines: a reader that exits early fails a pipeline that matched

Every script runs under `pipefail`. `grep -q` exits at its first match;
if the writer is still writing (`kubectl logs` sends a line at a time), it
is ended by SIGPIPE, the pipeline's status is the writer's 141, and

```bash
if ! k -n "$NS" logs deploy/phoenix-web --tail=5 | grep -q ' ok$'; then say_fail ...
```

fails a healthy caller once in a while: the more lines match, the sooner
grep leaves. It is the likely cause of `rbac/wrong-target` failing once
in CI on a caller that was being answered. Let grep read to the end:

```bash
if ! k -n "$NS" logs deploy/phoenix-web --tail=5 2>/dev/null | grep ' ok$' >/dev/null; then
```

`make lint` refuses `| grep -q`. The same goes for `head -n 1` after a
command that is still writing; after a variable or `sort` it is safe, and
under `set -e` the assignment ends in `|| true`.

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

## A nonce on one object is readable from the next

If the nonce sits in an annotation of an object the trainee may read and
the check accepts a nonce on a recreated object, `kubectl get -o yaml`
and `kubectl annotate` forge it. Store a hash of the original UID beside
the nonce at setup and require both on the object that must have been
edited rather than replaced (PR 87, `networking/guided-service-triage`).
