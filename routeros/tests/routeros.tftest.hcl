# Validates the tunnel-centric RouterOS module contract.

mock_provider "routeros" {}

# bypass.tf calls data.dns_a_record_set on the peer endpoint hostname
# to drive the endpoint sync script's launch_trigger. Mock it so tests
# don't depend on real DNS; the value only matters for the sha1 hash.
mock_provider "dns" {
  mock_data "dns_a_record_set" {
    defaults = {
      addrs = ["192.0.2.1"]
    }
  }
}

variables {
  hostname = "routeros-test"
  self = {
    tunnel_name   = "test-env-wg-tik"
    kernel_ifname = "wg-tik"
    address       = "192.0.2.2/24"
    private_key   = "aGVsbG8gd29ybGQ="
    public_key    = "aGVsbG8gd29ybGQ="
    preshared_key = "aGVsbG8gd29ybGQ="
    listen_port   = 13231
  }
  remote = {
    tunnel_name   = "test-env-wg-tik"
    kernel_ifname = "wg-tik"
    address       = "192.0.2.1/24"
    public_key    = "aGVsbG8gd29ybGQ="
    preshared_key = "aGVsbG8gd29ybGQ="
    listen_port   = 55825
    endpoint_host = "vpn.example.net"
  }
  subnet         = "192.0.2.0/24"
  allowed_nets   = ["0.0.0.0/0", "224.0.0.0/4"]
  interface_list = "LAN"
  ospf_router_id = "192.0.2.2"
  ospf_area      = "0.0.0.0"
  mtu_policy = {
    site_mtu = 1370
  }
}

run "contract_routeros_tunnel_stack" {
  command = plan

  assert {
    condition     = routeros_routing_ospf_instance.this.name == "garuda-test-env-wg-tik"
    error_message = "RouterOS module must create a per-tunnel OSPF instance"
  }

  assert {
    condition     = contains(tolist(routeros_routing_ospf_instance.this.redistribute), "connected")
    error_message = "RouterOS OSPF instance must redistribute connected routes"
  }

  assert {
    condition     = routeros_routing_table.wg_bypass.name == "wg-bypass-test-env-wg-tik"
    error_message = "RouterOS module must create a per-tunnel bypass routing table"
  }

  assert {
    condition     = routeros_system_scheduler.wg_endpoint_sync.interval == "1m"
    error_message = "RouterOS module must schedule endpoint sync every minute"
  }

  assert {
    condition     = routeros_system_script.wg_endpoint_sync.launch_trigger != ""
    error_message = "RouterOS module must set launch_trigger so the sync script runs on apply rather than waiting for the next scheduler tick"
  }

  assert {
    condition     = output.bypass_table_name == "wg-bypass-test-env-wg-tik"
    error_message = "RouterOS module must expose bypass_table_name so callers can populate it with a physical-WAN default route"
  }
}

run "ospf_in_filter_default" {
  command = plan

  assert {
    condition     = routeros_routing_ospf_instance.this.in_filter_chain == null
    error_message = "The OSPF input filter must default to null."
  }
}

run "ospf_in_filter_explicit" {
  command = plan

  variables {
    ospf_in_filter_chain = "migration-pref"
  }

  assert {
    condition     = routeros_routing_ospf_instance.this.in_filter_chain == "migration-pref"
    error_message = "The OSPF instance must use the requested input filter chain."
  }

  assert {
    condition     = output.ospf_in_filter_chain == "migration-pref"
    error_message = "The configured filter must be observable to callers."
  }
}

run "contract_requires_remote_endpoint_host" {
  command = plan

  variables {
    remote = {
      tunnel_name   = "test-env-wg-tik"
      kernel_ifname = "wg-tik"
      address       = "192.0.2.1/24"
      public_key    = "aGVsbG8gd29ybGQ="
      preshared_key = "aGVsbG8gd29ybGQ="
      listen_port   = 55825
    }
  }

  expect_failures = [var.remote]
}

run "remote_drops_private_key_but_accepts_full_peer" {
  command = plan

  variables {
    remote = {
      tunnel_name   = "test-env-wg-tik"
      kernel_ifname = "wg-tik"
      address       = "192.0.2.1/24"
      private_key   = "aGVsbG8gd29ybGQ="
      public_key    = "aGVsbG8gd29ybGQ="
      preshared_key = "aGVsbG8gd29ybGQ="
      listen_port   = 55825
      endpoint_host = "vpn.example.net"
    }
  }

  # Passing a whole peer that HAS private_key SUCCEEDS: OpenTofu drops the
  # extra attribute (remote's type has no private_key). The PSK the module
  # uses comes from self, so the peer resource's preshared_key is self's.
  assert {
    condition     = routeros_interface_wireguard_peer.this.preshared_key == var.self.preshared_key
    error_message = "routeros must read the symmetric PSK from self, not remote"
  }
  assert {
    condition     = routeros_interface_wireguard_peer.this.public_key == var.remote.public_key
    error_message = "routeros peer public_key must come from remote"
  }
}

run "contract_routeros_interface_uses_tunnel_name" {
  command = plan

  assert {
    condition     = routeros_interface_wireguard.this.name == "test-env-wg-tik"
    error_message = "RouterOS WG interface name must be tunnel_name (env-prefixed), not kernel_ifname"
  }
}

run "mtu_alignment_default" {
  # Verifies that the RouterOS WireGuard interface MTU is derived from mtu_policy.
  # The default fixture sets site_mtu = 1370 matching the old RouterOS hub default.
  # The routeros provider stores mtu as a string attribute, so compare with tostring.
  command = plan

  assert {
    condition     = routeros_interface_wireguard.this.mtu == tostring(1370)
    error_message = "RouterOS WG interface MTU must come from mtu_policy derived effective_mtu"
  }
}

