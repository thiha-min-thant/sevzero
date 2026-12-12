# Scenario catalog

158 scenarios across 28 topics:

- **62 `fix`** — diagnose and repair a broken environment.
- **87 `task`** — build or configure a target state from a healthy baseline.
- **5 `ctf`** — recover a flag and submit it with `sev check --flag` without breaking the environment.
- **4 `guided`** — step-by-step beginner walkthroughs with live progress checkpoints.

Scenarios are grouped by failure domain, not by tool. Runtime faults (latency, packet loss, pod kills, CPU/memory pressure, clock skew, I/O errors) use real chaos injectors (`stress-ng`, `toxiproxy`, `libfaketime`, `libfiu`, Chaos Mesh, chaoskube); see [docs/chaos-engineering.md](chaos-engineering.md). Every `sev check` grades live behavior and rejects shortcuts (`chmod 777`, `cluster-admin`, deleting evidence, pausing chaos, editing the app instead of the platform); see [spec/scenario-format.md](../spec/scenario-format.md#types).

## Shared Kubernetes add-ons

- **Gateway API & NGINX Gateway Fabric** ([`scenarios/k8s/_addons/gateway-api`](../scenarios/k8s/_addons/gateway-api/README.md)): Gateway API v1.7.0 + NGINX Gateway Fabric v2.9.1 (`GatewayClass` `nginx`), used by all 13 `k8s/gateway/*` scenarios and `k8s/observability/trace-through-the-edge`.
- **Cilium & Hubble** ([`scenarios/k8s/_addons/cilium`](../scenarios/k8s/_addons/cilium/README.md)): Cilium 1.20 with Hubble replacing kind's default CNI (~400 MiB initial pull, ~2 min startup), used by 13 scenarios: `k8s/observability/export-hubble-flows`, `k8s/observability/http-flows`, `k8s/observability/hubble-metrics`, `k8s/observability/one-of-five`, `k8s/networking/clusterwide-policy-tier`, `k8s/networking/egress-by-domain`, `k8s/networking/egress-gateway`, `k8s/networking/expose-with-ip-pool`, `k8s/networking/get-hostname-only`, `k8s/networking/pod-cidr-split`, `k8s/networking/spire-mutual-auth`, `k8s/networking/wireguard-between-nodes`, and `k8s/security/block-node-metadata`.
- **Metrics Server** ([`scenarios/k8s/_addons/metrics-server`](../scenarios/k8s/_addons/metrics-server/README.md)): Metrics Server v0.9.1 (`v1beta1.metrics.k8s.io`), used by `k8s/observability/top-memory-consumer`, `k8s/resources/build-an-autoscaler`, and `k8s/resources/hpa-not-scaling`.
- **Chaos Mesh** ([`scenarios/k8s/_addons/chaos-mesh`](../scenarios/k8s/_addons/chaos-mesh/README.md)): Chaos Mesh v2.8.4 + `kube-webhook-certgen` v1.6.9, used by `k8s/networking/latency-left-behind`, `k8s/resources/oom-every-minute`, and `k8s/workloads/scheduled-pod-kill`.

## Extra host tools

Most Kubernetes scenarios need only `kind`, `kubectl`, and `bash` 3.2+ (`jq` is not needed):

- **`openssl`** (macOS LibreSSL works): required by 7 TLS scenarios that mint host certificates — `k8s/tls/stale-bundle`, `k8s/gateway/https-listener`, `k8s/gateway/certificate-next-door`, `k8s/gateway/expired-certificate`, `k8s/gateway/ingress-to-gateway`, `k8s/gateway/backend-tls`, and `k8s/networking/ingress-tls`.
- **`helm`**: required on `PATH` for `k8s/workloads/install-with-helm` (trainee shell and `solution.sh`; `setup.sh` and `check.sh` use `kubectl` only).

## All 158 scenarios

`sev list` prints scenarios in this order (filter by exam with `sev list --exam <exam>`).

| Scenario | Type | Level | Time | Summary |
|---|---|---|---|---|
| `k8s/config/key-as-a-file` | task | intermediate | 12m | Mount one key of a Secret as a restricted file in its own directory without exposing the Secret in env vars. |
| `k8s/config/missing-key` | fix | beginner | 15m | Fix a Deployment container that fails to start because it references a missing ConfigMap key. |
| `k8s/config/password-in-the-spec` | task | beginner | 10m | Move a plaintext database password out of a Deployment pod template into a Secret and reference it there. |
| `k8s/config/stale-environment` | ctf | intermediate | 20m | Recover a rotated ConfigMap token that exists only in the environment of a running pod without restarting it. |
| `k8s/control-plane/broken-kubelet` | fix | intermediate | 20m | Attach via `sev shell --node worker` and fix the broken `--config` flag in `10-kubeadm.conf` to restore kubelet. |
| `k8s/control-plane/ha-control-plane` | fix | advanced | 20m | Attach via `sev shell --node control-plane3` and repair `kube-controller-manager`'s static pod manifest to restore the 3-node HA control plane. |
| `k8s/control-plane/pending-forever` | fix | intermediate | 20m | Repair the scheduler's static pod manifest on the node where a missing file flag causes it to exit at startup. |
| `k8s/control-plane/restore-etcd-snapshot` | fix | advanced | 20m | Restore etcd from `/var/lib/etcd/ledger-backup.db` with `etcdutl` into a new data directory and update `etcd.yaml` to recover `Secret/ledger-vault-key`. |
| `k8s/control-plane/snapshot-of-etcd` | task | intermediate | 12m | Take a verified etcd snapshot from inside the etcd pod using its configured endpoint and TLS certificates. |
| `k8s/dns/build-custom-dns-pod` | task | beginner | 15m | Custom DNS configuration on a pod (`dnsPolicy: None`, custom `dnsConfig` nameservers, search domain, and `ndots: 2`). |
| `k8s/dns/node-resolver` | fix | beginner | 15m | Fix a pod's DNS policy so it resolves cluster service names instead of using the node resolver. |
| `k8s/dns/partner-host-in-coredns` | task | intermediate | 15m | Add a `hosts` entry with `fallthrough` for `ledger-partner.internal` and a `rewrite name` rule for `*.ledger.test` in CoreDNS without breaking cluster DNS. |
| `k8s/dns/stub-zone-nowhere` | fix | intermediate | 25m | Update CoreDNS's `partner.internal` forward target to the platform resolver's current address instead of hardcoding records. |
| `k8s/extensions/install-the-operator` | task | intermediate | 15m | Install an operator's CRD, least-privilege RBAC, and Deployment from a ConfigMap to watch `ledger` and reconcile an `ArchiveRule`. |
| `k8s/extensions/never-scheduled` | fix | intermediate | 15m | Grant an operator's Role least-privilege access to its custom resource `status` subresource so reconciliation succeeds. |
| `k8s/extensions/schedule-a-report` | task | beginner | 8m | Inspect the `ReportSchedule` CRD schema from the API and create a valid second object with schedule, format, owner, and retention. |
| `k8s/gateway/backend-not-permitted` | fix | intermediate | 15m | Add a narrowly scoped `ReferenceGrant` in the target namespace so a cross-namespace HTTPRoute can reach its Service. |
| `k8s/gateway/backend-tls` | task | intermediate | 12m | Create a `BackendTLSPolicy` verifying `api-backend.ledger.internal` against ConfigMap `ledger-backend-ca` without editing the Gateway or workloads. |
| `k8s/gateway/canary-by-weight` | task | intermediate | 12m | Update an HTTPRoute so a specific header routes to the canary while all other traffic splits 90/10 without editing other objects. |
| `k8s/gateway/certificate-next-door` | fix | intermediate | 15m | Add a `ReferenceGrant` in the Secret's namespace so the Gateway HTTPS listener can reference the moved TLS Secret in place. |
| `k8s/gateway/expired-certificate` | fix | intermediate | 15m | Replace an expired Gateway listener TLS Secret in place with the PKI team's staged renewal without editing the Gateway. |
| `k8s/gateway/expose-the-api` | task | intermediate | 12m | Publish a Service through Gateway API with an HTTP listener and an HTTPRoute for one host that returns 404 for other hosts. |
| `k8s/gateway/https-listener` | task | intermediate | 12m | Add a port-443 HTTPS listener to an existing Gateway using the issued TLS certificate verified against the internal CA. |
| `k8s/gateway/ingress-to-gateway` | task | intermediate | 15m | Migrate a legacy TLS Ingress with mixed Prefix and Exact paths to a Gateway and HTTPRoute while leaving the Ingress untouched. |
| `k8s/gateway/llm-inference-routing` | task | advanced | 15m | Create `InferencePool` `phoenix-llm-large` (`FailOpen`), an HTTPRoute for `/v1/reasoning` with `X-Model-Tier: large`, and a 429 `RateLimitPolicy`. |
| `k8s/gateway/match-and-mirror` | task | intermediate | 15m | Edit an HTTPRoute to route exact header/query matches to beta, keep default traffic on primary, and mirror default traffic to shadow. |
| `k8s/gateway/moved-and-marked` | task | intermediate | 12m | Edit an HTTPRoute to add a response header on backend responses and return a 301 redirect to another host for one path prefix. |
| `k8s/gateway/paths-and-headers` | task | advanced | 15m | Route `/api` (with an added request header) and `GET /archive` (only GET) to two Services on one host with prefix stripping and 404 otherwise. |
| `k8s/gateway/route-not-allowed` | fix | intermediate | 15m | Label the route's namespace so the shared Gateway listener admits the HTTPRoute without modifying the platform Gateway. |
| `k8s/networking/admin-policy-tiers` | task | intermediate | 15m | Create `AdminNetworkPolicy` `platform-guard` and `BaselineAdminNetworkPolicy` `default` across `ledger` and `gameday` without editing `tenant-allow-all`. |
| `k8s/networking/archive-ingress` | task | intermediate | 12m | Write a NetworkPolicy allowing only `phoenix-web` from namespace `ledger` on port 8080 into the archive. |
| `k8s/networking/broken-ingress-route` | fix | intermediate | 15m | Fix a broken NGINX Ingress backend route so `phoenix-api` responds cleanly again. |
| `k8s/networking/build-readiness-gate` | task | beginner | 15m | Gate Service traffic with an HTTP readiness probe so only ready pods join `EndpointSlice`. |
| `k8s/networking/clusterset-discovery` | task | intermediate | 12m | Export `phoenix-api` via `ServiceExport` so `gameday/phoenix-web` resolves `clusterset.local` while keeping `phoenix-archive` unexported. |
| `k8s/networking/clusterwide-policy-tier` | task | intermediate | 15m | Write a `CiliumClusterwideNetworkPolicy` with explicit deny rules overriding tenant allow-all policies without blocking `wren-ops` or `phoenix-api`. |
| `k8s/networking/default-deny-dns` | fix | intermediate | 20m | Allow egress DNS to cluster DNS only under a default-deny egress NetworkPolicy so `phoenix-web` can resolve and reach `phoenix-api`. |
| `k8s/networking/egress-by-domain` | task | intermediate | 15m | Write a Cilium `toFQDNs` egress policy on `phoenix-reporter` allowing TCP 8080 only to `*.feeds.partner.internal` and DNS to `kube-dns`. |
| `k8s/networking/egress-gateway` | task | intermediate | 15m | Create a `CiliumEgressGatewayPolicy` routing only `ledger/phoenix-reporter` traffic to `198.51.100.50/32` through the `role=egress-gateway` worker. |
| `k8s/networking/expose-with-ip-pool` | task | intermediate | 15m | Create LoadBalancer Service `phoenix-edge`, scoped `CiliumLoadBalancerIPPool` (`198.51.100.240/28`), and `CiliumL2AnnouncementPolicy` on `role=edge` (`eth0`). |
| `k8s/networking/fix-kube-proxy-cidr` | fix | intermediate | 20m | Repair a broken `kube-proxy` configuration blocking new Services and roll `ds/kube-proxy`. |
| `k8s/networking/fix-node-route-drop` | fix | intermediate | 20m | Trace and remove a stray node blackhole route blocking cross-node Service traffic. |
| `k8s/networking/get-hostname-only` | task | intermediate | 15m | Write a Cilium L7 policy admitting only `GET /hostname` from one caller while keeping the pod Ready. |
| `k8s/networking/guided-service-triage` | guided | beginner | 15m | Follow three guided steps to diagnose a zero-endpoint Service selector mismatch, patch the Service in place, and verify live traffic from `phoenix-gateway`. |
| `k8s/networking/ingress-tls` | task | intermediate | 12m | Create NGINX Ingress `phoenix-ingress` with Secret `api-ledger-internal-tls` routing only `/hostname` to `phoenix-api:8080`. |
| `k8s/networking/kube-proxy-nftables` | task | intermediate | 15m | Switch `kube-proxy` from `iptables` to `nftables` mode in `kube-system/cm/kube-proxy`, roll `ds/kube-proxy`, and verify ClusterIP/NodePort traffic. |
| `k8s/networking/latency-left-behind` | fix | intermediate | 25m | Remove a lingering Chaos Mesh `NetworkChaos` injecting 2s latency to `phoenix-api` without pausing it or uninstalling Chaos Mesh. |
| `k8s/networking/multi-interface-pod` | task | intermediate | 15m | Create Multus `NetworkAttachmentDefinition` `ledger-storage-net` (`ptp` + `host-local`, `192.168.50.20-50`) and attach it to `phoenix-web` while keeping `eth0`. |
| `k8s/networking/no-endpoints` | fix | beginner | 15m | Fix a Service selector that fails to match its target pods. |
| `k8s/networking/node-port-for-the-partner` | task | beginner | 8m | Expose `phoenix-api` with a second NodePort Service on port 30080 while leaving the existing ClusterIP Service untouched. |
| `k8s/networking/one-in-three` | fix | intermediate | 20m | Narrow a Service selector so it stops routing traffic to a canary listening on a different port without modifying the canary. |
| `k8s/networking/packet-path-debug` | fix | intermediate | 20m | Trace the node packet path with `ip`, `ss`, and `iptables` and remove only the stray `FORWARD` drop rule blocking `phoenix-web` to `phoenix-api`. |
| `k8s/networking/pod-cidr-split` | task | intermediate | 15m | Write an `ipBlock` NetworkPolicy blocking only pods from the quarantined worker's `/24` PodCIDR from reaching `phoenix-archive`. |
| `k8s/networking/preserve-client-ip` | task | intermediate | 10m | Update a NodePort Service in place so the worker running `phoenix-api` preserves source client IPs and the empty worker stops forwarding. |
| `k8s/networking/service-for-the-api` | task | beginner | 10m | Create a port-80 Service with a named target port selecting only API pods and maintaining client session affinity. |
| `k8s/networking/spire-mutual-auth` | task | intermediate | 15m | Write `CiliumNetworkPolicy` `api-spire-auth` requiring SPIRE mutual authentication on TCP 8080 ingress to `phoenix-api` from `phoenix-web` only. |
| `k8s/networking/stay-on-the-node` | task | intermediate | 10m | Configure a Service so each node's collector routes only to the agent on its own node. |
| `k8s/networking/wireguard-between-nodes` | task | intermediate | 15m | Enable Cilium WireGuard pod-to-pod and node-to-node encryption (`enable-wireguard`, `encrypt-node`) in `cilium-config` and roll `ds/cilium`. |
| `k8s/observability/export-hubble-flows` | task | intermediate | 15m | Configure Cilium's static Hubble exporter in `cilium-config` to write dropped `ledger` flows as JSON to `/var/run/cilium/hubble/events.log` and roll `ds/cilium`. |
| `k8s/observability/http-flows` | task | intermediate | 15m | Write a `CiliumNetworkPolicy` enabling HTTP L7 visibility on port 8080 so Hubble logs allowed `GET /hostname` and `GET /healthz` and 403 drops. |
| `k8s/observability/hubble-metrics` | task | intermediate | 15m | Enable Hubble's Prometheus metrics server (`:9965`) with `dns`, `drop`, `tcp`, and `flow` plugins in `cilium-config` and roll `ds/cilium`. |
| `k8s/observability/one-of-five` | fix | intermediate | 15m | Use Hubble to identify which of five identical pods is hitting a denied retired port and remove only that pod. |
| `k8s/observability/top-memory-consumer` | fix | beginner | 20m | Use `kubectl top` to find the memory-leaking `phoenix-cache-*` Deployment and stop only it, leaving healthy caches and `metrics-server` intact. |
| `k8s/observability/trace-through-the-edge` | task | intermediate | 15m | Configure OTLP/gRPC export to `wren-otel` in `NginxProxy` and create `ObservabilityPolicy` `phoenix-api-tracing` (`ratio: 100`, `context: propagate`). |
| `k8s/probes/broken-liveness-loop` | fix | beginner | 15m | Fix a misconfigured liveness probe path causing `phoenix-api` to restart repeatedly without removing the probe. |
| `k8s/probes/healthy-but-not-ready` | fix | beginner | 15m | Fix a readiness probe targeting the wrong port so a running pod joins its Service endpoints. |
| `k8s/probes/restart-when-stuck` | task | intermediate | 12m | Add startup and liveness probes to a slow-starting importer so kubelet restarts it when wedged but never during startup. |
| `k8s/rbac/account-for-the-reporter` | task | intermediate | 12m | Give the reporting workload a dedicated ServiceAccount with read-only pod access and disable token mounting on its sibling workload. |
| `k8s/rbac/build-least-privilege-role` | task | beginner | 12m | Create a least-privilege Role and RoleBinding granting `wren-reader` read-only access to ConfigMaps in `ledger`. |
| `k8s/rbac/forbidden-settings` | fix | intermediate | 25m | Grant a Deployment's ServiceAccount least-privilege access to read the single ConfigMap it requires. |
| `k8s/rbac/token-for-one` | fix | intermediate | 12m | Re-enable ServiceAccount token automounting in a single pod spec whose shared ServiceAccount disables it by default. |
| `k8s/rbac/wrong-target` | fix | intermediate | 25m | Scope a misconfigured chaoskube deployment and its RBAC to `gameday` so it stops deleting `phoenix-api` pods while continuing to run. |
| `k8s/resources/build-an-autoscaler` | task | intermediate | 15m | Create an `autoscaling/v2` `HorizontalPodAutoscaler` for `phoenix-reporter` (`minReplicas: 2`, `maxReplicas: 5`, 50% CPU target, 120s scale-down stabilization) and verify live scaling. |
| `k8s/resources/build-limit-range` | task | beginner | 12m | Create a `LimitRange` in `ledger` setting default container CPU/memory requests and limits and verify new pods inherit them. |
| `k8s/resources/hpa-not-scaling` | fix | intermediate | 20m | Add the missing `50m` CPU request on `phoenix-api` and raise `phoenix-api-hpa` `maxReplicas` to 4 so autoscaling works under load. |
| `k8s/resources/oom-every-minute` | fix | intermediate | 25m | Remove a Chaos Mesh `Schedule` spawning OOM-exempt `StressChaos` pods that kill `phoenix-api` every minute instead of raising its limit. |
| `k8s/resources/over-quota` | fix | intermediate | 20m | Fix an oversized resource request causing a namespace ResourceQuota to block Deployment pod creation. |
| `k8s/scheduling/drain-for-maintenance` | task | intermediate | 12m | Cordon and drain one of two worker nodes past a PDB and an `emptyDir` pod without dropping calls to the workload. |
| `k8s/scheduling/fast-disks-only` | task | intermediate | 15m | Schedule three replicas off a quarantined worker using a single required node affinity term requiring fast disks and no quarantine label. |
| `k8s/scheduling/first-in-line` | task | intermediate | 12m | Create and assign a custom `PriorityClass` so the scheduler preempts batch pods holding node slots for the pending API pod. |
| `k8s/scheduling/nowhere-to-run` | fix | intermediate | 15m | Add the missing toleration to a pending pod template so it schedules on its targeted tainted node without altering node taints or labels. |
| `k8s/scheduling/two-and-two` | task | advanced | 15m | Add a strict topology spread constraint and roll the Deployment so four replicas split evenly 2-and-2 across two zones. |
| `k8s/security/apiserver-audit-log` | task | intermediate | 15m | Configure `kube-apiserver` with `/etc/kubernetes/audit/policy.yaml` (`ledger` Secrets `RequestResponse`, Pods `Metadata`, ConfigMaps `None`) and log to `/var/log/kubernetes/audit/audit.log`. |
| `k8s/security/apparmor-profile` | task | intermediate | 15m | Load `/etc/apparmor.d/ledger-deny-write` into the host kernel in enforce mode and apply `securityContext.appArmorProfile` (`Localhost`) to `ledger/phoenix-writer` (VM runtime). |
| `k8s/security/block-node-metadata` | task | intermediate | 12m | Create egress NetworkPolicy `deny-metadata-egress` on `phoenix-web` allowing DNS and blocking `169.254.169.254/32` while keeping `phoenix-api` reachable. |
| `k8s/security/build-hardened-pod` | task | beginner | 12m | Deploy a hardened `phoenix-api` pod running as non-root with read-only root filesystem, dropped capabilities, and `RuntimeDefault` seccomp. |
| `k8s/security/cis-apiserver-hardening` | fix | intermediate | 20m | Disable `--anonymous-auth` and `--profiling` on `kube-apiserver` and remove the anonymous ClusterRoleBinding so unauthenticated `/api/*` calls return 401. |
| `k8s/security/encrypt-secrets-at-rest` | task | intermediate | 15m | Configure `kube-apiserver` encryption at rest (`aescbc` or `secretbox` before `identity`) and re-encrypt `ledger/ledger-db-creds` in etcd. |
| `k8s/security/fix-restricted-pod` | fix | intermediate | 15m | Fix a Deployment blocked by `restricted` Pod Security Admission without weakening namespace labels. |
| `k8s/security/profile-on-the-node` | task | intermediate | 10m | Apply an existing node-local seccomp profile from kubelet's seccomp directory to a workload container. |
| `k8s/security/reduce-host-footprint` | fix | intermediate | 20m | Harden `phoenix-agent` in place by removing host namespaces, privilege, and `/etc` `hostPath`, running as uid/gid 10001 with read-only root, dropped caps, and `RuntimeDefault` seccomp. |
| `k8s/security/restricted-namespace` | task | intermediate | 15m | Enforce, warn, and audit the `restricted` Pod Security Standard on a namespace and remediate its non-compliant workload. |
| `k8s/security/runs-as-root` | task | intermediate | 15m | Harden a reporter container to run as uid 10001 with dropped capabilities, no privilege escalation, seccomp, and a read-only root while keeping its heartbeat working. |
| `k8s/security/runtime-threat-falco` | fix | intermediate | 20m | Inspect Falco (`modern_ebpf`) alerts to find which of four `phoenix-worker` Deployments reads `/etc/shadow` and stop only that Deployment. |
| `k8s/security/sandboxed-runtime-class` | task | intermediate | 12m | Create `RuntimeClass` `wren-sandbox` with matching scheduling rules and assign `runtimeClassName` on `phoenix-untrusted` without hardcoding scheduling fields. |
| `k8s/storage/claim-for-the-journal` | task | beginner | 10m | Replace a pod's `emptyDir` journal volume with a PersistentVolumeClaim so journal data survives pod recreation. |
| `k8s/storage/class-that-keeps` | task | intermediate | 12m | Create a `Retain`-policy StorageClass and a PVC provisioned dynamically through it to unblock a waiting pod. |
| `k8s/storage/expand-a-claim` | task | intermediate | 15m | Enable `allowVolumeExpansion` on `StorageClass/ledger-csi` and expand `phoenix-ledger-data` in place from `1Gi` to `5Gi` without losing `/data/ledger.seq`. |
| `k8s/storage/unbound-claim` | fix | intermediate | 20m | Resolve a pending pod blocked by an immutable PVC referencing a non-existent StorageClass. |
| `k8s/storage/volume-by-hand` | task | intermediate | 12m | Create a `manual`-class `hostPath` PersistentVolume (`ReadOnlyMany`, `Retain`), bind a PVC exclusively to it, and mount it read-only to serve the node's `INDEX`. |
| `k8s/supply-chain/only-known-registries` | task | advanced | 15m | Create a `ValidatingAdmissionPolicy` and binding rejecting pods in one namespace whose containers or init containers use unapproved registries. |
| `k8s/supply-chain/scan-running-images` | fix | intermediate | 20m | Scan three digest-pinned Deployments with `wren-scanner`'s Trivy DB for CVE-2024-37371 and update only the vulnerable Deployment to `quay.io/curl/curl:8.22.0`. |
| `k8s/tls/stale-bundle` | fix | intermediate | 25m | Add both old and new root CAs to the reporter's trust ConfigMap and fix its mount so bundle updates propagate without touching the servers. |
| `k8s/upgrades/kubeadm-control-plane-upgrade` | task | advanced | 25m | Upgrade a single-node `kubeadm` control plane, `kubelet`, and `kubectl` in place from Kubernetes `v1.34` to `v1.35` with drain/uncordon and zero workload loss (VM runtime). |
| `k8s/upgrades/removed-api-versions` | task | intermediate | 12m | Update legacy CronJob, PodDisruptionBudget, and Ingress manifests to served API versions and replace the deprecated ingress-class annotation. |
| `k8s/workloads/agent-on-every-node` | task | intermediate | 12m | Replace a single-replica Deployment with a DaemonSet that runs on every node, including the tainted control plane, without removing the taint. |
| `k8s/workloads/audit-every-minute` | task | intermediate | 12m | Create a non-overlapping every-minute CronJob with a 20s deadline, no retries, and history limits of 2 successful and 1 failed jobs. |
| `k8s/workloads/blue-to-green` | task | intermediate | 12m | Deploy a green Deployment beside blue and cut the Service over in place with zero failed requests while leaving blue running. |
| `k8s/workloads/build-and-push-image` | task | intermediate | 20m | Update a staged `Dockerfile` from a ConfigMap (`ENV`, OCI `LABEL`, `USER 10001`, `ENTRYPOINT`), build and push `phoenix-banner:1.4.0` to `wren-registry`, and deploy it in `ledger`. |
| `k8s/workloads/canary-by-replicas` | task | intermediate | 12m | Route roughly 20% of traffic to a canary using a second Deployment selected by the existing Service without modifying the Service or stable Deployment. |
| `k8s/workloads/debug-a-pod` | ctf | intermediate | 15m | Use an ephemeral debug container to recover an init-container receipt from an in-memory volume of a shell-less pod without restarting it. |
| `k8s/workloads/diagnose-crash-logs` | fix | beginner | 15m | Diagnose a startup crash from container logs and supply the missing required environment setting. |
| `k8s/workloads/fix-container-entrypoint` | fix | beginner | 15m | Fix a broken container entrypoint override causing `CrashLoopBackOff`. |
| `k8s/workloads/guided-first-deployment` | guided | beginner | 20m | Follow three guided steps to deploy `phoenix-api`, expose it behind a ClusterIP Service, and scale it to 2 ready replicas. |
| `k8s/workloads/install-with-helm` | task | intermediate | 15m | Extract a staged Helm chart from a ConfigMap and install `phoenix-release` in `ledger` with custom replicas, port, log level, ServiceAccount, and `legacyHook.enabled=false`. |
| `k8s/workloads/kustomize-prod-overlay` | task | intermediate | 15m | Build and apply a Kustomize prod overlay (`namePrefix: prod-`, namespace `ledger`, pod labels, 3 replicas, `128Mi` limit, hashed `configMapGenerator`). |
| `k8s/workloads/log-to-stdout` | task | intermediate | 12m | Add a hardened read-only sidecar container that tails an application's log file to stdout for `kubectl logs`. |
| `k8s/workloads/reindex-in-parallel` | task | intermediate | 12m | Create a Job running 6 completions with parallelism 2, `backoffLimit: 3`, `activeDeadlineSeconds: 150`, and 10-minute TTL cleanup. |
| `k8s/workloads/rolling-without-a-dip` | task | intermediate | 12m | Configure a 4-replica Deployment's rolling update strategy (`maxUnavailable: 0`, `maxSurge: 1`) and roll an update with zero failed calls. |
| `k8s/workloads/scheduled-pod-kill` | fix | intermediate | 25m | Remove a Chaos Mesh `Schedule` in another namespace that spawns `PodChaos` killing `phoenix-api` pods every 30 seconds. |
| `k8s/workloads/settings-before-start` | task | intermediate | 12m | Add an init container that writes a settings file to an `emptyDir` mounted read-only by the main container. |
| `k8s/workloads/stuck-rollout` | fix | beginner | 10m | Roll a Deployment with a broken image back to its previous revision without deleting, pausing, or scaling it. |
| `linux/config/invisible-character` | fix | beginner | 15m | Remove invisible characters from a settings file preventing a worker from resolving `localhost`. |
| `linux/disk/phantom-space` | fix | intermediate | 20m | Reclaim disk space held by an open, deleted log file without restarting the writer process. |
| `linux/dns/name-not-found` | fix | intermediate | 20m | Repair `/etc/nsswitch.conf` so pinned hostnames in `/etc/hosts` resolve again (requires `root` privilege). |
| `linux/files/build-config-links` | task | intermediate | 15m | Create a hard-linked routing table in `v1.5`, point `/etc/ledger/current` at `v1.5`, and reload `phoenix-gateway` via `SIGHUP` without restarting it. |
| `linux/files/build-log-archive` | task | beginner | 15m | Archive only regular `.log` files under `/var/log/phoenix/` into a `0640` gzip tar bundle and extract sorted `ERROR` lines without following symlinks. |
| `linux/files/fix-broken-symlinks` | fix | beginner | 10m | Identify and repair dangling configuration symlinks under `/etc/ledger/active/` without altering intact releases. |
| `linux/files/git-hotfix-release` | task | intermediate | 15m | Merge `hotfix/retry-budget` into `main`, resolve the `service.conf` conflict, create annotated tag `v2.1.1`, and push `main` and the tag to bare `origin`. |
| `linux/files/guided-disk-triage` | guided | beginner | 15m | Follow four guided steps to locate a runaway temporary spool file, verify required Ledger journal state, remove only the spool file, and confirm `phoenix-ledgerd` recovers. |
| `linux/io/flaky-writes` | fix | intermediate | 20m | Restart an exporter without `libfiu`'s `fiu-run` wrapper that is injecting I/O errors into a third of export batches. |
| `linux/io/slowest-endpoints-report` | task | intermediate | 15m | Build a top-5 slowest `phoenix-api` endpoints report (`endpoint`, `count`, `p50_ms`) from plain and `.gz` rotated logs while skipping malformed lines. |
| `linux/kernel/fix-sysctl-override` | fix | beginner | 15m | Fix a persistent `/etc/sysctl.d/` override disabling IPv4 forwarding and reload `sysctl --system` (VM runtime). |
| `linux/kernel/persistent-sysctl-tuning` | task | beginner | 15m | Configure persistent kernel parameters (`net.ipv4.ip_forward`, `net.core.somaxconn`, `vm.swappiness`) in `/etc/sysctl.d/99-ledger-tuning.conf` and apply live via `sysctl --system` (VM runtime). |
| `linux/limits/too-many-shards` | fix | intermediate | 20m | Raise the open-file descriptor limit for a daemon hitting "Too many open files" after shard growth. |
| `linux/load/noisy-neighbour` | fix | intermediate | 20m | Stop a leftover `stress-ng` soak harness permanently without touching `phoenix-api`. |
| `linux/network/harden-sshd-config` | task | beginner | 15m | Harden `sshd` with a drop-in configuration (`/etc/ssh/sshd_config.d/99-ledger.conf`), validate with `sshd -t`, and reload safely (VM runtime). |
| `linux/network/nftables-service-firewall` | task | intermediate | 15m | Configure persistent `nftables` table `inet ledger_fw` in `/etc/nftables.conf`, enable `nftables.service`, allow TCP `8080`, and drop TCP `9090` while keeping both services running (VM runtime). |
| `linux/network/port-nobody-wrote-down` | ctf | intermediate | 20m | Discover a loopback maintenance endpoint's dynamic port and config-file auth header key to retrieve the receipt while leaving the service up. |
| `linux/network/toxic-upstream` | fix | intermediate | 20m | Remove a leftover toxiproxy latency toxic causing settlement timeouts while keeping the proxy layer running. |
| `linux/permissions/read-only-exports` | task | intermediate | 15m | Give the `auditor` account read-only access to current and future nightly exports with access and default ACLs. |
| `linux/permissions/too-open-to-start` | fix | beginner | 15m | Restrict permissions on a world-readable credentials file preventing an API from starting. |
| `linux/process/batch-at-full-priority` | fix | intermediate | 20m | Fix the wrapper that starts the hourly batch at full priority and unbounded descriptors, then replace the running batch with a reduced one. |
| `linux/process/gone-but-not-forgotten` | ctf | intermediate | 20m | Recover a single-use resume token from a deleted checkpoint file still held open by a running process without disturbing it. |
| `linux/process/guided-first-triage` | guided | beginner | 15m | Follow three guided steps to identify a runaway `wren-burn` worker, stop it cleanly, and confirm `phoenix-worker` stays healthy. |
| `linux/process/runaway-logger` | fix | intermediate | 20m | Stop a respawning telemetry agent filling the disk without losing its existing log file. |
| `linux/scheduling/build-systemd-timer` | task | intermediate | 15m | Create and enable a recurring `systemd` timer and oneshot audit service (VM runtime). |
| `linux/scheduling/works-by-hand` | fix | beginner | 15m | Fix a scheduled job that succeeds interactively but fails under the scheduler's minimal environment. |
| `linux/storage/configure-swap-volume` | task | beginner | 15m | Initialize a dedicated 1 GiB attached block device as persistent swap space (`mkswap`, `swapon`, `/etc/fstab`) (VM runtime). |
| `linux/storage/extend-lvm-volume` | task | intermediate | 15m | Initialize an attached 2 GiB disk as an LVM PV, extend `vg_ledger` and `/dev/vg_ledger/lv_archive` to `>= 2 GiB`, and grow its `ext4` filesystem online without data loss (VM runtime). |
| `linux/supply-chain/harden-release-artifacts` | fix | intermediate | 20m | Remediate HIGH/CRITICAL `trivy config` findings, `:latest` tags, and insecure defaults in `phoenix-api`'s `Dockerfile` and `deployment.yaml` without suppressions. |
| `linux/supply-chain/verify-binary-checksum` | fix | beginner | 15m | Verify `/opt/ledger/bin/` against `SHA256SUMS` and replace only the tampered binary from the staged archive with mode `0755`. |
| `linux/supply-chain/verify-signatures-and-sbom` | task | intermediate | 15m | Verify staged archives offline with `cosign verify-blob`, promote valid `.tar` files to `/srv/ledger/approved/`, and generate a Trivy SPDX JSON SBOM. |
| `linux/systemd/failed-service-unit` | fix | intermediate | 15m | Repair a failing `phoenix-worker.service` systemd unit (`EnvironmentFile`, `ExecStart`, `Restart`), enable it at boot, and verify live `journald` heartbeats (VM runtime). |
| `linux/time/three-days-behind` | fix | intermediate | 20m | Remove a preloaded `libfaketime` configuration from a service supervisor's env file that makes a signer reject valid tokens. |
| `linux/tls/missing-intermediate` | fix | intermediate | 20m | Serve the missing intermediate CA certificate alongside the gateway's leaf certificate while keeping the reporter trusting only the root CA. |
| `linux/tls/renewed-not-installed` | fix | intermediate | 20m | Install the PKI team's staged renewal certificate and key in place of the gateway's expired certificate. |
| `linux/tls/rotated-root` | fix | intermediate | 20m | Update the reporter's CA bundle to trust both old and new root CAs during rotation without restarting any service. |
| `linux/tls/served-not-stored` | ctf | intermediate | 20m | Extract a game-day ticket from the certificate subject still served in memory by a running gateway after the disk file was overwritten. |
