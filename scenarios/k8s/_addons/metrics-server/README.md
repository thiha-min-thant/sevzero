# The metrics-server add-on

Scenarios about HorizontalPodAutoscalers and live resource usage (`kubectl top`)
need the Kubernetes Metrics API (`v1beta1.metrics.k8s.io`) in the cluster.
Metrics Server is vendored here once and shared by every scenario that needs it,
instead of being copied into each scenario's `manifests/`.

| File | Contents | Origin |
|---|---|---|
| `00-metrics-server.yaml` | Metrics Server v0.9.1: ServiceAccount, RBAC, Service, Deployment in `kube-system`, and `APIService/v1beta1.metrics.k8s.io` | `components.yaml` of the [v0.9.1 release](https://github.com/kubernetes-sigs/metrics-server/releases/tag/v0.9.1), verbatim below a provenance header. sha256 of the upstream file: `3c7f57cdbee0f57fb0259a150e8f6d6cb4f29d72d1aa5dce8803151dd6d4c2a1` |
| `install.sh` | `install_metrics_server`: applies the manifest, patches the Deployment for kind's self-signed kubelet certificates and 15-second scrapes, and waits for `APIService` availability and live `kubectl top nodes` output | written for sevzero |

Metrics Server is Apache-2.0. The upstream image
`registry.k8s.io/metrics-server/metrics-server:v0.9.1` is multi-arch
(`linux/amd64` and `linux/arm64`). The vendored manifest is never edited by
hand: to move to a new release, replace `00-metrics-server.yaml` from the new
upstream release tag, update the provenance header and checksum here, and run
`sev validate` for every scenario that sources `install.sh`.

## What a scenario gets

- `Deployment/metrics-server` running in `kube-system` with
  `--kubelet-insecure-tls` (required for kind's self-signed kubelet
  certificates) and `--metric-resolution=15s` (so HPA evaluations and
  `kubectl top` converge quickly).
- `APIService/v1beta1.metrics.k8s.io` reporting `Available=True`.
- Live CPU and memory metrics available from `kubectl top nodes` and
  `kubectl top pods` before `install_metrics_server` returns.

## Using it from a scenario

`setup.sh`, after it has defined `k`, `budget`, `mark` and `die`:

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/metrics-server"
[ -f "$ADDON/install.sh" ] || die "the metrics-server add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_metrics_server "$ADDON"
```

The path works because a scenario's directory is always
`<root>/k8s/<topic>/<name>`, so `../../_addons` is `<root>/k8s/_addons`. A
scenario copied out of the tree on its own loses the add-on and its setup
says so. `check.sh` treats `metrics-server` as collateral: a scenario fails if
`Deployment/metrics-server` in `kube-system` or
`APIService/v1beta1.metrics.k8s.io` is gone or unhealthy.

The install takes about 45 seconds of the five minutes a k8s `setup.sh` has.