run "mtu_alignment_override" {
  # Verifies that mtu_policy.site_mtu is honoured when the caller provides a custom value.
  # The routeros provider stores mtu as a string attribute, so compare with tostring.
  command = plan

  variables {
    mtu_policy = {
      site_mtu = 1280
    }
  }

  assert {
    condition     = routeros_interface_wireguard.this.mtu == tostring(1280)
    error_message = "RouterOS WG interface MTU must equal mtu_policy derived effective_mtu when explicitly set"
  }
}

run "contract_endpoint_sync_reconciles_multiple_resolved_ips" {
  # The endpoint hostname can resolve to several A records (e.g. CDN /
  # rolling deploys / stale Cloudflare entries).  Each resolved IP needs
  # its own bypass routing rule, otherwise WG handshake to non-rule IPs
  # self-loops through the tunnel itself.
  #
  # The reconcile script must therefore:
  #   1. enumerate ALL dynamic entries in the per-tunnel address-list
  #      (RouterOS resolver populates them automatically from the static
  #      DNS-name entry),
  #   2. install one /routing rule per resolved IP, tagged with a
  #      per-IP comment so we can find each one again,
  #   3. remove any rule whose IP is no longer in the list (drift).
  command = plan

  assert {
    # Enumerates dynamic entries (resolved IPs), not the static DNS-name entry.
    condition = strcontains(
      routeros_system_script.wg_endpoint_sync.source,
      "dynamic=yes",
    )
    error_message = "endpoint sync script must enumerate dynamic resolved-IP entries from the address-list"
  }

  assert {
    # Each rule gets a per-IP comment so reconcile can match it back to its source IP.
    # Comment format: "wg-ep:<tunnel>:<ip>".
    condition = strcontains(
      routeros_system_script.wg_endpoint_sync.source,
      "wg-ep:test-env-wg-tik:",
    )
    error_message = "endpoint sync script must tag each rule with comment 'wg-ep:<tunnel>:<ip>' so per-IP reconcile can find it"
  }

  assert {
    # Removes rules whose IP is no longer present (drift cleanup).
    condition = strcontains(
      routeros_system_script.wg_endpoint_sync.source,
      "/routing rule remove",
    )
    error_message = "endpoint sync script must remove stale rules whose IP is no longer resolved"
  }

  assert {
    # Keeps the lookup-only-in-table action so the loop-prevention
    # property is preserved when the bypass table is empty.
    condition = strcontains(
      routeros_system_script.wg_endpoint_sync.source,
      "lookup-only-in-table",
    )
    error_message = "endpoint sync script must use lookup-only-in-table action to prevent WG self-loop when bypass table is empty"
  }
}

run "mtu_policy_site_mtu_derives_values" {
  command = plan

  variables {
    mtu_policy = {
      site_mtu = 1330
    }
  }

  assert {
    condition     = local.effective_mtu == 1330
    error_message = "site_mtu must derive effective_mtu 1330"
  }

  assert {
    condition     = routeros_interface_wireguard.this.mtu == tostring(1330)
    error_message = "site_mtu 1330 must render RouterOS WireGuard interface MTU as 1330"
  }
}

run "mtu_policy_explicit_override_honors_values" {
  # explicit override: effective_mtu=1380, fixed_mss=1340. RouterOS uses only
  # effective_mtu for interface MTU; fixed_mss/mss_clamp_enabled are accepted
  # by the uniform policy contract but RouterOS applies clamp-to-pmtu instead.
  command = plan

  variables {
    mtu_policy = {
      effective_mtu = 1380
      fixed_mss     = 1340
    }
  }

  assert {
    condition     = local.effective_mtu == 1380
    error_message = "explicit effective_mtu=1380 must be honored"
  }

  assert {
    condition     = routeros_interface_wireguard.this.mtu == tostring(1380)
    error_message = "explicit effective_mtu=1380 must render RouterOS WireGuard interface MTU as 1380"
  }
}

run "mtu_policy_reject_xor_violation" {
  # Passing both site_mtu and effective_mtu violates the XOR constraint.
  command = plan

  variables {
    mtu_policy = {
      site_mtu      = 1330
      effective_mtu = 1280
    }
  }

  expect_failures = [var.mtu_policy]
}

run "mss_clamp_bidirectional" {
  # Verifies that BOTH the forward (out_interface) and return (in_interface)
  # change-mss clamp-to-pmtu mangle rules are present. The forward rule closes
  # GAP-3 LAN→hub direction; the return rule closes the hub→LAN return direction
  # which the existing single-direction rule missed.
  command = plan

  assert {
    condition     = routeros_ip_firewall_mangle.this.out_interface == var.self.tunnel_name
    error_message = "forward (out_interface) clamp must remain on the tunnel interface"
  }

  assert {
    condition     = routeros_ip_firewall_mangle.this.new_mss == "clamp-to-pmtu"
    error_message = "forward clamp must use clamp-to-pmtu"
  }

  assert {
    condition     = routeros_ip_firewall_mangle.this_return.in_interface == var.self.tunnel_name
    error_message = "return (in_interface) clamp must be present on the tunnel interface"
  }

  assert {
    condition     = routeros_ip_firewall_mangle.this_return.new_mss == "clamp-to-pmtu"
    error_message = "return clamp must use clamp-to-pmtu"
  }

  assert {
    condition     = routeros_ip_firewall_mangle.this_return.chain == "forward"
    error_message = "return clamp must be in the forward chain"
  }
}


