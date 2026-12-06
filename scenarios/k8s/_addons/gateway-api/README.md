# Gateway API add-on

Vendored Gateway API CRDs and NGINX Gateway Fabric controller shared by Gateway/HTTPRoute scenarios (Apache-2.0).

| File | Contents | Origin |
|---|---|---|
| `00-gateway-api-crds.yaml` | Gateway API v1.7.0 standard channel CRDs and safe-upgrades admission policy. | `standard-install.yaml` from [v1.7.0](https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0), verbatim below provenance header. sha256: `4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1` |
| `10-nginx-gateway-fabric-crds.yaml` | NGINX Gateway Fabric CRDs (`NginxProxy`, `NginxGateway`, policies). | `deploy/crds.yaml` at [v2.9.1](https://github.com/nginx/nginx-gateway-fabric/tree/v2.9.1/deploy), verbatim below provenance header. sha256: `338e2460ef4346bf40ab84a86b4dc63fbd52376a70d631aad92b79603e1463c5` |
| `20-nginx-gateway-fabric.yaml` | `nginx-gateway` namespace, RBAC, controller, cert Job, GatewayClass `nginx`, `NginxProxy`. | `deploy/nodeport/deploy.yaml` at `v2.9.1`, verbatim below provenance header. sha256: `f76db23c629ba96c95bd0486439a9c8677958ef863363e430f4b46c3104c7dd5` |
| `install.sh` | `install_gateway_api`: applies all three manifests in order and waits per stage. | sevzero |

NGINX Gateway Fabric v2.9.1 pairs with Gateway API v1.7.0 (Kubernetes 1.32+). Manifests are never hand-edited. To upgrade, replace all three from matching upstream tags, update provenance headers and checksums here, and run `sev validate` on all scenarios sourcing `install.sh`.

## What a scenario gets

- GatewayClass `nginx` (controller `gateway.nginx.org/nginx-gateway-controller`).
- NodePort deployment variant (kind has no load balancer): each Gateway gets `<gateway>-nginx` Deployment + Service in its namespace, reports `Programmed` with its ClusterIP, and serves in-cluster callers at `http://<gateway>-nginx.<namespace>.svc.cluster.local`.
- Upstream-tagged images from `ghcr.io/nginx/nginx-gateway-fabric` (controller, cert Job) and `ghcr.io/nginx/nginx-gateway-fabric/nginx` (data plane, pre-pulled by `install_gateway_api`).

## Usage

`setup.sh` (after defining `k`, `budget`, `mark`, `die`):

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_gateway_api "$ADDON"
```

Scenarios live at `<root>/k8s/<topic>/<name>`, so `../../_addons` resolves to `<root>/k8s/_addons`. Install takes ~60s of the 5m `setup.sh` budget. `check.sh` treats `Deployment/nginx-gateway` and `GatewayClass/nginx` as collateral.
