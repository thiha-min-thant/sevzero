# sevzero

A local-first chaos engineering lab for Linux and Kubernetes. Real chaos
tools (stress-ng, toxiproxy, libfaketime, libfiu, Chaos Mesh, chaoskube)
break a deliberately isolated environment; you get a shell, a clock, and a
grader that only accepts fixes you could defend in a code review. A few
scenarios are capture-the-flag: the grader wants the flag your investigation
turns up, and still checks that you left intact what had to stay. The same
scenarios double as practice for SRE, platform and DevOps interviews and for
hands-on exams.

```
$ sev start runaway-logger
The log that would not stop  (linux/process/runaway-logger)
Level: intermediate   Time limit: 20m   Type: fix
...
sev@runaway-logger:~$ lsof /var/log/wren/agent.log
sev@runaway-logger:~$ ps -ef --forest
sev@runaway-logger:~$ kill 3020 3061
sev@runaway-logger:~$ exit

$ sev check
PASS: the agent is gone, the log is intact and no longer growing
PASSED  elapsed 4m12s of 20m, hints used 0.

$ sev start gone-but-not-forgotten
Gone but not forgotten  (linux/process/gone-but-not-forgotten)
Level: intermediate   Time limit: 20m   Type: ctf
...
sev@gone-but-not-forgotten:~$ ls -l /proc/171/fd | grep deleted
sev@gone-but-not-forgotten:~$ head -n1 /proc/171/fd/7
sev@gone-but-not-forgotten:~$ exit

$ sev check --flag 'sev{9c4b1e7d2a0f5386}'
PASS: resume token recovered from the open descriptor; the run is untouched
PASSED  elapsed 6m40s of 20m, hints used 1.
```

