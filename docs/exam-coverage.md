# Practising for the six Kubestronaut exams

Status: accepted. This record says how sevzero maps its material to the
exams, what the scorecard does and does not mean, and, competency by
competency, where the repository stands.

## Context

Kubestronaut is the title CNCF gives to people who hold all of its
Kubernetes certifications at once. Until 15 February 2027 that is five
exams (KCNA, KCSA, CKA, CKAD, CKS); from that date the Certified Kubernetes
Network Engineer (CKNE) is required as well, which makes six.

| Exam | Format | Time | Domains |
|---|---|---|---|
| KCNA | multiple-choice | 90m | 4 |
| KCSA | multiple-choice | 90m | 6 |
| CKA | hands-on | 120m | 5 |
| CKAD | hands-on | 120m | 5 |
| CKS | hands-on | 120m | 6 |
| CKNE | hands-on | 120m | 5 |

sevzero started as a troubleshooting lab: a broken environment, a shell and
a grader. That is the right instrument for a large part of the four
hands-on exams, the wrong one for the two multiple-choice exams, it said
nothing about which part of which curriculum a scenario rehearses, and it
could only ask for repairs where the exams mostly ask for things to be
built.

## Decision

1. **One registry of exams.** `internal/exam` holds the six exams with
   their domains, weights and competencies, transcribed from the curricula
   at <https://github.com/cncf/curriculum> (the file each entry follows is
   in its `Revision`). A test keeps every exam's weights at 100.
2. **Scenarios are tagged, not moved.** `scenario.yaml` takes an optional
   `exams` list of `exam/domain` references. Scenarios stay filed by
   failure domain; the tag is a second index. One scenario may serve
   several exams (a NetworkPolicy fault is CKA, CKAD, CKS and CKNE
   material), at most six references.
3. **Multiple-choice exams get question banks.** `quizzes/<exam>.yaml`
   holds original questions with four options, one right answer, the
   reason, and the page of the official documentation that settles it.
   `sev quiz <exam>` asks them with the options shuffled.
4. **One scorecard.** `sev exam <exam>` lists every domain with its
   weight, the scenarios and questions under it and your state on each,
   from `~/.sevzero/runs.jsonl`.
5. **Build tasks are a scenario type.** The hands-on exams mostly say
   "create", not "repair". `type: task` uses the same files and the same
   validation loop as a fix (the check fails on the untouched starting
   state, the solution builds, the check passes); its brief states a
   result with every name and number that is graded, and its check grades
   behaviour first. The contract is "Tasks" in `spec/scenario-format.md`.
6. **A timed sitting.** `sev mock <exam>` rehearses the pace. For a
   multiple-choice exam it asks a paper drawn by domain weight (largest
   remainders; sixty questions, or the whole bank while it is smaller),
   under one clock, and marks nothing until the paper is handed in. For a
   hands-on exam it draws scenarios, always for the domain furthest behind
   its share, until their time limits fill nine tenths of the sitting (`--short`
   prefers `<= 15m` scenarios while preserving domain weights, falling back to
   longer items only when a domain lacks fitting short candidates). Startup
   time during `sev start` and `sev mock next` is credited back to the sitting
   clock so cluster provisioning does not eat exam time, and `sev mock next`
   steps directly to the next unpassed scenario. A scenario counts when its check passed before the clock
   ran out, in a session started during the sitting, with no hint. The
   score is the passed share of the playlist by time limit. It is printed
   next to the pass mark from the Linux Foundation's FAQ (75%, 66%, 66%,
   67%; none for CKNE yet), for orientation only.

### What "clean" and "readiness" mean

- A scenario is **clean** once a check passed inside the time limit in a
  session in which no hint was taken. A pass after a hint, or over the
  limit, is **tried**.
- A question is **clean** while your latest answer to it is right.
- **Readiness** is the sum over domains of weight times the clean share of
  the domain's items. A domain with no material contributes zero.

Readiness is a statement about your practice on what this repository
holds. It is not a prediction of an exam score, for two reasons that the
tables below make concrete: a domain with one scenario counts as a domain
with material although most of its competencies may have none, and the
tasks the real exams set are not the ones rehearsed here. 100% readiness
means: nothing here is left to learn
from. It does not mean the exam holds no surprises.

