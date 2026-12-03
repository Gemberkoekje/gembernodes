# A full plan against mock providers, with made-up values for the 1Password item: checks that the
# configuration fits together without a router or a 1Password login (CI runs it). From router/:
#
#   tofu init && tofu test

# OpenTofu can't import in a test, so the imports of bootstrap.tf are off.
variables {
  adopt_bootstrap = false
}

mock_provider "routeros" {}

# Never asked: each run replaces the module that reads it.
mock_provider "onepassword" {}

run "plan" {
  command = plan

  # Made-up values in place of the 1Password item (secrets/main.tf).
  override_module {
    target = module.secrets
    outputs = {
      router_username = "admin"
      router_password = "test-router-password"
      wifi = {
        "2ghz" = { ssid = "Test 2.4", password = "test-password-2" }
        "5ghz" = { ssid = "Test 5", password = "test-password-5" }
      }
      dhcp_macs = {
        "Voorkamer"              = "02:00:00:00:00:50"
        "Woonkamer Linksvoor"    = "02:00:00:00:00:51"
        "Woonkamer Rechtsvoor"   = "02:00:00:00:00:52"
        "Woonkamer linksmidden"  = "02:00:00:00:00:53"
        "Woonkamer rechtsmidden" = "02:00:00:00:00:54"
        "Woonkamer linksachter"  = "02:00:00:00:00:55"
        "Woonkamer Rechtsachter" = "02:00:00:00:00:56"
        "Slaapkamer"             = "02:00:00:00:00:57"
        "Ganglicht"              = "02:00:00:00:00:58"
        "WC licht"               = "02:00:00:00:00:59"
        "Joula vaatwasser"       = "02:00:00:00:00:60"
        "Onbekend (.70)"         = "02:00:00:00:00:70"
        "SenseGuard sensor"      = "aa:bb:cc:dd:ee:ff"
      }
      dhcp_names = [
        "Voorkamer", "Woonkamer Linksvoor", "Woonkamer Rechtsvoor", "Woonkamer linksmidden",
        "Woonkamer rechtsmidden", "Woonkamer linksachter", "Woonkamer Rechtsachter", "Slaapkamer",
        "Ganglicht", "WC licht", "Joula vaatwasser", "Onbekend (.70)", "SenseGuard sensor",
      ]
    }
  }

  assert {
    condition     = routeros_ip_dhcp_server_lease.static["Voorkamer"].mac_address == "02:00:00:00:00:50" && routeros_ip_dhcp_server_lease.static["Voorkamer"].address == "192.168.1.50"
    error_message = "A reservation should combine the address from Git with the MAC from 1Password."
  }

  assert {
    condition     = routeros_wifi_configuration.net["2ghz"].ssid == "Test 2.4" && routeros_wifi_security.net["5ghz"].passphrase == "test-password-5"
    error_message = "The Wi-Fi names and passwords should come from the 1Password item."
  }

  assert {
    condition     = routeros_ip_dhcp_server_lease.static["SenseGuard sensor"].mac_address == "AA:BB:CC:DD:EE:FF"
    error_message = "MACs should be written in capitals, as RouterOS reports them (no diff on every plan)."
  }

  assert {
    condition     = routeros_interface_ethernet.wan.mac_address == "D4:1A:D1:A6:41:3B"
    error_message = "ether1 should get the Zyxel's WAN MAC, as bootstrap.rsc does."
  }

  assert {
    condition     = routeros_ip_firewall_nat.qbittorrent["tcp"].to_addresses == "192.168.1.235" && routeros_ip_firewall_nat.qbittorrent["udp"].dst_port == "49160"
    error_message = "qBittorrent's peer port, TCP and UDP 49160, should go to its MetalLB address."
  }

  assert {
    condition     = length(routeros_ip_firewall_filter.rule) == 8
    error_message = "Expected MikroTik's eight default firewall rules."
  }
}

# A reservation in network.tf without its MAC in 1Password stops the plan with a clear message.
run "reservation_without_mac" {
  command = plan

  override_module {
    target = module.secrets
    outputs = {
      router_username = "admin"
      router_password = "test-router-password"
      wifi = {
        "2ghz" = { ssid = "Test 2.4", password = "test-password-2" }
        "5ghz" = { ssid = "Test 5", password = "test-password-5" }
      }
      dhcp_macs  = { "Voorkamer" = "02:00:00:00:00:50" }
      dhcp_names = ["Voorkamer"]
    }
  }

  expect_failures = [routeros_ip_dhcp_server_lease.static]
}
