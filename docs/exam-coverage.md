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
hands-on exams, the wrong one for the two multiple-choice exams, and it
said nothing about which part of which curriculum a scenario rehearses.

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
real exams ask you to build things from an empty namespace far more often
than to repair them. 100% readiness means: nothing here is left to learn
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
| Kubernetes Fundamentals | 44% | 9 | API objects and kubectl basics, Jobs and CronJobs, labels and selectors, container image basics |
| Container Orchestration | 28% | 7 | Ingress and Gateway API, DNS, ServiceAccounts, events as a troubleshooting tool, StorageClasses |
| Cloud Native Application Delivery | 16% | 3 | GitOps, Helm and Kustomize, CI/CD |
| Cloud Native Architecture | 12% | 2 | traces and logs, autoscaling variants, serverless, CNCF project maturity and governance |

### KCSA

| Domain | Weight | Questions | Open |
|---|---|---|---|
| Overview of Cloud Native Security | 14% | 3 | the 4Cs, cloud provider and infrastructure security |
| Kubernetes Cluster Component Security | 22% | 5 | controller manager, scheduler, kube-proxy, container networking, client security, storage |
| Kubernetes Security Fundamentals | 22% | 5 | authentication methods, isolation and segmentation |
| Kubernetes Threat Model | 16% | 3 | trust boundaries, persistence, attacker on the network |
| Platform Security | 16% | 2 | image signing, service mesh, observability, connectivity |
| Compliance and Security Frameworks | 10% | 2 | supply chain compliance (SLSA, SBOM), automation and tooling |

### CKA

| Competency | Covered by | Open |
|---|---|---|
| **Cluster Architecture, Installation and Configuration (25%)** | | |
| Manage RBAC | `rbac/forbidden-settings`, `rbac/wrong-target` | |
| Prepare infrastructure, kubeadm, cluster lifecycle, HA control plane | | all of it *(runtime: multi-node, node shell)* |
| Helm and Kustomize | | install a component from a chart; an overlay |
| Extension interfaces, CRDs and operators | | a CRD with a controller that is not reconciling |
| **Workloads and Scheduling (15%)** | | |
| ConfigMaps and Secrets | `config/missing-key`, `config/stale-environment`, `tls/stale-bundle` | |
| Rolling updates and rollbacks | | a stuck rollout to undo |
| Autoscaling | | an HPA that never scales *(needs metrics-server)* |
| Admission and scheduling | `resources/over-quota` | taints, affinity, a Pending pod *(runtime: multi-node)* |
| **Servicing and Networking (20%)** | | |
| Pod connectivity, Services and endpoints | `networking/no-endpoints`, `dns/node-resolver` | NodePort, LoadBalancer |
| Network Policies | `networking/default-deny-dns` | ingress isolation between namespaces |
| CoreDNS | `dns/stub-zone-nowhere` | |
| Gateway API, Ingress | | both *(needs a controller)* |
| **Storage (10%)** | | |
| PVs and PVCs | `storage/unbound-claim` | reclaim policies, access modes, dynamic provisioning |
| **Troubleshooting (30%)** | | |
| Services and networking | `networking/latency-left-behind`, `networking/one-in-three`, `probes/healthy-but-not-ready` | |
| Application failures, output streams | `resources/oom-every-minute`, `workloads/scheduled-pod-kill`, `config/missing-key` | |
| Clusters, nodes and cluster components | | a broken kubelet, a broken static pod manifest, etcd backup and restore *(runtime: node shell)* |
| Resource usage | | `kubectl top` *(needs metrics-server)* |

### CKAD

