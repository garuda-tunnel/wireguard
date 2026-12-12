# wireguard/kube

Deploys one WireGuard endpoint as a single-replica Kubernetes Deployment.
The pod is a **vanilla guest**: it accepts `annotations`, `labels`, and
`configmaps` map inputs and has zero garuda knowledge. Garuda's MAP
(Kyverno MutatingPolicy) injects the frr-sidecar, Multus network
annotations, and sysctls at admission time.

## Inputs

| Variable               | Required | Description |
|------------------------|----------|-------------|
| `oci_prefix`           | yes      | Registry namespace without scheme or trailing slash, e.g. `ghcr.io/garuda-tunnel`. Selects the chart (`oci://<oci_prefix>/charts`) and, when `wireguard_image` is empty, the image (`<oci_prefix>/garuda-wireguard:<chart_version>`). No default: a forgotten pass-through fails instead of silently using a public registry. |
| `namespace`            | yes      | Existing namespace, typically `module.garuda_k8s.namespace`. |
| `name`                 | yes      | Deployment name (DNS-1123), e.g. `wg-pt`. |
| `self`                 | yes      | WireGuard local-peer object (e.g. `module.wireguard_tunnel[k].peers["edge"]`): `kernel_ifname`, `private_key`, `address`, optional `listen_port`. Extra attributes are dropped. Sensitive. |
| `remote`               | yes      | WireGuard remote-peer object (e.g. `...peers["core"]`): `public_key`, `endpoint_host`, `listen_port`, optional `preshared_key`. `private_key` is intentionally NOT accepted (least privilege). Sensitive. |
| `allowed_nets`         | no       | List of `AllowedIPs` entries. Default `["0.0.0.0/0","224.0.0.0/4"]` (the `224.0.0.0/4` entry is required for OSPF multicast). |
| `table`                | no       | Default `"off"`. Same semantics as `modules/wireguard/linux`. |
| `persistent_keepalive` | no       | Default `25`. |
| `chart_version`        | no       | Pinned OCI chart version, exact semver. Default `"3.0.0"`, bumped in lockstep with `Chart.yaml` by the release. Pin it together with the module `?ref=` when upgrading. |
| `wireguard_image`      | no       | Full image reference for the `wg` container, e.g. a digest pin. Default empty → `<oci_prefix>/garuda-wireguard:<chart_version>`. A non-empty value wins over the derived image. |
| `annotations`          | no       | Pod-template annotations passed as `podAnnotations` (e.g. Multus network annotation injected by MAP). |
| `labels`               | no       | Pod-template labels passed as `podLabels` (e.g. garuda profile label injected by MAP). |
| `configmaps`           | no       | Extra ConfigMaps to create before pod admission (e.g. FRR snippets for MAP-injected sidecar). |
| `mtu_policy`           | no       | MTU/MSS policy object. Default `{ site_mtu = 1330 }`. See below. |

### `mtu_policy` object

| Field              | Required | Description |
|--------------------|----------|-------------|
| `site_mtu`         | XOR      | Site MTU; derives `effective_mtu = site_mtu` and `fixed_mss = site_mtu - 40`. |
| `effective_mtu`    | XOR      | Explicit effective MTU (use with `fixed_mss`). |
| `fixed_mss`        | XOR      | Explicit fixed MSS clamp (use with `effective_mtu`). |
| `mss_clamp_enabled`| no       | Default `true`. Gates the inbound fixed-MSS nft rule in `postup.sh`. |

## Outputs

| Output            | Description |
|-------------------|-------------|
| `deployment_name` | Equals `var.name`. |

## Example

```hcl
module "wireguard_kube_pt" {
  source = "../../../modules/wireguard/kube"
  providers = {
    helm       = helm.pt
    kubernetes = kubernetes.pt
  }
  namespace = module.garuda_k8s_pt.namespace
  name      = "wg-pt"
  # Public surface; root stacks pass their own registry namespace here.
  oci_prefix = "ghcr.io/garuda-tunnel"
  self       = module.wireguard_tunnel_pt.peers["edge"]
  remote     = module.wireguard_tunnel_pt.peers["core"]
  # allowed_nets and mtu_policy default; override per site if needed.
  # annotations and labels are injected by the garuda_guest module:
  annotations = module.garuda_guest_pt.annotations
  labels      = module.garuda_guest_pt.labels
  configmaps  = module.garuda_guest_pt.configmaps
}
```