### What a question must satisfy

- Original wording. No question is taken or paraphrased from an exam, a
  course or a question dump (the originality rule in `CONTRIBUTING.md`
  applies).
- Exactly one option is right, and the `reference` page says so in words
  that can be quoted in the `explanation`. A question whose answer needs
  "it depends" is not a question for this bank.
- Distractors are real things (another component, another mode, another
  verb), never jokes, so that the wrong options teach too.
- The answer must not depend on a version detail that the next release
  changes, unless the question names the version.

`go test ./internal/quiz/` holds the banks to the format (four distinct
options, an answer in range, an https reference, a known domain, every
domain of the exam represented, the right answer not always in the same
position).

## Where the repository stands

"Open" lists what a competency still needs. Entries marked *(runtime)*
need something the k8s runtime does not offer yet; see the last section.

### KCNA

| Domain | Weight | Questions | Open |
|---|---|---|---|
| Kubernetes Fundamentals | 44% | 72 | |
| Container Orchestration | 28% | 50 | |
| Cloud Native Application Delivery | 16% | 32 | |
| Cloud Native Architecture | 12% | 26 | |

### KCSA

| Domain | Weight | Questions | Open |
|---|---|---|---|
| Overview of Cloud Native Security | 14% | 23 | |
| Kubernetes Cluster Component Security | 22% | 37 | |
| Kubernetes Security Fundamentals | 22% | 42 | |
| Kubernetes Threat Model | 16% | 29 | |
| Platform Security | 16% | 31 | |
| Compliance and Security Frameworks | 10% | 18 | |

### CKA