| Competency | Covered by | Open |
|---|---|---|
| **Application Design and Build (20%)** | | |
| Volumes | `tls/stale-bundle` | |
| Images, workload resources, multi-container patterns | | a CronJob, a sidecar, an init container; image builds *(runtime: registry)* |
| **Application Deployment (20%)** | | all of it: blue/green and canary, rolling updates, Helm, Kustomize |
| **Application Observability and Maintenance (15%)** | | |
| Probes | `probes/healthy-but-not-ready` | |
| API deprecations, logs, debugging | | a manifest on a removed API version; `kubectl debug` |
| **Application Environment, Configuration and Security (25%)** | | |
| ConfigMaps, quotas, ServiceAccounts and RBAC | `config/missing-key`, `config/stale-environment`, `resources/over-quota`, `rbac/forbidden-settings` | |
| Secrets, SecurityContexts, CRDs | | each |
| **Services and Networking (20%)** | | |
| Services, NetworkPolicies | `networking/no-endpoints`, `networking/one-in-three`, `networking/default-deny-dns` | |
| Ingress | | *(needs a controller)* |

### CKS

| Competency | Covered by | Open |
|---|---|---|
| **Cluster Setup (15%)** | | |
| Network policies | `networking/default-deny-dns` | |
| CIS benchmark, Ingress TLS, node metadata, binary verification | | each *(kube-bench and an ingress controller; runtime: node shell)* |
| **Cluster Hardening (15%)** | | |
| RBAC, ServiceAccounts | `rbac/forbidden-settings`, `rbac/wrong-target` | automounted tokens |
| API access, upgrades | | *(runtime: node shell)* |
| **System Hardening (10%)** | | all of it: AppArmor, seccomp, host footprint *(runtime: node shell)* |
| **Minimize Microservice Vulnerabilities (20%)** | | all of it: Pod Security Admission, Secrets at rest, RuntimeClass, pod-to-pod encryption |
| **Supply Chain Security (20%)** | | all of it: image scanning, signatures, SBOM, static analysis, admission of registries |
| **Monitoring, Logging and Runtime Security (20%)** | | all of it: Falco, audit policy, immutable containers |

### CKNE

| Competency | Covered by | Open |
|---|---|---|
| **Core Infrastructure and CNI (15%)** | | |
| Pod connectivity (DNS, pod-to-pod) | `dns/node-resolver` | |
| CNI plugins, IPAM and pod CIDRs, multi-interface pods | | each *(runtime: cluster without the default CNI)* |
| iptables, ip, tcpdump | | *(runtime: node shell)* |
| **Service Networking and DNS (25%)** | | |
| L4 Services, service traffic | `networking/no-endpoints`, `networking/one-in-three`, `networking/latency-left-behind` | traffic policies, session affinity |
| CoreDNS | `dns/stub-zone-nowhere` | |
| Pod endpoint availability | `probes/healthy-but-not-ready` | |
| kube-proxy and CNI alternatives | | kube-proxy modes *(runtime: node shell)* |
| Gateway API | | Gateway and HTTPRoute *(needs a controller)* |
| **Advanced Traffic Management (20%)** | | all of it: routing to expose networks, egress gateways, cross-cluster discovery, LLM traffic |
| **Network Security and Policy (25%)** | | |
| Network Policies | `networking/default-deny-dns` | ingress isolation, policy tiers |
| Encryption, Gateway TLS, pod-level authentication | | each |
| **Observability (15%)** | | all of it: metrics, tracing, flow logs |

## What the open items need

In the order they unblock the most curriculum weight:

1. **A `task` scenario type.** The hands-on exams mostly say "create",
   not "repair". The contract already fits (check fails on the empty
   state, the solution builds it, check passes); what is missing is a type
   name, a brief that reads as a task, and checks that grade a built
   object by behaviour.
2. **A node shell and multi-node clusters** for the k8s track: kubeadm
   upgrades, etcd restore, a kubelet that will not start, static pod
   manifests, AppArmor and seccomp profiles, iptables and tcpdump.
   `cluster.yaml` is already a kind configuration; `sev shell --node`
   and the security position on it are the work.
3. **Vendored add-ons**, pinned by digest and installed the way Chaos Mesh
   is today: a Gateway API controller, metrics-server, Cilium with Hubble
   (CKNE traffic management, encryption and observability; CKS pod-to-pod
   encryption), Falco, Trivy and kube-bench.
4. **Larger question banks.** Twenty questions per exam prove the format;
   the real exams draw sixty from a much larger pool.
5. **A timed mock exam**: a playlist of scenarios drawn by domain weight
   under one clock.