Linux scenarios run in a hardened container. Kubernetes scenarios run in a
throwaway [kind](https://kind.sigs.k8s.io/) cluster with its own kubeconfig.
Everything is local; nothing phones home.

## Scenarios

One hundred and twenty scenarios across twenty-five topics, each an original incident or
task with a check that only accepts work a reviewer would sign off on. Scenarios
are filed by failure domain, never by tool; wherever the fault is something
a chaos tool injects (latency, lost packets, killed pods, CPU and memory
pressure, clock skew, failing writes) the scenario uses the real tool:
stress-ng, toxiproxy, libfaketime, libfiu, Chaos Mesh or chaoskube. The
remaining scenarios are configuration mistakes, which no injector produces.
The design is in [docs/chaos-engineering.md](docs/chaos-engineering.md).

Five scenarios are capture-the-flag (`ctf`). The flag sits where an
investigation leads (a deleted file a process still holds open, a loopback
listener nobody wrote down, a value a container snapshotted before it was
rotated, a receipt inside a shellless pod's volume, a certificate a server
still presents and no file holds), differs in every session, and is submitted
with `sev check --flag`; the check still grades what the brief said to leave
alone. The contract is in
[spec/scenario-format.md](spec/scenario-format.md#types).

Sixty-six scenarios are build tasks (`task`). Nothing is broken: the brief
asks for something to be created or changed (a canary, a blue/green
switch, a rolling update strategy, a Job, a CronJob, an init container, a
sidecar, a DaemonSet, a node drained for maintenance, a spread over
zones, a node affinity rule, a priority class, probes, a Service, a
NodePort, internal and external traffic policies, kube-proxy migrated to
nftables, cross-cluster service discovery with MCS, a StorageClass, a
PersistentVolume made by hand, a PersistentVolumeClaim, a live PVC expanded via CSI, a custom resource,
an operator installed from its manifests, a Secret as a value
and as a file, a ServiceAccount with its rights, a hardened pod, a seccomp
profile from the node, a Pod
Security policy, an admission policy for image registries, a
NetworkPolicy, multi-interface pods with Multus, a Gateway with its routes, a weighted
split, an HTTPS listener, backend TLS verification, path and method matches
with filters, a redirect, header and query matches with traffic mirroring,
an Ingress migrated to Gateway API, LLM inference pools with rate limiting,
an etcd
snapshot, HTTP-aware, FQDN-aware, cluster-wide deny, admin/baseline policy tiers and PodCIDR policies,
egress gateways, LoadBalancer IP pools with L2 announcements, WireGuard pod
and node encryption, SPIRE mutual authentication, Hubble HTTP flow visibility, flow export and
Prometheus metrics, end-to-end OpenTelemetry tracing through the edge,
an Ingress with TLS, node metadata egress protection, a sandboxed RuntimeClass,
etcd Secret encryption at rest, kube-apiserver audit logging,
artifact signature verification with an SPDX SBOM,
a Kustomize production overlay, a Helm chart release,
manifests moved off removed API versions),
the way the hands-on exams mostly do, and the check grades the result by
how it behaves: what the callers experience, what the kernel reports
inside the container, what the API server admits. What the brief says to
leave alone still has to be left alone.

The thirteen `k8s/gateway` scenarios and
`k8s/observability/trace-through-the-edge` run on a Gateway API controller that
their setup installs from a shared, vendored add-on: Gateway API v1.7.0
with NGINX Gateway Fabric v2.9.1 as GatewayClass `nginx`
([scenarios/k8s/_addons/gateway-api](scenarios/k8s/_addons/gateway-api/README.md)).
Thirteen scenarios, `k8s/observability/export-hubble-flows`,
`k8s/observability/http-flows`, `k8s/observability/hubble-metrics`,
`k8s/observability/one-of-five`, `k8s/networking/clusterwide-policy-tier`,
`k8s/networking/egress-by-domain`, `k8s/networking/egress-gateway`,
`k8s/networking/expose-with-ip-pool`, `k8s/networking/get-hostname-only`,
`k8s/networking/pod-cidr-split`, `k8s/networking/spire-mutual-auth`,
`k8s/networking/wireguard-between-nodes` and
`k8s/security/block-node-metadata`,
run on Cilium 1.20 instead of kind's
own CNI, with Hubble for the flows
([scenarios/k8s/_addons/cilium](scenarios/k8s/_addons/cilium/README.md));
they pull about 400 MiB of images the first time and take about two
minutes to start. Two scenarios, `k8s/observability/top-memory-consumer`
and `k8s/resources/hpa-not-scaling`, install Metrics Server v0.9.1 from a
shared, vendored add-on
([scenarios/k8s/_addons/metrics-server](scenarios/k8s/_addons/metrics-server/README.md))
so live CPU and memory metrics are served via `v1beta1.metrics.k8s.io`.

| Scenario | Type | Level | Time | The incident |
|---|---|---|---|---|
| `k8s/config/key-as-a-file` | task | intermediate | 12m | A signer has no key. Mount one key of a Secret as a file, alone in its directory and closed to others, with nothing of the Secret in the environment. Graded on what the container sees. |
| `k8s/config/missing-key` | fix | beginner | 15m | A container never starts because the Deployment asks the ConfigMap for a key that is not there. |
| `k8s/config/password-in-the-spec` | task | beginner | 10m | The database password sits in clear text in a Deployment's pod template. Move the same value into a Secret and have the container read it from there; it must not stay in the template or land in a ConfigMap. |
| `k8s/config/stale-environment` | ctf | intermediate | 20m | The platform team rotated a token in the ConfigMap; last night's batches went out under the previous value, which now exists only in the environment of the pod that is still running. Recover it without restarting or replacing the pod. |
| `k8s/control-plane/pending-forever` | fix | intermediate | 20m | A release stays Pending with no events at all: the scheduler's static pod exits at start, on a flag that names a file that is not there. Repaired on the node, in its manifest; a second scheduler or pods placed by hand do not pass. |
| `k8s/control-plane/restore-etcd-snapshot` | fix | advanced | 20m | `Secret/ledger-vault-key` was deleted while `wren-verifier` polls it. Restore etcd on the control-plane node from `/var/lib/etcd/ledger-backup.db` into a new data directory with `etcdutl`, update `etcd.yaml`, and recover the original Secret without recreating it by hand. |
| `k8s/control-plane/snapshot-of-etcd` | task | intermediate | 12m | Take a snapshot of the cluster's etcd with etcd's own tools, from inside its Pod, with the endpoint and certificates its command line names. Graded by etcd's status tool: a real snapshot, at a revision that includes a ConfigMap written a moment ago. |
| `k8s/dns/node-resolver` | fix | beginner | 15m | A pod moved from a host-networked setup cannot resolve cluster names while its neighbour can. Its DNS policy is the node's, not the cluster's. |
| `k8s/dns/stub-zone-nowhere` | fix | intermediate | 25m | The cluster DNS hands `partner.internal` to the platform team's resolver, at the address it had before it moved. Fix the forward; the record does not belong in the cluster Corefile. |
| `k8s/extensions/install-the-operator` | task | intermediate | 15m | Release manifests for an operator sit in an immutable ConfigMap. Install its CRD, least-privilege RBAC and Deployment, configure it to watch `ledger`, and create an `ArchiveRule` for it to reconcile into a ConfigMap and status. |
| `k8s/extensions/never-scheduled` | fix | intermediate | 15m | An operator keeps a CronJob for every object of its kind and is refused when it records that in the object's status: its Role has no rule for the status subresource. Repaired in RBAC, with no more rights than that; a status written by hand does not pass. |
| `k8s/extensions/schedule-a-report` | task | beginner | 8m | The cluster has a kind of its own, ReportSchedule, defined by a CustomResourceDefinition. Find out from the API what it is made of and create a second object of it, with a cron schedule, a format, an owner and a retention the definition accepts. |
| `k8s/gateway/backend-not-permitted` | fix | intermediate | 15m | A route in one namespace sends to a Service in another, and every request through the edge fails. The owner of the Service has to grant the reference, for that one Service and no other. |
| `k8s/gateway/backend-tls` | task | intermediate | 12m | `phoenix-api` serves HTTPS on 8443 using an internal CA, while NGINX Gateway Fabric connects over plain HTTP. Create a `BackendTLSPolicy` verifying `api-backend.ledger.internal` against ConfigMap `ledger-backend-ca` without editing the Gateway, route or workloads. |
| `k8s/gateway/canary-by-weight` | task | intermediate | 12m | Rewrite one HTTPRoute so that requests with a header always reach the canary and all others are split nine to one, without touching Gateway, Services or Deployments. |
| `k8s/gateway/certificate-next-door` | fix | intermediate | 15m | HTTPS on the edge has been dead since the key pair moved to another namespace: the listener's reference is not permitted. Repaired by a ReferenceGrant in the namespace that owns the Secret, for that one Secret; copying the key back does not pass. |
| `k8s/gateway/expired-certificate` | fix | intermediate | 15m | HTTPS on the edge fails because the Gateway listener's TLS Secret holds an expired certificate while plain HTTP keeps working. Replace it with the PKI team's staged renewal in place without editing the Gateway or the staged Secret. |
| `k8s/gateway/expose-the-api` | task | intermediate | 12m | Publish a Service through the cluster's Gateway API controller: a Gateway with an HTTP listener and an HTTPRoute for one host. Any other host must get 404. |
| `k8s/gateway/https-listener` | task | intermediate | 12m | The caller moved to https and nothing listens on 443. Add an HTTPS listener to the existing Gateway that terminates TLS with the issued certificate; the caller verifies it against the CA. |
| `k8s/gateway/ingress-to-gateway` | task | intermediate | 15m | Migrate a legacy `networking.k8s.io/v1` Ingress with TLS and mixed Prefix and Exact path rules to a Gateway and HTTPRoute, leaving the legacy Ingress untouched. Graded by CA-verified HTTPS probes for both path types, unmatched paths and unmatched hosts. |
| `k8s/gateway/llm-inference-routing` | task | advanced | 15m | With the Gateway API Inference Extension enabled on `phoenix-edge`, create `InferencePool` `phoenix-llm-large` (`failureMode: FailOpen`), an `HTTPRoute` matching `/v1/reasoning` and `X-Model-Tier: large`, and a `RateLimitPolicy` enforcing 429 burst protection without affecting `phoenix-llm-fast`. |
| `k8s/gateway/match-and-mirror` | task | intermediate | 15m | Edit an HTTPRoute in place: route exact header and query matches to a beta Service, keep all other requests on the primary Service, and mirror default traffic to a shadow Service without returning its response. |
| `k8s/gateway/moved-and-marked` | task | intermediate | 12m | Edit an HTTPRoute in place: a response header on everything the backend answers, and a 301 to another host for one path prefix. The caller logs the header and where the redirect points. |
| `k8s/gateway/paths-and-headers` | task | advanced | 15m | One HTTPRoute for two Services behind one host: `/api` to one with a request header set, `GET /archive` to the other and no other method, both with the prefix stripped, and nothing else answered. |
| `k8s/gateway/route-not-allowed` | fix | intermediate | 15m | An HTTPRoute applied without an error and is answered with 404: the shared Gateway's listener only admits routes from namespaces that opted in. The Gateway is the platform team's and stays as it is. |
| `k8s/networking/admin-policy-tiers` | task | intermediate | 15m | With `kube-network-policies` enforcing Network Policy API tiers, create `AdminNetworkPolicy` `platform-guard` (`Deny` `wren-billing`, `Pass` `wren-status`) and `BaselineAdminNetworkPolicy` `default` (baseline `Deny` to `wren`) for `ledger` and `gameday` without touching `tenant-allow-all`. |
| `k8s/networking/archive-ingress` | task | intermediate | 12m | The archive accepts connections from every pod. Write the NetworkPolicy that lets in `phoenix-web` from namespace `ledger` on 8080 and nobody else, neither its namespace neighbour nor the archive's own. |
| `k8s/networking/clusterset-discovery` | task | intermediate | 12m | The cluster runs the Multi-Cluster Services API and `wren-mcs` for `clusterset.local`. Export `phoenix-api` with a `ServiceExport` so `gameday/phoenix-web` resolves `phoenix-api.ledger.svc.clusterset.local` via reconciled `ServiceImport`, keeping `phoenix-archive` unexported. |
| `k8s/networking/clusterwide-policy-tier` | task | intermediate | 15m | Tenant namespaces `ledger` and `gameday` carry allow-all policies that let every pod reach `wren-control`. Write a `CiliumClusterwideNetworkPolicy` with explicit deny rules overriding tenant policies without blocking `wren-ops` or `phoenix-api`. |
| `k8s/networking/default-deny-dns` | fix | intermediate | 20m | The first default-deny egress policy went in with a rule that allows `phoenix-web` to call `phoenix-api`, and the call fails anyway: nothing lets the pod ask for the name. Open DNS to the cluster DNS only; the lockdown stays. |
| `k8s/networking/egress-by-domain` | task | intermediate | 15m | `phoenix-reporter` has unrestricted egress. On Cilium, write a `CiliumNetworkPolicy` with `toFQDNs` and DNS L7 visibility allowing TCP 8080 only to `*.feeds.partner.internal` and DNS only to `kube-dns`, leaving `phoenix-web` unaffected. |
| `k8s/networking/egress-gateway` | task | intermediate | 15m | On a three-node Cilium cluster with Egress Gateway enabled, create a `CiliumEgressGatewayPolicy` routing only `ledger/phoenix-reporter` traffic for `198.51.100.50/32` through the `role=egress-gateway` worker while keeping other destinations and callers on their own node. |
| `k8s/networking/expose-with-ip-pool` | task | intermediate | 15m | On a three-node Cilium cluster with LB-IPAM and L2 Announcements enabled, create a `LoadBalancer` Service `phoenix-edge`, a scoped `CiliumLoadBalancerIPPool` (`198.51.100.240/28`), and a `CiliumL2AnnouncementPolicy` for `role=edge` nodes on `eth0`, leaving `phoenix-internal` pending. |
| `k8s/networking/get-hostname-only` | task | intermediate | 15m | An API answers every request from every pod, its command endpoint included. On Cilium, write the policy that admits one caller with `GET /hostname` and nothing else, and keeps the pod Ready. |
| `k8s/networking/ingress-tls` | task | intermediate | 12m | NGINX Ingress backs IngressClass `nginx` while `phoenix-web` fails CA-verified HTTPS probes to `https://api.ledger.internal/hostname`. Create Ingress `phoenix-ingress` using Secret `api-ledger-internal-tls` to route only `/hostname` (Prefix) to `phoenix-api:8080`, rejecting other paths and hosts. |
| `k8s/networking/kube-proxy-nftables` | task | intermediate | 15m | `kube-proxy` runs in `iptables` mode. Edit `kube-system/cm/kube-proxy` in place to switch `mode` to `nftables`, roll `ds/kube-proxy`, and verify nftables rules and live ClusterIP and NodePort traffic to `phoenix-api`. |
| `k8s/networking/latency-left-behind` | fix | intermediate | 25m | Since yesterday's game day every call to `phoenix-api` takes two seconds. A Chaos Mesh `NetworkChaos` with no duration is still applied; remove it, do not pause it, and leave Chaos Mesh installed. |
| `k8s/networking/multi-interface-pod` | task | intermediate | 15m | With Multus installed beside kindnet and `phoenix-api` already reachable on `net1` (`192.168.50.10/24`), create `NetworkAttachmentDefinition` `ledger-storage-net` (`ptp` + `host-local`, `192.168.50.20-50`) and attach it in place to `phoenix-web` while keeping `eth0` intact. |
| `k8s/networking/no-endpoints` | fix | beginner | 15m | A Service forwards nothing because its selector does not match the pods it is meant for. |
| `k8s/networking/node-port-for-the-partner` | task | beginner | 8m | A partner reaches the nodes and nothing inside the cluster. Give phoenix-api a second Service of type NodePort on node port 30080 and leave the one inside the cluster as it is; a probe calls the node's address. |
| `k8s/networking/one-in-three` | fix | intermediate | 20m | One call in three to `phoenix-api` is refused since a canary was deployed: the Service's selector takes in the canary, which listens on another port. Narrow the Service; the canary is not to be touched. |
| `k8s/networking/packet-path-debug` | fix | intermediate | 20m | `phoenix-web` cannot reach `phoenix-api` while `phoenix-archive` stays healthy and Kubernetes objects look clean. Trace the packet path on the node with `ip`, `ss` and `iptables` and remove only the stray `FORWARD` drop rule without flushing chains or removing the standing egress guard. |
| `k8s/networking/pod-cidr-split` | task | intermediate | 15m | On a three-node Cilium cluster with per-node `/24` PodCIDRs, inspect the cluster pod subnet and quarantined worker's PodCIDR and write an `ipBlock` `NetworkPolicy` blocking only pods on the quarantined node from `phoenix-archive`. |
| `k8s/networking/preserve-client-ip` | task | intermediate | 10m | A NodePort Service NATs and forwards external calls across workers. Edit it in place so the worker running `phoenix-api` preserves the caller's real source IP (`/clientip`) and the empty worker stops forwarding. |
| `k8s/networking/service-for-the-api` | task | beginner | 10m | Three api pods share a label with workers and have no Service. Create one on port 80 that names its target port, selects only the api pods and keeps a client on one pod. |
| `k8s/networking/spire-mutual-auth` | task | intermediate | 15m | On Cilium with SPIRE (`spiffe.cilium`) enabled, write `CiliumNetworkPolicy` `api-spire-auth` allowing TCP 8080 ingress to `phoenix-api` only from `phoenix-web` with `authentication.mode: required`, blocking `phoenix-probe` and verifying live SPIRE auth entries. |
| `k8s/networking/stay-on-the-node` | task | intermediate | 10m | An agent and a collector on each of three nodes, and a Service that spreads every collector's calls over all the agents. Change the Service so that a call stays on its node; every collector's log has to show its own node's agent. |
| `k8s/networking/wireguard-between-nodes` | task | intermediate | 15m | On a three-node Cilium cluster with transparent encryption off, enable WireGuard pod-to-pod and node-to-node encryption (`enable-wireguard` and `encrypt-node`) in `cilium-config`, roll `ds/cilium`, and keep cross-node traffic healthy over `cilium_wg0`. |
| `k8s/observability/export-hubble-flows` | task | intermediate | 15m | Hubble flow export is off. Configure Cilium's static exporter in `cilium-config` to write JSON logs of dropped `ledger` flows only to `/var/run/cilium/hubble/events.log`, and roll `ds/cilium`. |
| `k8s/observability/http-flows` | task | intermediate | 15m | Hubble records only L3/L4 flows for `phoenix-api`. Write a `CiliumNetworkPolicy` enabling HTTP L7 visibility on port 8080 so Hubble logs allowed `GET /hostname` and `GET /healthz` from `phoenix-web` and dropped methods or paths as 403, blocking other pods. |
| `k8s/observability/hubble-metrics` | task | intermediate | 15m | `wren-scraper` gets connection refused on port 9965. Enable Hubble's Prometheus metrics server (`:9965`) and `dns`, `drop`, `tcp`, and `flow` plugins with source namespace context in `cilium-config`, and roll `ds/cilium`. |
| `k8s/observability/one-of-five` | fix | intermediate | 15m | A policy keeps dropping connections to a retired port, and the callers are five identical pods that all log the same. Ask Hubble which one it is and remove that pod only; the other four must not restart. |
| `k8s/observability/top-memory-consumer` | fix | beginner | 20m | Four identical `phoenix-cache-*` Deployments run Ready in `ledger` while one leaks memory. Use `kubectl top` to identify and stop only the runaway Deployment, leaving the three healthy caches and `metrics-server` untouched. |
| `k8s/observability/trace-through-the-edge` | task | intermediate | 15m | Tracing through Gateway `phoenix-edge` is off. Configure OTLP/gRPC export to `wren-otel` in `NginxProxy` and create `ObservabilityPolicy` `phoenix-api-tracing` (`ratio: 100`, `context: propagate`) so spans and W3C `traceparent` headers flow end to end. |
| `k8s/probes/healthy-but-not-ready` | fix | beginner | 15m | The pod runs and logs happily, yet the Service has no endpoints. The readiness probe asks the wrong port. |
| `k8s/probes/restart-when-stuck` | task | intermediate | 12m | An importer loads slowly and its worker gets stuck once per pod. Write a startup and a liveness probe so that the kubelet restarts it when it is stuck and never while it loads. Graded on the restart that follows. |
| `k8s/rbac/account-for-the-reporter` | task | intermediate | 12m | Two workloads share the default ServiceAccount: the API refuses one, the other holds a token it never uses. Give the first its own account that may read pods and nothing more, and the second no token at all. |
| `k8s/rbac/forbidden-settings` | fix | intermediate | 25m | A Deployment never becomes Ready because its ServiceAccount cannot read one ConfigMap. Fix it with least privilege. |
| `k8s/rbac/token-for-one` | fix | intermediate | 12m | Two workloads share an account that was hardened to hand out no token; the one that calls the API has been dead since. Repaired in its own pod spec, which takes precedence: switching the account back, a token Secret that never expires or another account do not pass. |
| `k8s/rbac/wrong-target` | fix | intermediate | 25m | The game day's chaoskube was meant for the canary in `gameday`; without a namespace scope and with a cluster-wide binding it deletes `phoenix-api` pods too. Scope the tool and its permissions; it must keep running. |
| `k8s/resources/hpa-not-scaling` | fix | intermediate | 20m | `phoenix-api-hpa` reports `<unknown>/50%` and keeps `phoenix-api` pinned at 1 replica under load from `wren-load`. Add the missing `50m` CPU request and raise `maxReplicas` to 4 in place so the HPA actively scales up while leaving collateral untouched. |
| `k8s/resources/oom-every-minute` | fix | intermediate | 25m | `phoenix-api` is OOMKilled about once a minute while its own process is tiny and the limit is what it always was. A Chaos Mesh `Schedule` spawns a memory `StressChaos` with the stressor exempt from the OOM killer. Remove it; raising the limit hides it. |
| `k8s/resources/over-quota` | fix | intermediate | 20m | A Deployment shows 0/1 with no pods at all. The namespace quota rejects a request made a thousand times too large. |
| `k8s/scheduling/drain-for-maintenance` | task | intermediate | 12m | Take one of two workers out of service: closed to new Pods and empty but for DaemonSet pods, past a PodDisruptionBudget and a pod with an emptyDir, while a caller on the control plane must not miss a call. |
| `k8s/scheduling/fast-disks-only` | task | intermediate | 15m | Three replicas run on a worker that is in quarantine. Write one required node affinity term: a fast disk, and the quarantine label absent with any value. A nodeSelector, a preference, two terms, `NotIn` with today's value, a cordon or a relabelled node do not pass. |
| `k8s/scheduling/first-in-line` | task | intermediate | 12m | Batch work holds both report slots of the node and the API's Pod is Pending. Create a PriorityClass and use it, so that the scheduler preempts batch work; a third slot, a scaled-down batch, a default class or a system class do not pass. |
| `k8s/scheduling/nowhere-to-run` | fix | intermediate | 15m | A pod is Pending on three nodes with room to spare: the node it asks for is reserved with a taint it does not tolerate. Repaired in the pod template; removing the taint, relabelling nodes or dropping the affinity does not pass. |
| `k8s/scheduling/two-and-two` | task | advanced | 15m | Four replicas piled up in one of two zones. Add a topology spread constraint the scheduler enforces and roll the Deployment so that they stand two and two; a constraint that counts the old revision's replicas ends three and one. |
| `k8s/security/apiserver-audit-log` | task | intermediate | 15m | `kube-apiserver` has no audit policy or audit log. Write `/etc/kubernetes/audit/policy.yaml` logging `ledger` Secrets at `RequestResponse`, Pods at `Metadata` and ConfigMaps at `None`, configure the `--audit-*` flags and mounts, and verify live events in `/var/log/kubernetes/audit/audit.log`. |
| `k8s/security/block-node-metadata` | task | intermediate | 12m | `phoenix-web` can fetch tokens from the node instance metadata endpoint at `169.254.169.254`. Create egress `NetworkPolicy` `deny-metadata-egress` on `phoenix-web` allowing DNS (UDP/TCP 53) and excluding `169.254.169.254/32` while keeping `phoenix-api` and `wren-probe` working. |
| `k8s/security/cis-apiserver-hardening` | fix | intermediate | 20m | A CIS review flagged `kube-apiserver` with `--anonymous-auth=true`, `--profiling=true` and an anonymous ClusterRoleBinding leaking `ledger` ConfigMaps and Secrets with HTTP 200. Lock down the API server manifest and remove the anonymous binding so unauthenticated `/api/*` calls get 401 while keeping `kube-apiserver` ready. |
| `k8s/security/encrypt-secrets-at-rest` | task | intermediate | 15m | `kube-apiserver` writes Secrets to etcd in clear text. Configure `/etc/kubernetes/enc/encryption-config.yaml` (`aescbc` or `secretbox` before `identity`), mount it into `kube-apiserver` with `--encryption-provider-config`, and re-encrypt `ledger/ledger-db-creds` in place so `etcdctl` shows only ciphertext. |
| `k8s/security/profile-on-the-node` | task | intermediate | 10m | A workload runs with seccomp switched off, and a profile written for it lies in the kubelet's seccomp directory on the node. Put the container under that profile; it logs whether the system call the profile refuses still goes through. |
| `k8s/security/reduce-host-footprint` | fix | intermediate | 20m | `phoenix-agent` shares the node's network, PID and IPC namespaces, runs privileged as root with a writable `/etc` `hostPath` mount and mounts a ServiceAccount token. Harden it in place to isolated namespaces, uid/gid 10001, read-only root with an `emptyDir` scratch mount, dropped capabilities and `RuntimeDefault` seccomp while keeping `phoenix-web` traffic passing. |
| `k8s/security/restricted-namespace` | task | intermediate | 15m | A namespace admits any pod. Enforce, warn and audit the restricted Pod Security Standard, and bring the one workload that does not comply up to it so that every running pod would be admitted today. |
| `k8s/security/runs-as-root` | task | intermediate | 15m | A reporter runs as root on a writable root filesystem. Make it run as 10001 with no capabilities, no privilege escalation, a seccomp filter and a read-only root, and keep its heartbeat file working. |
| `k8s/security/runtime-threat-falco` | fix | intermediate | 20m | Four identical `phoenix-worker` Deployments run in `ledger` while Falco (`modern_ebpf`) fires alerts because one tries to open `/etc/shadow`. Read Falco's alerts and scale down or delete only that worker, leaving the three healthy workers and Falco untouched. |
| `k8s/security/sandboxed-runtime-class` | task | intermediate | 12m | Worker `-worker2` carries containerd handler `wren-sandbox`, label `runtime=sandboxed` and taint `runtime=sandboxed:NoSchedule`. Create `RuntimeClass` `wren-sandbox` with scheduling rules and set `runtimeClassName` on `phoenix-untrusted` in place without hardcoding scheduling fields on the Deployment. |
| `k8s/storage/claim-for-the-journal` | task | beginner | 10m | A journal on an emptyDir is lost with every pod. Create a PersistentVolumeClaim, mount it in place of the emptyDir and show that the journal outlives the pod that wrote it. |
| `k8s/storage/class-that-keeps` | task | intermediate | 12m | A Pod waits for a claim nobody created, in a cluster whose only StorageClass deletes volumes with their claims. Create a class that retains them and the claim; the volume has to be provisioned through the new class, not patched or made by hand. |
| `k8s/storage/expand-a-claim` | task | intermediate | 15m | `phoenix-writer` is running out of space on its `1Gi` CSI-backed claim `phoenix-ledger-data`. Enable `allowVolumeExpansion` on `StorageClass/ledger-csi` and expand the claim in place to `5Gi` without recreating the claim or losing `/data/ledger.seq`. |
| `k8s/storage/unbound-claim` | fix | intermediate | 20m | A pod stays Pending on a claim for a StorageClass this cluster does not have, and most of a claim is immutable. |
| `k8s/storage/volume-by-hand` | task | intermediate | 12m | An archive lies on the node's disk. Make a PersistentVolume for it by hand (hostPath, ReadOnlyMany, Retain, class `manual`), a claim bound to that volume and no other, and mount it read-only; the pod must show the node's INDEX. |
| `k8s/supply-chain/only-known-registries` | task | advanced | 15m | Make the API server refuse Pods in one namespace whose images, init containers included, do not come from two registries, with a ValidatingAdmissionPolicy and its binding. Graded by asking the API server what it would admit. |
| `k8s/supply-chain/scan-running-images` | fix | intermediate | 20m | Three digest-pinned Deployments in `ledger` hide their image tags while an advisory lands for CVE-2024-37371. Scan the running images with `wren-scanner`'s Trivy DB and update only the affected Deployment in place to `quay.io/curl/curl:8.22.0`. |
| `k8s/tls/stale-bundle` | fix | intermediate | 25m | The root CA is being rotated: the gateway chains to the new root, the archive to the old. The reporter's bundle ConfigMap has one root, and the reporter mounts it in a way that never sees updates. Fix the trust and the mount; the servers are not to be touched. |
| `k8s/upgrades/removed-api-versions` | task | intermediate | 12m | Release manifests from an old cluster use three API versions that are gone. Bring the CronJob, the PodDisruptionBudget and the Ingress in under served versions, meaning what they meant, with the ingress class moved out of its annotation. |
| `k8s/workloads/agent-on-every-node` | task | intermediate | 12m | Three nodes, and an agent rolled out as a Deployment with one replica. Replace it with a DaemonSet of the same pod template that runs once on every node, the tainted control plane included, without touching the taint. |
| `k8s/workloads/audit-every-minute` | task | intermediate | 12m | Create a CronJob that records once a minute which pod answers, never overlaps, is cut off after 20 seconds, never retries and keeps two successful runs and one failed. Graded on a run that completed. |
| `k8s/workloads/blue-to-green` | task | intermediate | 12m | Bring up a green Deployment beside blue and switch the Service to it in place. Blue keeps running untouched, and the caller must not miss a call. |
| `k8s/workloads/canary-by-replicas` | task | intermediate | 12m | Give a canary about a fifth of a Service's traffic with core objects only: a second Deployment the existing Service selects, whose selector cannot claim the stable pods. Service and stable Deployment stay untouched. |
| `k8s/workloads/debug-a-pod` | ctf | intermediate | 15m | An init container wrote a session receipt to an in-memory volume before its bootstrap Secret was deleted, and the running container has no shell. Recover the receipt in place with an ephemeral debug container without restarting or copying the pod. |
| `k8s/workloads/install-with-helm` | task | intermediate | 15m | Extract a staged Helm chart from a ConfigMap and install release `phoenix-release` in `ledger` with custom replicas, port, log level, ServiceAccount and `legacyHook.enabled=false`, leaving `phoenix-web` and the staged chart untouched. |
| `k8s/workloads/kustomize-prod-overlay` | task | intermediate | 15m | Build a Kustomize production overlay from a staged base with `namePrefix: prod-`, namespace `ledger`, pod template labels, 3 replicas, `128Mi` memory limit and a content-hashed `configMapGenerator`, applied with `kubectl apply -k`. |
| `k8s/workloads/log-to-stdout` | task | intermediate | 12m | An application logs to a file, so `kubectl logs` shows nothing. Add a sidecar that follows the file on its standard output, with the volume read-only and the same restrictions as the main container. |
| `k8s/workloads/reindex-in-parallel` | task | intermediate | 12m | Create a Job that completes six runs two at a time, retries as new pods at most three times, is given up on after 150 seconds and is cleaned up ten minutes after it finished. Graded once the six runs have succeeded. |
| `k8s/workloads/rolling-without-a-dip` | task | intermediate | 12m | A Deployment replaces all four pods at once. Set a rolling strategy that never drops below four available nor exceeds five, make an update under it, and the caller must not log one failed call. |
| `k8s/workloads/scheduled-pod-kill` | fix | intermediate | 25m | `phoenix-api` pods are replaced every thirty seconds without crashing. A Chaos Mesh `Schedule` in another namespace spawns a `PodChaos` on a cron. |
| `k8s/workloads/settings-before-start` | task | intermediate | 12m | An application reads a settings file once at start and finds none. Add an init container that writes it to an emptyDir which the main container mounts read-only. |
| `k8s/workloads/stuck-rollout` | fix | beginner | 10m | A release to an image that cannot be pulled never finished. Return the Deployment to exactly the revision before it, without deleting, pausing or scaling anything. |
| `linux/config/invisible-character` | fix | beginner | 15m | A worker cannot resolve `localhost`. A settings file edited on a laptop carries invisible characters. |
| `linux/disk/phantom-space` | fix | intermediate | 20m | Space keeps disappearing but `du` finds nothing: a writer holds a deleted log open. Reclaim it without restarting the writer. |
| `linux/dns/name-not-found` | fix | intermediate | 20m | A pinned hostname in `/etc/hosts` stops resolving. The name service switch has been "simplified". Needs the `root` privilege. |
| `linux/io/flaky-writes` | fix | intermediate | 20m | A third of export batches fail with I/O errors on a healthy disk. The drill runbook started the exporter under libfiu's `fiu-run`, and nobody started it the normal way since. |
| `linux/limits/too-many-shards` | fix | intermediate | 20m | A daemon that keeps a file open per shard hits "Too many open files" after the shard count grew. |
| `linux/load/noisy-neighbour` | fix | intermediate | 20m | The capacity team's soak harness kept `stress-ng` running after the test window; `phoenix-api` is several times slower than its baseline. Stop the load for good without touching the API. |
| `linux/network/port-nobody-wrote-down` | ctf | intermediate | 20m | A maintenance endpoint listens on loopback on a port chosen at start, behind a header whose key is in a config file; the runbook page is gone. Pull the receipt and leave the endpoint up. |
| `linux/network/toxic-upstream` | fix | intermediate | 20m | Every settlement times out: last night's resilience drill left a latency toxic on the toxiproxy the app is configured to use. Take the toxic off; the proxy layer stays. |
| `linux/permissions/too-open-to-start` | fix | beginner | 15m | An API refuses to start after a config push left its credentials file readable by everyone. |
| `linux/process/gone-but-not-forgotten` | ctf | intermediate | 20m | A settlement replay is waiting on the partner; its single-use resume token was on the first line of a checkpoint file the cleanup job deleted. The run still holds it open. Recover the token without touching the run. |
| `linux/process/runaway-logger` | fix | intermediate | 20m | A telemetry agent with a stuck debug flag is filling the disk, and something keeps restarting it. Stop it without losing the log the review needs. |
| `linux/scheduling/works-by-hand` | fix | beginner | 15m | A scheduled job fails every time but works by hand. The scheduler's environment is not your shell's. |
| `linux/supply-chain/harden-release-artifacts` | fix | intermediate | 20m | `phoenix-api`'s release `Dockerfile` and `deployment.yaml` fail `trivy config` with HIGH and CRITICAL findings, `:latest` tags and insecure container defaults. Harden both files in place without suppressions while keeping the staged binary and service contract intact. |
| `linux/supply-chain/verify-binary-checksum` | fix | beginner | 15m | One platform binary in `/opt/ledger/bin/` fails SHA-256 verification against `/opt/ledger/release/SHA256SUMS`. Identify the tampered binary and replace only it from the staged release archive with mode `0755`, leaving the valid binary and audit daemon untouched. |
| `linux/supply-chain/verify-signatures-and-sbom` | task | intermediate | 15m | Four staged release archives await promotion in `/srv/ledger/staging/`. Verify each offline with `cosign verify-blob` against `/srv/ledger/pki/cosign.pub`, copy only the valid `.tar` archives to `/srv/ledger/approved/`, and write a Trivy SPDX JSON SBOM for `/srv/ledger/app/`. |
| `linux/time/three-days-behind` | fix | intermediate | 20m | A signer rejects every token as "not yet valid" while the host clock is right. QA's time-travel kit is still preloaded into the service through the env file its supervisor sources. |
| `linux/tls/missing-intermediate` | fix | intermediate | 20m | Every pull from the gateway fails with "unable to get local issuer certificate" since its new certificate went in. The reporter trusts the root alone, by policy; the server sends its leaf and nothing else. |
| `linux/tls/renewed-not-installed` | fix | intermediate | 20m | The gateway's certificate expired at midnight. Renewal ran a month ago and staged the new certificate and key; the install step never happened. Install the PKI team's certificate, not one of your own. |
| `linux/tls/rotated-root` | fix | intermediate | 20m | The root CA is being rotated: the gateway already chains to the new root, the archive still chains to the old one until Friday. The reporter's bundle trusts one root. Make both pulls work without restarting anything. |
| `linux/tls/served-not-stored` | ctf | intermediate | 20m | The game-day certificate carried a ticket in its subject; this morning's deploy wrote the ordinary certificate back to disk and nobody restarted the gateway. The ticket lives only in what the running process presents. |

`sev list` prints them in this order. `sev check` tells you what a reviewer
would reject (`chmod 777`, `cluster-admin`, deleting the evidence, pausing
instead of stopping, editing the application instead of the platform...),
and in a `ctf` scenario whether the thing that carried the flag survived
your investigation.

## Practising for the Kubestronaut exams

sevzero maps its material to the six Kubestronaut exams (KCNA, KCSA, CKA,
CKAD, CKS, and CKNE, which becomes a requirement on 15 February 2027).
Scenarios carry the curriculum domains they rehearse; the two
multiple-choice exams have question banks under `quizzes/`.

```
$ sev exam
EXAM  FORMAT           TIME  SCENARIOS  QUESTIONS  DOMAINS  READINESS  NAME
kcna  multiple-choice  90m   0          180        4/4      0%         Kubernetes and Cloud Native Associate
kcsa  multiple-choice  90m   0          180        6/6      0%         Kubernetes and Cloud Native Security Associate
cka   hands-on         120m  64         0          5/5      0%         Certified Kubernetes Administrator
ckad  hands-on         120m  37         0          5/5      0%         Certified Kubernetes Application Developer
cks   hands-on         120m  32         0          6/6      0%         Certified Kubernetes Security Specialist
ckne  hands-on         120m  43         0          5/5      0%         Certified Kubernetes Network Engineer

$ sev exam ckne              # every domain, its weight, what is filed under it, your state on each
$ sev list --exam ckne       # the scenarios to start
$ sev quiz kcsa              # ten questions, the ones you have not answered right first
$ sev mock kcna              # a paper drawn by domain weight, 90 minutes, nothing marked until it is handed in
$ sev mock cka               # a playlist of scenarios drawn by domain weight, one clock of 120 minutes
$ sev mock                   # the clock and the state of each scenario; --end closes the sitting
```

A scenario counts as clean once its check passed inside the time limit
with no hint taken; a question while your latest answer is right.
Readiness weighs the clean share of each domain like the exam does. It
tells you when nothing here is left to learn from, not what you will score:
[docs/exam-coverage.md](docs/exam-coverage.md) lists, competency by
competency, what has material and what does not yet. The gaps are large
for CKS and for the parts of CKA and CKNE that need a node shell, a
multi-node cluster or an add-on such as a Gateway API controller.

A mock sitting rehearses the pace. `sev mock kcna` asks as many questions
as the exam does (or the whole bank while it is smaller), in the
curriculum's proportions, and marks nothing until the paper is handed in.
`sev mock cka` draws scenarios by domain weight until their time limits
fill nine tenths of the exam's two hours and starts one clock; a scenario
counts when its check passed before the clock ran out, in a session
started during the sitting, with no hint. The result stands next to the
pass mark the Linux Foundation publishes (75% for the two multiple-choice
exams, 66% for CKA and CKAD, 67% for CKS; none is published for CKNE yet)
for orientation only: a sitting draws from this repository's material, and
its score says how the sitting went, not what the exam will.

## Prerequisites

### Hardware

sevzero runs everything inside Docker, so what matters is what the Docker
engine (or its VM on macOS) can give a session, not the laptop as a whole.

| | Linux scenarios | Kubernetes scenarios |
|---|---|---|
| CPU | 1 core for the container, 2 recommended | 2 cores available to Docker, 4 recommended |
| Memory | 512 MiB for the container (the hard cap, swap disabled), 2 GiB available to Docker | 4 GiB available to Docker, 8 GiB recommended |
| Disk | about 150 MiB per scenario image, on a shared Debian base | about 6 GiB: the kind node image, Chaos Mesh, the Gateway API controller, Cilium and the sample workloads |
| Architecture | `amd64` or `arm64` | `amd64` or `arm64` |

Every image is pinned by digest and multi-arch, so Apple silicon and Intel
Macs, and x86-64 and ARM Linux hosts, all run the same scenarios without
emulation. Kubernetes scenarios create one single-node
[kind](https://kind.sigs.k8s.io/) cluster per session; two sessions at once
need twice the memory. On macOS, set the VM size in Docker Desktop's
resource settings or with `colima start --cpu 4 --memory 8`.

### Software

- macOS or Linux. `sev` keeps a transcript of your shell with `script(1)`,
  which it knows how to drive on macOS, Linux and the BSDs; Windows users
  should run it inside WSL 2.
- Go 1.27 or newer to build `sev`.
- Docker with BuildKit: Docker Desktop, or [Colima](https://github.com/abiosoft/colima)
  with the `docker-buildx` plugin (`brew install docker docker-buildx`, then
  link the plugin as the formula's caveat says). Docker Engine 23 or newer
  on Linux builds with BuildKit by default.
- For Kubernetes scenarios: [kind](https://kind.sigs.k8s.io/) 0.33 or newer,
  `kubectl` within one minor version of the pinned Kubernetes 1.37 (so
  1.36 or newer), and `bash` 3.2 or newer on the host, because the
  scenario scripts run on your machine against the session's kubeconfig
  (the stock macOS bash is enough; `jq` is not needed). Seven scenarios
  mint certificates on the host and also need `openssl` (LibreSSL as
  shipped with macOS is enough): `k8s/tls/stale-bundle`,
  `k8s/gateway/https-listener`, `k8s/gateway/certificate-next-door`,
  `k8s/gateway/expired-certificate`, `k8s/gateway/ingress-to-gateway`,
  `k8s/gateway/backend-tls` and `k8s/networking/ingress-tls`. One scenario
  (`k8s/workloads/install-with-helm`) also uses `helm` on the host PATH for
  the trainee shell and `solution.sh` (`setup.sh` and `check.sh` need
  `kubectl` only).
- To run the linters locally: nothing beyond Docker. `make lint` falls
  back to pinned images for shellcheck, hadolint and the schema check when
  the binaries are not on your PATH.

`sev` talks to whatever `docker context` is current, so Colima and other
non-default sockets work without configuration.

## Install

```bash
go install github.com/thiha-min-thant/sevzero/cmd/sev@latest
```

Or from a checkout:

```bash
make build        # -> bin/sev
```

`sev` looks for scenarios in `./scenarios` (override with `--scenarios` or
`SEV_SCENARIOS`) and for question banks in `./quizzes` (`--quizzes` or
`SEV_QUIZZES`), so run it from the repository root or point it at your
copies of those directories.

## Commands

| Command | What it does |
|---|---|
| `sev list [--json] [--exam <exam>]` | Scenarios available, and your active sessions. `--exam` keeps the ones tagged for an exam. |
| `sev start <scenario> [--no-shell] [--yes]` | Print the brief and the sandbox baseline, build the environment, break it, open a shell. Extra privileges a scenario declares are shown and must be confirmed. |
| `sev shell` | Re-attach to the running session. |
| `sev check [--flag sev{...}]` | Grade the fix, what you built in a task, or the flag in a capture-the-flag scenario. Exit 0 passed, 1 not yet, 2 could not check. |
| `sev hint [--all]` | Reveal the next hint (counted in your run record). |
| `sev stop [--all]` | Tear the environment down. |
| `sev validate <scenario> \| --all \| --since <revision> [--list] [--keep]` | Prove a scenario works: start, check must fail, solution must pass, stop. `--since` takes the scenarios a change can affect; `--list` prints them and stops. |
| `sev exam [<exam>]` | The six exams, or one exam's scorecard: domains, weights, material, your state. |
| `sev quiz <exam> [--count N] [--all] [--domain <slug>]` | Multiple-choice questions with the options shuffled; each answer is explained and referenced. Exit 0 all right, 1 not yet. |
| `sev mock [<exam>] [--minutes N] [--questions N] [--end]` | A timed sitting drawn by domain weight: a paper for `kcna` and `kcsa`, a playlist of scenarios for the hands-on exams. Without an exam, the clock and state of the sitting on file. |

A scenario can be named by its full id, by `topic/name`, or by `name` when
that is unambiguous. With more than one active session, pass `--session`.

## Where things live

Sessions and run records are stored under `~/.sevzero` (override with
`--home` or `SEV_HOME`):

```
~/.sevzero/sessions/<id>/session.json   state, timer, hints used
~/.sevzero/sessions/<id>/transcript.log what your shell showed
~/.sevzero/sessions/<id>/kubeconfig     Kubernetes sessions only
~/.sevzero/runs.jsonl                   one line per start, check, hint, stop, validate, quiz answer
```

Your `~/.kube/config` is never read or written.

## Security model, briefly

Every Linux scenario container runs as a non-root user with all capabilities
dropped, `no-new-privileges`, 1 CPU, 512 MiB, 256 PIDs, no network, no host
mounts and no Docker socket. A scenario may declare extra privileges in its
`scenario.yaml`; `sev start` prints them before anything runs. Reference
solutions are streamed to the grader over stdin and never copied into the
environment. The full threat model is in [SECURITY.md](SECURITY.md).

## Writing scenarios

See [spec/scenario-format.md](spec/scenario-format.md) for the file layout,
the script contract and the environment variables,
[docs/chaos-engineering.md](docs/chaos-engineering.md) for how scenarios use
chaos engineering tools as fault injectors (which tools work under the
sandbox, the authoring pattern, what checks must reject), and
[CONTRIBUTING.md](CONTRIBUTING.md) for the originality rule and the
checklist. The `/new-linux-scenario` and `/new-k8s-scenario` skills under
`.claude/skills/` scaffold a conforming directory, with `--ctf` for a
capture-the-flag one. `sev validate` is the gate, locally and in CI.

## Roadmap

- Exam coverage, in the order of [docs/exam-coverage.md](docs/exam-coverage.md):
  the build tasks that are still missing, a node shell and multi-node
  clusters, more scenarios on Cilium (encryption, egress, metrics), more
  vendored add-ons (an ingress controller, Falco, Trivy, kube-bench),
  question banks of three papers per exam, mock sittings with more and
  shorter tasks.
- AI agents: a scenario generator, a tutor, a reviewer that reads the
  transcript, and a solver to validate difficulty.
- The `guided` scenario type (the schema already allows it).
- A VM runtime for kernel, boot and storage scenarios.

## License

Apache-2.0. See [LICENSE](LICENSE).
