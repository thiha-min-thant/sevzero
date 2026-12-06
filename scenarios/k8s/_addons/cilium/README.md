# Cilium add-on

Vendored Cilium CNI shared by scenarios covering Cilium policy kinds and Hubble (Apache-2.0).

| File | Contents | Origin |
|---|---|---|
| `values.yaml` | Minimal Helm values for single-node kind: Cilium, HTTP-aware policy, Hubble (TLS off). | sevzero |
| `render.sh` | Renders `10-cilium.yaml` from the pinned chart and `values.yaml` (`--check` verifies drift). | sevzero |
| `10-cilium.yaml` | Cilium 1.20.5 agent, proxy, operator, RBAC, and config (rendered for Kubernetes v1.37.0). Never hand-edited. | `helm template` of `cilium-1.20.5.tgz` (sha256 `0c7592eb75179ecf46dd3ec22145916f0164c4401214ea15afb5b230b1d11a21`, [cilium/charts](https://github.com/cilium/charts) @ `fcb6f96cc96bc6de68fa2e02fb5cbb5f1b4b700b`) |
| `install.sh` | `install_cilium`: applies manifest and waits for agent, node, operator, proxy, CoreDNS, policy CRD, and Hubble. | sevzero |

Cilium 1.20 lists Kubernetes up to 1.36 as tested; scenario validation covers v1.37.0 here. Hubble TLS is disabled so no random CA/Secrets are generated and renders are byte-identical. CI runs `render.sh --check` with a pinned `helm`. To upgrade, update `CHART_VERSION`, `CHART_COMMIT`, and `CHART_SHA256` in `render.sh`, run it, commit, and run `sev validate` on all scenarios sourcing `install.sh`.

## What a scenario gets

- Cilium as the sole CNI (`networking.disableDefaultCNI: true`; `sev` skips initial node-Ready wait; `kube-proxy` still handles Services).
- `NetworkPolicy`, `CiliumNetworkPolicy`, and `CiliumClusterwideNetworkPolicy` with L7 HTTP rules (`cilium-envoy` DaemonSet).
- In-agent Hubble (no relay/UI); `install.sh` exposes a `hubble` helper wrapping:
  `kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --verdict DROPPED --last 20`
- Digest-pinned `quay.io/cilium` images (~400 MiB initial pull).

## Usage

`cluster.yaml`:

```yaml
networking:
  disableDefaultCNI: true
```

`setup.sh` (after defining `k`, `budget`, `mark`, `die`, before waiting on pods):

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_cilium "$ADDON"
```

Workloads may be applied beforehand (pods stay `Pending` until the node is Ready). Install takes ~90s of the 5m `setup.sh` budget. `check.sh` treats the `cilium` DaemonSet as collateral.