| Competency | Covered by | Open |
|---|---|---|
| **Cluster Architecture, Installation and Configuration (25%)** | | |
| Manage RBAC | `rbac/forbidden-settings`, `rbac/wrong-target`, `rbac/account-for-the-reporter` | |
| Prepare infrastructure, kubeadm, cluster lifecycle, HA control plane | `scheduling/drain-for-maintenance` (a node taken out of service past a disruption budget), `control-plane/snapshot-of-etcd` (a snapshot with etcd's own tools), `control-plane/restore-etcd-snapshot` (restoring a deleted Secret from `/var/lib/etcd/ledger-backup.db` via `etcdutl` into a new data directory and updating `etcd.yaml`), `control-plane/ha-control-plane` (repairing a degraded `kube-controller-manager` static pod on `control-plane3` in a three-node HA control plane via `sev shell --node`) | kubeadm installs and upgrades *(runtime: VM)* |
| Helm and Kustomize | `workloads/install-with-helm` (installing a staged Helm chart with custom value overrides and verified release ownership), `workloads/kustomize-prod-overlay` (building a Kustomize production overlay with `namePrefix`, labels, memory patch and hashed `configMapGenerator`) | |
| Extension interfaces, CRDs and operators | `extensions/schedule-a-report` (a custom resource, from what the API says of its definition), `extensions/never-scheduled` (an operator that is refused the status subresource of its own kind), `extensions/install-the-operator` (an operator installed and configured from its staged manifests, reconciling a custom resource) | |
| **Workloads and Scheduling (15%)** | | |
| ConfigMaps and Secrets | `config/missing-key`, `config/stale-environment`, `tls/stale-bundle`, `config/password-in-the-spec`, `config/key-as-a-file` | |
| Rolling updates and rollbacks | `workloads/stuck-rollout`, `workloads/canary-by-replicas`, `workloads/rolling-without-a-dip` | |
| Robust, self-healing deployments | `probes/restart-when-stuck` | |
| Autoscaling | `resources/hpa-not-scaling` (diagnosing missing CPU requests and `maxReplicas: 1` so `HorizontalPodAutoscaler` reads live `metrics-server` CPU metrics and scales under load) | |
| Admission and scheduling | `resources/over-quota`, `workloads/agent-on-every-node` (a toleration for the control plane's taint, on three nodes), `scheduling/nowhere-to-run` (a Pending pod between an affinity and a taint), `scheduling/drain-for-maintenance`, `scheduling/two-and-two` (a topology spread constraint that holds through a rollout), `scheduling/first-in-line` (a PriorityClass, and preemption for it), `scheduling/fast-disks-only` (a required node affinity with an expression a nodeSelector cannot say) | |
| **Servicing and Networking (20%)** | | |
| Pod connectivity, Services and endpoints | `networking/no-endpoints`, `dns/node-resolver`, `networking/service-for-the-api`, `networking/node-port-for-the-partner`, `networking/stay-on-the-node`, `networking/preserve-client-ip` (`externalTrafficPolicy: Local` and source IP preservation), `networking/expose-with-ip-pool` (`LoadBalancer` Service backed by Cilium LB-IPAM and L2 Announcements) | |
| Network Policies | `networking/default-deny-dns`, `networking/archive-ingress`, `networking/pod-cidr-split` (`ipBlock` excluding a node's `/24` PodCIDR), `security/block-node-metadata` (egress `ipBlock` excluding `169.254.169.254/32` while keeping DNS and cluster traffic working) | |
| CoreDNS | `dns/stub-zone-nowhere` | |
| Gateway API | `gateway/expose-the-api`, `gateway/route-not-allowed`, `gateway/backend-not-permitted`, `gateway/canary-by-weight`, `gateway/https-listener`, `gateway/paths-and-headers`, `gateway/moved-and-marked`, `gateway/match-and-mirror`, `gateway/expired-certificate`, `gateway/ingress-to-gateway` (a legacy Ingress with TLS and Prefix/Exact rules migrated to Gateway API) | |
| Ingress | `networking/ingress-tls` (NGINX Ingress controller v5.8.1 with `IngressClass`, TLS termination and host/path routing) | |
| **Storage (10%)** | | |
| PVs and PVCs | `storage/unbound-claim`, `storage/claim-for-the-journal`, `storage/volume-by-hand` (a volume made by hand, Retain, a claim bound to it by name), `storage/class-that-keeps` (a StorageClass and dynamic provisioning through it), `storage/expand-a-claim` (enabling `allowVolumeExpansion` and expanding a live CSI-backed PVC in place from `1Gi` to `5Gi`) | |
| **Troubleshooting (30%)** | | |
| Services and networking | `networking/latency-left-behind`, `networking/one-in-three`, `probes/healthy-but-not-ready`, `networking/packet-path-debug` (tracing and removing a stray node `iptables` `FORWARD` rule via `kubectl debug node`) | |
| Application failures, output streams | `resources/oom-every-minute`, `workloads/scheduled-pod-kill`, `config/missing-key`, `workloads/stuck-rollout`, `workloads/debug-a-pod` (inspecting a shellless running container in place with `kubectl debug`) | |
| Clusters, nodes and cluster components | `control-plane/pending-forever` (the scheduler's static pod manifest), `control-plane/restore-etcd-snapshot` (restoring etcd from `/var/lib/etcd/ledger-backup.db` via `etcdutl` and recovering `kube-apiserver` without recreating deleted objects by hand), `control-plane/broken-kubelet` (repairing a broken kubelet systemd drop-in on a NotReady worker node via `sev shell --node`) | |
| Resource usage | `observability/top-memory-consumer` (identifying a runaway memory consumer among four identical cache Deployments via `kubectl top` and stopping only it), `resources/hpa-not-scaling` (correlating `kubectl top` CPU usage with HPA conditions and events) | |

### CKAD

| Competency | Covered by | Open |
|---|---|---|
| **Application Design and Build (20%)** | | |
| Volumes | `tls/stale-bundle`, `workloads/log-to-stdout`, `storage/claim-for-the-journal` | |
| Workload resources | `workloads/audit-every-minute`, `workloads/reindex-in-parallel`, `workloads/agent-on-every-node` | |
| Multi-container patterns | `workloads/log-to-stdout`, `workloads/settings-before-start` | |
| Container images | `workloads/build-and-push-image` (modifying a staged `Dockerfile`, building and pushing `phoenix-banner:1.4.0` to an in-cluster OCI registry with Kaniko, and deploying a hardened workload from it) | |
| **Application Deployment (20%)** | | |
| Canary and blue/green with primitives | `workloads/canary-by-replicas`, `gateway/canary-by-weight`, `workloads/blue-to-green` | |
| Rolling updates | `workloads/stuck-rollout`, `workloads/rolling-without-a-dip` | |
| Helm, Kustomize | `workloads/install-with-helm` (installing a staged Helm chart with custom value overrides and release Secret verification), `workloads/kustomize-prod-overlay` (building a Kustomize production overlay with `namePrefix`, labels, memory patch and hashed `configMapGenerator`) | |
| **Application Observability and Maintenance (15%)** | | |
| Probes | `probes/healthy-but-not-ready`, `probes/restart-when-stuck` | |
| Container logs | `workloads/log-to-stdout` | |
| API deprecations, debugging | `upgrades/removed-api-versions`, `workloads/debug-a-pod` (attaching an ephemeral container with `kubectl debug`) | |
| **Application Environment, Configuration and Security (25%)** | | |
| ConfigMaps, quotas, ServiceAccounts and RBAC | `config/missing-key`, `config/stale-environment`, `resources/over-quota`, `rbac/forbidden-settings`, `rbac/account-for-the-reporter`, `rbac/token-for-one` | |
| Secrets | `config/password-in-the-spec`, `config/key-as-a-file` | |
| SecurityContexts, capabilities | `security/runs-as-root` | |
| Admission control | `security/restricted-namespace` | |
| CRDs and operators | `extensions/schedule-a-report`, `extensions/install-the-operator` (installing and configuring an operator from staged manifests and creating a custom resource for it) | |
| **Services and Networking (20%)** | | |
| Services, NetworkPolicies | `networking/no-endpoints`, `networking/one-in-three`, `networking/default-deny-dns`, `networking/archive-ingress`, `networking/service-for-the-api`, `networking/node-port-for-the-partner` | |
| Ingress | `networking/ingress-tls` (TLS-terminated `networking.k8s.io/v1` Ingress with explicit `ingressClassName` and path routing) | |

### CKS

| Competency | Covered by | Open |
|---|---|---|
| **Cluster Setup (15%)** | | |
| Network policies | `networking/default-deny-dns`, `networking/archive-ingress`, `networking/clusterwide-policy-tier` (cluster-wide explicit deny policy overriding tenant allow-all policies), `networking/admin-policy-tiers` (three-tier `AdminNetworkPolicy` Deny/Pass and `BaselineAdminNetworkPolicy` via `kube-network-policies`) | |
| CIS benchmark, Ingress TLS, node metadata, binary verification | `linux/supply-chain/verify-binary-checksum` (offline SHA-256 verification and targeted replacement of a tampered platform binary from a staged release archive), `networking/ingress-tls` (NGINX Ingress controller with CA-verified TLS termination and strict host/path routing), `security/block-node-metadata` (egress `NetworkPolicy` excluding `169.254.169.254/32` while keeping DNS and cluster traffic intact), `security/cis-apiserver-hardening` (remediating CIS `kube-apiserver` anonymous-auth, profiling, authorization-mode, `NodeRestriction` and anonymous RBAC findings) | |
| **Cluster Hardening (15%)** | | |
| RBAC, ServiceAccounts | `rbac/forbidden-settings`, `rbac/wrong-target`, `rbac/account-for-the-reporter` (its own account; no token where none is used), `rbac/token-for-one` (an account that hands out no token, and the one pod that needs one), `security/reduce-host-footprint` (disabling ServiceAccount token automounting alongside host-isolation hardening) | |
| API access, upgrades | `security/cis-apiserver-hardening` (restricting anonymous API access, disabling profiling and removing anonymous ClusterRoleBindings while keeping `Node,RBAC` and `NodeRestriction`) | kubeadm cluster version upgrades *(out of kind runtime scope: requires stopping kubelet and replacing host node binaries)* |
| **System Hardening (10%)** | | |
| seccomp, host footprint, AppArmor | `security/runs-as-root` (the runtime's default profile), `security/profile-on-the-node` (a profile of its own, from the kubelet's seccomp directory), `security/reduce-host-footprint` (removing `hostNetwork`/`hostPID`/`hostIPC`, privileged root, writable `hostPath` and auto-mounted tokens, graded against live `/proc` namespaces and capabilities) | AppArmor *(out of kind runtime scope: `kindest/node` kubelet rejects `appArmorProfile` without host LSM/`securityfs`/`apparmor_parser`, and macOS Docker Desktop LinuxKit lacks AppArmor)* |
| **Minimize Microservice Vulnerabilities (20%)** | | |
| Pod security standards | `security/restricted-namespace` | |
| Secrets | `config/password-in-the-spec`, `config/key-as-a-file`, `security/encrypt-secrets-at-rest` (etcd Secret encryption at rest via `EncryptionConfiguration` and in-place re-encryption verified in etcd) | |
| Isolation, pod-to-pod encryption | `networking/wireguard-between-nodes` (Cilium transparent pod-to-pod and node-to-node WireGuard encryption), `gateway/backend-tls` (Gateway-to-backend TLS certificate verification via `BackendTLSPolicy`), `networking/spire-mutual-auth` (SPIRE 1.15.5 + Cilium 1.20.5 pod-level mutual authentication), `security/sandboxed-runtime-class` (cluster-scoped `RuntimeClass` with containerd handler and admission-injected nodeSelector/toleration) | |
| **Supply Chain Security (20%)** | `supply-chain/only-known-registries` (admission of registries, with a ValidatingAdmissionPolicy), `supply-chain/scan-running-images` (live Trivy CVE scanning of digest-pinned Deployments via `wren-scanner` and targeted remediation), `linux/supply-chain/harden-release-artifacts` (offline `trivy config` static analysis and hardening of a Dockerfile and Deployment manifest), `linux/supply-chain/verify-signatures-and-sbom` (offline Cosign blob signature verification and Trivy SPDX JSON SBOM generation) | |
| **Monitoring, Logging and Runtime Security (20%)** | | |
| Detecting threats in the network | `observability/one-of-five`, `observability/http-flows` (Hubble L7 HTTP flow visibility and dropped requests), `observability/export-hubble-flows` (persistent JSON export of dropped flows filtered by namespace) | |
| Behavioural analytics, audit logs, immutable containers | `security/runs-as-root` (a read-only root filesystem with scratch space that dies with the pod), `security/runtime-threat-falco` (Falco 0.45.2 `modern_ebpf` syscall alerts identifying a compromised worker opening `/etc/shadow`), `security/apiserver-audit-log` (`kube-apiserver` `audit.k8s.io/v1` policy and JSON audit log recording Secrets at `RequestResponse`, Pods at `Metadata` and suppressing ConfigMaps) | |

### CKNE

| Competency | Covered by | Open |
|---|---|---|
| **Core Infrastructure and CNI (15%)** | | |
| Pod connectivity (DNS, pod-to-pod) | `dns/node-resolver` | |
| CNI plugins, IPAM and pod CIDRs, multi-interface pods | `networking/pod-cidr-split` (Cilium Kubernetes IPAM, per-node `/24` PodCIDRs and `ipBlock` exclusion on a three-node cluster), `networking/multi-interface-pod` (Multus thin CNI `NetworkAttachmentDefinition` attaching secondary `net1` with `ptp` + `host-local`) | |
| iptables, ip, tcpdump | `networking/packet-path-debug` (node packet-path debugging with `ip`, `ss` and `iptables` via `kubectl debug node`) | |
| **Service Networking and DNS (25%)** | | |
| L4 Services, service traffic | `networking/no-endpoints`, `networking/one-in-three`, `networking/latency-left-behind`, `networking/service-for-the-api` (session affinity), `networking/node-port-for-the-partner`, `networking/stay-on-the-node` (internalTrafficPolicy), `networking/preserve-client-ip` (externalTrafficPolicy and source addresses) | |
| CoreDNS | `dns/stub-zone-nowhere`, `networking/clusterset-discovery` (`clusterset.local` DNS forwarding and Multi-Cluster Services discovery) | |
| Pod endpoint availability | `probes/healthy-but-not-ready` | |
| kube-proxy and CNI alternatives | `networking/kube-proxy-nftables` (migrating `kube-proxy` from `iptables` to `nftables` mode and verifying kernel nftables rules and live traffic) | |
| Gateway API (Gateway, HTTPRoutes) | `gateway/expose-the-api`, `gateway/route-not-allowed`, `gateway/backend-not-permitted`, `gateway/canary-by-weight`, `gateway/paths-and-headers` (path and method matches, a URL rewrite, a request header), `gateway/moved-and-marked` (a redirect, a response header), `gateway/match-and-mirror` (header and query matches, traffic mirroring), `gateway/ingress-to-gateway` (a legacy Ingress with TLS and Prefix/Exact rules migrated to Gateway API) | |
| **Advanced Traffic Management (20%)** | `networking/egress-gateway` (CiliumEgressGatewayPolicy on a three-node cluster), `networking/expose-with-ip-pool` (routing to expose networks via Cilium LB-IPAM and L2 Announcements), `networking/clusterset-discovery` (cross-cluster service discovery with the Multi-Cluster Services API `ServiceExport`/`ServiceImport` and `clusterset.local`), `gateway/llm-inference-routing` (Gateway API Inference Extension `InferencePool`, header-tiered `HTTPRoute` and `RateLimitPolicy` for LLM traffic) | |
| **Network Security and Policy (25%)** | | |
| Network Policies | `networking/default-deny-dns`, `networking/archive-ingress`, `networking/get-hostname-only` (CiliumNetworkPolicy with HTTP rules), `networking/egress-by-domain` (CiliumNetworkPolicy with `toFQDNs` and DNS L7 visibility), `networking/clusterwide-policy-tier` (cluster-wide deny tier via CiliumClusterwideNetworkPolicy overriding tenant policies), `networking/admin-policy-tiers` (three-tier `AdminNetworkPolicy` Deny/Pass + `BaselineAdminNetworkPolicy` via `kube-network-policies`) | |
| TLS certificates for the Gateway API | `gateway/https-listener`, `gateway/certificate-next-door` (a certificate in another namespace, and the ReferenceGrant for it), `gateway/expired-certificate` (an expired TLS Secret replaced from a staged renewal) | |
| Node and pod encryption, pod-level authentication | `networking/wireguard-between-nodes` (Cilium transparent pod-to-pod and node-to-node WireGuard encryption on a three-node cluster), `gateway/backend-tls` (end-to-end TLS and backend certificate verification via Gateway API `BackendTLSPolicy`), `networking/spire-mutual-auth` (SPIRE 1.15.5 + Cilium 1.20.5 mutual authentication) | |
| **Observability (15%)** | | |
| Auditing traffic with logs | `observability/one-of-five` (Hubble flows and verdicts), `observability/http-flows` (HTTP-level flows and verdicts via L7 CiliumNetworkPolicy), `observability/export-hubble-flows` (static JSON flow export with verdict and namespace allowlist) | |
| Metrics, tracing | `observability/hubble-metrics` (Hubble Prometheus metrics server with `dns`, `drop`, `tcp` and `flow` plugins and namespace context), `observability/trace-through-the-edge` (end-to-end W3C `traceparent` propagation and OTLP/gRPC span export via `NginxProxy` and `ObservabilityPolicy` to an OpenTelemetry Collector) | |

## What the open items need

In the order they unblock the most curriculum weight:

1. **More build tasks.** The `task` type exists and sixty-seven scenarios
   use it. Every competency in the tables above that can run on the current
   kind runtime now has coverage (CKAD and CKNE have zero open items across
   all domains); the remaining "Open" items need a full Linux VM runtime
   (AppArmor and `kubeadm` installs/upgrades). The
   longer-term target remains two exercises per competency, one repair and one
   build, so that each is rehearsed from both directions.
2. **A node shell (shipped) and a full Linux VM runtime (open).**
   `sev shell --node <node>` now attaches directly to a session's kind node
   container (strictly scoped to `kind get nodes --name $SEV_CLUSTER`, with
   transcript recording), unblocking both `control-plane/broken-kubelet` (a
   stopped kubelet on a NotReady worker node) and
   `control-plane/ha-control-plane` (a three-node HA control plane). Two
   topics remain intentionally out of scope for the kind runtime and require a
   full Linux VM runtime instead:
   **AppArmor** (`kindest/node:v1.37.0` does not mount `securityfs` or
   ship `apparmor_parser`, its kubelet rejects
   `securityContext.appArmorProfile` with `Cannot enforce AppArmor:
   AppArmor is not enabled on the host`, and macOS Docker Desktop's
   LinuxKit VM lacks AppArmor LSM) and **kubeadm installs and cluster version
   upgrades** (which require replacing host node binaries and running full
   `kubeadm` lifecycle workflows outside `sev`'s pinned single-image kind
   design). More than one node needs nothing new: a `cluster.yaml`
   may list workers (`workloads/agent-on-every-node` runs on a control
   plane and two of them) or multiple control-plane nodes
   (`control-plane/ha-control-plane`); the `scheduling` topic,
   `networking/stay-on-the-node`, `networking/preserve-client-ip`,
   `networking/pod-cidr-split`, `networking/egress-gateway`,
   `networking/expose-with-ip-pool`,
   `networking/wireguard-between-nodes` and
   `security/sandboxed-runtime-class` are built on that. What needs the node's files
   or netfilter tables while its kubelet stays running can also be reached
   through a pod that names its node itself and mounts the
   directory (`control-plane/pending-forever`,
   `control-plane/restore-etcd-snapshot`,
   `security/encrypt-secrets-at-rest`, `security/apiserver-audit-log` and
   `security/cis-apiserver-hardening` edit static pod manifests and
   control-plane configs that way; `networking/packet-path-debug` inspects node `iptables` through `kubectl debug node`).
3. **More vendored add-ons.** The first one is in:
   `scenarios/k8s/_addons/gateway-api` holds Gateway API v1.7.0 and NGINX
   Gateway Fabric v2.9.1 once, and the `gateway` scenarios plus
   `observability/trace-through-the-edge` install it
   from there ("Add-ons" in `spec/scenario-format.md`). The second is
   `scenarios/k8s/_addons/cilium`: Cilium 1.20.5 with Hubble, rendered
   from the released chart by a script that CI re-runs and compares. Thirteen
   scenarios use it so far, including multi-node egress gateways,
   LB-IPAM/L2 Announcements, WireGuard pod and node encryption, SPIRE
   mutual authentication (`networking/spire-mutual-auth`) and node
   metadata egress protection (`security/block-node-metadata`). The third is
   `scenarios/k8s/_addons/metrics-server`: Metrics Server v0.9.1, shared by
   `resources/hpa-not-scaling` and `observability/top-memory-consumer` for
   live HPA scaling and `kubectl top` resource metrics. NGINX Gateway
   Fabric's Gateway API Inference Extension is already exercised in
   `gateway/llm-inference-routing`, `AdminNetworkPolicy` /
   `BaselineAdminNetworkPolicy` tiers are exercised with
   `kube-network-policies` in `networking/admin-policy-tiers`, NGINX
   Ingress controller v5.8.1 is exercised in `networking/ingress-tls`,
   Trivy and Cosign are exercised in the supply-chain suite
   (`supply-chain/scan-running-images`,
   `linux/supply-chain/harden-release-artifacts`,
   `linux/supply-chain/verify-signatures-and-sbom`), and Falco 0.45.2
   (`modern_ebpf`) is exercised in `security/runtime-threat-falco`. Still
   optional, in the same form: kube-bench (while CIS API server hardening is
   exercised directly in `security/cis-apiserver-hardening`).
4. **Larger question banks.** Both banks hold 180 questions (KCNA and
   KCSA), three full papers of sixty each, covering the open topics in the
   tables above, including pages outside the Kubernetes documentation
   (containerd, CRI-O, OCI, the CNCF glossary, FinOps, Gateway API
   personas, OpenTelemetry, Argo CD, Flux, Helm and Prometheus for KCNA;
   the 4Cs, CIS Benchmark, Trivy, Sigstore and Cosign, Falco, NIST
   SP 800-190 and CSF 2.0, PCI DSS and MITRE ATT&CK for Containers for
   KCSA). The real exams draw from a larger pool, so deeper coverage per
   domain remains open; every new question is still checked against the
   page it cites.
5. **Mock sittings closer to the exam.** `sev mock --short` now prefers
   `<= 15m` scenarios while preserving domain weights, `sev mock next` steps
   directly from one passed scenario to the next unpassed item, and cluster
   provisioning time during `sev start` / `sev mock next` is automatically
   credited back to the sitting clock. Sharing one pre-warmed cluster across
   several tasks remains open to further eliminate cluster startup waits
   between questions.
