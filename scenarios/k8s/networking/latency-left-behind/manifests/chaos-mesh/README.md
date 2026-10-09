# Vendored Chaos Mesh install

| File | Contents | Origin |
|---|---|---|
| `00-crd.yaml` | the CustomResourceDefinitions | `manifests/crd.yaml` at tag v2.8.4, verbatim, with a provenance header |
| `10-chaos-mesh.yaml` | RBAC, controller-manager, chaos-daemon, services, webhook configurations | `helm template` of `helm/chaos-mesh` at tag v2.8.4 (command in the header), minus the generated certificate Secret and the `caBundle` fields. The chart renders no Namespace object; the scenario creates `chaos-mesh` first. |
| `20-webhook-certs.yaml` | RBAC and the `kube-webhook-certgen create` Job that writes the webhook Secret | written for sevzero |
| `21-webhook-certs-patch.yaml` | the `kube-webhook-certgen patch` Job that copies the CA into the three webhook configurations | written for sevzero |

Apply order (see `setup.sh`): the `chaos-mesh` namespace; the CRDs with
`kubectl apply --server-side` (three of them are larger than the 256 KiB
client-side annotation limit); `10-chaos-mesh.yaml`; `20-webhook-certs.yaml`
and wait for the create Job; `21-webhook-certs-patch.yaml` and wait for the
patch Job; then the controller-manager and the daemon. Chaos Mesh is
Apache-2.0 (https://github.com/chaos-mesh/chaos-mesh).
