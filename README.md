# garuda-wireguard

Terraform module + Helm chart + image for WireGuard endpoints in the Garuda topology.

- Terraform module: `kube/` — consume via `git::https://github.com/garuda-tunnel/wireguard.git//kube?ref=vX.Y.Z`.
  It requires `oci_prefix`, the registry namespace that serves the chart and image;
  see `kube/README.md`.
- Helm chart: `oci://ghcr.io/garuda-tunnel/charts/wireguard` (published per release as `X.Y.Z`).
- Image: `ghcr.io/garuda-tunnel/garuda-wireguard` (published per release as `X.Y.Z` and `vX.Y.Z`).

Additional subdirectories: `routeros/` contains the MikroTik RouterOS Terraform module for the WireGuard peer side; `tunnel/` contains the tunnel data model module shared between `kube/` and `routeros/`. See `kube/README.md` for module inputs/outputs and `AGENTS.md` for the FRR-sidecar reuse rule.
