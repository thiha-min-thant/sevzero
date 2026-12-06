# Metrics Server add-on

Vendored Kubernetes Metrics Server (`v1beta1.metrics.k8s.io`) shared by HPA and `kubectl top` scenarios (Apache-2.0).

| File | Contents | Origin |
|---|---|---|
| `00-metrics-server.yaml` | Metrics Server v0.9.1: ServiceAccount, RBAC, Service, Deployment in `kube-system`, `APIService/v1beta1.metrics.k8s.io`. | `components.yaml` from [v0.9.1](https://github.com/kubernetes-sigs/metrics-server/releases/tag/v0.9.1), verbatim below provenance header. sha256: `3c7f57cdbee0f57fb0259a150e8f6d6cb4f29d72d1aa5dce8803151dd6d4c2a1` |
| `install.sh` | `install_metrics_server`: applies manifest, patches for kind kubelet TLS and 15s scrapes, waits for `APIService` and `kubectl top nodes`. | sevzero |

Uses multi-arch (`linux/amd64`, `linux/arm64`) `registry.k8s.io/metrics-server/metrics-server:v0.9.1`. Never hand-edit `00-metrics-server.yaml`. To upgrade, replace it from the new upstream release tag, update the provenance header and checksum here, and run `sev validate` on all scenarios sourcing `install.sh`.

## What a scenario gets

- `Deployment/metrics-server` in `kube-system` with `--kubelet-insecure-tls` (for kind's self-signed kubelet certs) and `--metric-resolution=15s`.
- `APIService/v1beta1.metrics.k8s.io` with `Available=True`.
- Live CPU/memory metrics from `kubectl top nodes` and `kubectl top pods` before `install_metrics_server` returns.

## Usage

`setup.sh` (after defining `k`, `budget`, `mark`, `die`):

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/metrics-server"
[ -f "$ADDON/install.sh" ] || die "the metrics-server add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_metrics_server "$ADDON"
```

Scenarios live at `<root>/k8s/<topic>/<name>`, so `../../_addons` resolves to `<root>/k8s/_addons`. Install takes ~45s of the 5m `setup.sh` budget. `check.sh` treats `Deployment/metrics-server` (`kube-system`) and `APIService/v1beta1.metrics.k8s.io` as collateral.
