# Chaos Mesh add-on

Vendored Chaos Mesh v2.8.4 control plane and CRDs shared by fault-injection troubleshooting scenarios (Apache-2.0).

| File | Contents | Origin |
|---|---|---|
| `00-crd.yaml` | Chaos Mesh v2.8.4 CustomResourceDefinitions. | `manifests/crd.yaml` at [v2.8.4](https://github.com/chaos-mesh/chaos-mesh/blob/v2.8.4/manifests/crd.yaml), verbatim below provenance header. sha256: `a1a2c2793563c2d255a8d73a0bac6eb1f6ccd4caf89b075a39d1da16ca702037` |
| `10-chaos-mesh.yaml` | RBAC, `chaos-controller-manager`, `chaos-daemon`, Services, and admission webhook configurations (no Namespace object). | `helm template` of `helm/chaos-mesh` at [v2.8.4](https://github.com/chaos-mesh/chaos-mesh/tree/v2.8.4/helm/chaos-mesh) (exact command in header), minus the generated cert Secret and `caBundle` fields. sha256: `ad4aaaac8c220b7eeef75e2b23ade019ef220d98beb060f0f0663bef212ad20c` |
| `20-webhook-certs.yaml` | RBAC and `kube-webhook-certgen create` Job writing the self-signed webhook Secret in-cluster. | Authored for sevzero using `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.6.9` (Apache-2.0, digest-pinned). sha256: `b8fbf6b24764f89e87fdca6401db3d7b958fb85338ae287af44510ba82b6354e` |
| `21-webhook-certs-patch.yaml` | `kube-webhook-certgen patch` Job copying the CA into the three webhook configurations. | Authored for sevzero using `registry.k8s.io/ingress-nginx/kube-webhook-certgen:v1.6.9` (Apache-2.0, digest-pinned). sha256: `efcdf8fd1b390bdc2c267d7d3cc9d0b53f13d6298af74c7efd23dd5990ca64db` |
| `install.sh` | `install_chaos_mesh`: applies CRDs server-side, deploys control plane and certgen Jobs in order, and waits for controller + daemon rollout. | sevzero |

To upgrade, refresh `00-crd.yaml` and re-render `10-chaos-mesh.yaml` from the matching upstream tag (stripping the generated cert Secret and `caBundle` fields), update provenance headers and checksums here, and run `sev validate` on all scenarios sourcing `install.sh`.

## What a scenario gets

- Chaos Mesh CRDs (`NetworkChaos`, `PodChaos`, `StressChaos`, `Schedule`, etc.) established via server-side apply.
- `Deployment/chaos-controller-manager` and `DaemonSet/chaos-daemon` running in `chaos-mesh` (containerd socket mounted, dashboard and DNS server disabled).
- Admission webhooks (`chaos-mesh-mutation`, `chaos-mesh-validation`, `chaos-mesh-validation-auth`) backed by an in-cluster TLS certificate generated at setup time (no private key committed).

## Usage

Create the `chaos-mesh` namespace first (the chart render omits it), deploy any workload whose creation timestamp must precede `job/chaos-mesh-webhook-certgen-patch`, and then in `setup.sh` (after defining `k`, `budget`, `mark`, `die`):

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/chaos-mesh"
[ -f "$ADDON/install.sh" ] || die "the Chaos Mesh add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_chaos_mesh "$ADDON"
```

Scenarios live at `<root>/k8s/<topic>/<name>`, so `../../_addons` resolves to `<root>/k8s/_addons`. `check.sh` treats the `chaos-mesh` namespace, CRDs, webhooks, and certgen Jobs as collateral.