## Secrets

The tunnel keys (`self.private_key`, `remote.public_key`,
`remote.preshared_key`) live in the Terraform-owned Secret
`wg-<name>-credentials` (keys `WG_PRIVATE_KEY`, `WG_PEER_PUBLIC_KEY`,
`WG_PEER_PRESHARED_KEY`), never in Helm values: the helm provider stores the
deployed release's values unredacted in the computed `metadata.values`, so any
plan that touches the release would print them (issue #36).

- **Breaking:** the target namespace must run Stakater Reloader
  (`modules/garuda_k8s` from garuda >= 0.25.0). The Deployment's
  `secret.reloader.stakater.com/reload: wg-<name>-credentials` annotation names
  the Secret, so a key change applied through `tofu apply` rolls the pod
  without any change to the release.
- Upgrade caveat: the first plan after upgrading still prints the old
  `metadata.values` (with the keys) from state; protect that plan and rotate
  keys already printed in CI logs. Terraform state keeps the keys in plain
  text.

## What this module does NOT do

- No `hostNetwork`. The pod uses the pod network namespace and attaches
  secondary interfaces declared by `garuda_guest.networks` (e.g.
  `backbone`/`border`).
- No FRR sidecar rendering. The frr-sidecar is injected by Garuda's MAP
  (Kyverno MutatingPolicy) at admission time.
- No hardcoded Multus annotation. The `k8s.v1.cni.cncf.io/networks`
  annotation is passed in via `var.annotations` (from `garuda_guest`).
- No cluster-side CNI install. See `modules/garuda_k8s` for Multus and
  Whereabouts installation.
- No multi-replica scaling. WireGuard private state is single-instance by
  construction.

## Upgrading to the registry-selected module (breaking)

`oci_prefix` is a new required input and there is no default. The module used to
hardcode the public registry for the chart and (with an empty `wireguard_image`)
let the chart fall back to the public image. Both now follow the prefix.

- Pass the namespace that serves your chart and images. For the public surface:
  `oci_prefix = "ghcr.io/garuda-tunnel"` — this resolves to the same chart
  (`oci://ghcr.io/garuda-tunnel/charts`) and the same image tag
  (`ghcr.io/garuda-tunnel/garuda-wireguard:<chart_version>`) as before.
- A root stack that forgets the input fails on `validate`/`plan` with
  `The argument "oci_prefix" is required` (`tofu init` alone does not report
  it); `TF_VAR_oci_prefix` in the environment does not satisfy a module input.
- With an empty `wireguard_image` the rendered values now always carry
  `images.wireguard`. The chart's plain Helm default is unchanged and public.

## Upgrading from 2.x to 3.0.0 (breaking)

- Bump `garuda_k8s` first — garuda >= 0.25.0 installs Stakater Reloader
  into the namespace (see the Secrets section above for the rollout
  contract and its namespace-scoped RBAC).
- Pin `?ref=v3.0.0` and `chart_version = "3.0.0"` together.
- The tunnel keys move from Helm values to the Terraform-owned Secret
  `wg-<name>-credentials`; with the usual `name = "wg-<edge>"` that is
  `wg-wg-<edge>-credentials`. No key value rotates: the keys travel
  as-is, and module inputs and outputs are unchanged.
- The first plan after upgrading prints the old `metadata.values` (with
  the keys) from state once. Keep that plan off shared logs; Terraform
  state keeps the keys in plain text.

## Upgrading from 1.x to 2.0.0 (breaking)

- `config` → `self` (`kernel_ifname`, `private_key`, `address`, optional
  `listen_port`; `subnet`/`endpoint_host` removed — they were dead).
- `peer` → `remote` (`public_key`, `endpoint_host`, `listen_port`, optional
  `preshared_key`; `address` removed; `endpoint_listen_port` renamed to
  `listen_port`; `private_key` is not accepted).
- `ospf`, `transit`, `frr_image`, `nic_attach` inputs removed — the frr-sidecar
  and Multus attach are MAP-injected; border-NAT is gated on the presence of the
  `border` interface inside the pod, not an env var.
- `allowed_nets` and `mtu_policy` now have defaults; drop the explicit literals
  if they matched `["0.0.0.0/0","224.0.0.0/4"]` / `{ site_mtu = 1330 }`.
- Pin `?ref=v2.0.0` and `chart_version = "2.0.0"`.
