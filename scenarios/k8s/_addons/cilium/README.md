# The Cilium add-on

Scenarios about Cilium's policy kinds and about Hubble need Cilium as the
cluster's CNI. It is vendored here once and shared by every scenario that
needs it.

| File | Contents | Origin |
|---|---|---|
| `values.yaml` | the Helm values: the smallest install that gives one kind node Cilium, HTTP-aware policy and Hubble | written for sevzero |
| `render.sh` | reproduces `10-cilium.yaml` from the released chart and `values.yaml`; `--check` compares instead of writing | written for sevzero |
| `10-cilium.yaml` | Cilium 1.20.5: agent, proxy, operator, their RBAC and configuration | `helm template` of the released chart `cilium-1.20.5.tgz` (sha256 `0c7592eb75179ecf46dd3ec22145916f0164c4401214ea15afb5b230b1d11a21`, from [cilium/charts](https://github.com/cilium/charts) at `fcb6f96cc96bc6de68fa2e02fb5cbb5f1b4b700b`); the command is in the file's header. Never edited by hand. |
| `install.sh` | `install_cilium`: applies the manifest and waits for the agent, the node, the operator, the proxy, CoreDNS, the policy CRD and Hubble | written for sevzero |

The chart is rendered for Kubernetes v1.37.0, the version the scenarios'
`cluster.yaml` pins. Cilium 1.20 lists Kubernetes up to 1.36 as tested; the
scenarios' own validation is what covers 1.37 here. Cilium is Apache-2.0.

The rendered manifest holds no Secret: Hubble's TLS is off (see
`values.yaml`), so the chart generates no certificate authority at render
time, and a render is the same bytes every time. CI checks that on every
pull request (`render.sh --check`, with a pinned helm): if `values.yaml`,
the chart pin or the manifest change without the others, the job fails and
shows the difference. To move to a new Cilium release, change
`CHART_VERSION`, `CHART_COMMIT` and `CHART_SHA256` in `render.sh`, run it,
commit the result and run `sev validate` for every scenario that sources
`install.sh`.

## What a scenario gets

- Cilium as the only CNI (the scenario's `cluster.yaml` sets
  `networking.disableDefaultCNI: true`; `sev` then does not wait for the
  node to be Ready when it creates the cluster, because only this install
  makes it so). kube-proxy stays in charge of Services.
- Kubernetes NetworkPolicy enforced by Cilium, and the kinds
  CiliumNetworkPolicy and CiliumClusterwideNetworkPolicy, including HTTP
  rules (the proxy runs as the `cilium-envoy` DaemonSet).
- Hubble in the agent. There is one node, so there is no relay and no UI;
  the CLI that ships in the agent's image reads the node's flows from the
  agent's socket:

  ```bash
  kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --verdict DROPPED --last 20
  ```

  `install.sh` also defines this as the shell function `hubble` for
  `setup.sh`.
- Images from `quay.io/cilium` (agent, proxy, operator), pinned by digest
  by the released chart: about 400 MiB to pull the first time.

## Using it from a scenario

`cluster.yaml`:

```yaml
networking:
  disableDefaultCNI: true
```

`setup.sh`, after it has defined `k`, `budget`, `mark` and `die`, and
before it waits for any pod:

```bash
ADDON="$SEV_SCENARIO_DIR/../../_addons/cilium"
[ -f "$ADDON/install.sh" ] || die "the Cilium add-on is not at $ADDON"
# shellcheck source=/dev/null
. "$ADDON/install.sh"
install_cilium "$ADDON"
```

Workloads can be applied before the call: their pods stay Pending until
the node is Ready, and pull their images while Cilium starts. The install
takes about ninety seconds of the five minutes a k8s `setup.sh` has.
`check.sh` treats the CNI as collateral: a scenario fails if the `cilium`
DaemonSet is gone or not ready.
