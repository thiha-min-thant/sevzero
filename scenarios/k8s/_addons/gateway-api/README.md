# The Gateway API add-on

Scenarios about Gateways and HTTPRoutes need the Gateway API in the cluster
and a controller that implements it. Both are vendored here once and shared
by every scenario that needs them, instead of being copied into each
scenario's `manifests/`.

| File | Contents | Origin |
|---|---|---|
| `00-gateway-api-crds.yaml` | Gateway API v1.7.0, standard channel: the CustomResourceDefinitions and the safe-upgrades admission policy | `standard-install.yaml` of the [v1.7.0 release](https://github.com/kubernetes-sigs/gateway-api/releases/tag/v1.7.0), verbatim below a provenance header. sha256 of the upstream file: `4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1` |
| `10-nginx-gateway-fabric-crds.yaml` | NGINX Gateway Fabric's own CRDs (NginxProxy, NginxGateway, its policies) | `deploy/crds.yaml` at tag [v2.9.1](https://github.com/nginx/nginx-gateway-fabric/tree/v2.9.1/deploy), verbatim below a provenance header. sha256: `338e2460ef4346bf40ab84a86b4dc63fbd52376a70d631aad92b79603e1463c5` |
| `20-nginx-gateway-fabric.yaml` | namespace `nginx-gateway`, RBAC, the controller, its certificate Job, GatewayClass `nginx` and the NginxProxy that says how data planes are deployed | `deploy/nodeport/deploy.yaml` at tag v2.9.1, verbatim below a provenance header. sha256: `f76db23c629ba96c95bd0486439a9c8677958ef863363e430f4b46c3104c7dd5` |
| `install.sh` | `install_gateway_api`: applies the three files in order and waits for each stage | written for sevzero |

NGINX Gateway Fabric v2.9.1 is the release its compatibility table pairs
with Gateway API v1.7.0, and it supports Kubernetes 1.32 and newer. Both
projects are Apache-2.0. The files are never edited by hand: to move to a
new release, replace all three from the same upstream tags, update the
headers and the checksums here, and run `sev validate` for every scenario
that sources `install.sh`.

## What a scenario gets

- GatewayClass `nginx` (controller `gateway.nginx.org/nginx-gateway-controller`).
- For every Gateway of that class, the controller creates a Deployment and
  a Service named `<gateway>-nginx` in the Gateway's namespace. The NodePort
  variant is vendored because a kind cluster has no load balancer: the
  Gateway's address is then the Service's ClusterIP and the Gateway reports
  `Programmed`. In-cluster callers use
  `http://<gateway>-nginx.<namespace>.svc.cluster.local`.
- The images come from `ghcr.io/nginx/nginx-gateway-fabric` (controller and
  certificate Job) and `ghcr.io/nginx/nginx-gateway-fabric/nginx` (data
  plane), by the tags upstream ships. `install_gateway_api` pulls the second
  one ahead of the trainee's first Gateway.

## Using it from a scenario

`setup.sh`, after it has defined `k`, `budget`, `mark` and `die`:

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/gateway-api"
[ -f "$ADDON/install.sh" ] || die "the Gateway API add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_gateway_api "$ADDON"
```

The path works because a scenario's directory is always
`<root>/k8s/<topic>/<name>`, so `../../_addons` is `<root>/k8s/_addons`. A
scenario copied out of the tree on its own loses the add-on and its setup
says so. `check.sh` treats the controller as collateral: a Gateway scenario
fails if the `nginx-gateway` Deployment or GatewayClass `nginx` is gone.

The install takes about a minute of the five a k8s `setup.sh` has.
