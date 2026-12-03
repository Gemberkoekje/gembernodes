locals {
  router_ip  = "192.168.1.1"
  lan_subnet = "192.168.1.0/24"

  # ether1 is the internet port (2.5 Gbit), to the ONT. The rest is the LAN.
  lan_ports = ["ether2", "ether3", "ether4", "ether5"]

  # Handed to every DHCP client, as the Zyxel does. The router doesn't serve DNS itself.
  dns_servers = ["1.1.1.1", "8.8.8.8"]

  # Odido's internet VLAN on the fibre line. From user reports; README.md says how to confirm it.
  wan_vlan_id = 300

  # The Zyxel's WAN MAC, also set by bootstrap.rsc: Odido may tie the line (and the public IP) to it.
  # Not secret, so in Git; the other MACs are in 1Password.
  wan_mac = "D4:1A:D1:A6:41:3B"

  # DHCP reservations, named as in Home Assistant (docs/home-assistant-plan.md). Each name needs a field
  # with the device's MAC in the "dhcp" section of the 1Password item (secrets/main.tf). Keep them in
  # .50-.99, outside the pool.
  static_leases = {
    "Voorkamer"              = "192.168.1.50"
    "Woonkamer Linksvoor"    = "192.168.1.51"
    "Woonkamer Rechtsvoor"   = "192.168.1.52"
    "Woonkamer linksmidden"  = "192.168.1.53"
    "Woonkamer rechtsmidden" = "192.168.1.54"
    "Woonkamer linksachter"  = "192.168.1.55"
    "Woonkamer Rechtsachter" = "192.168.1.56"
    "Slaapkamer"             = "192.168.1.57"
    "Ganglicht"              = "192.168.1.58"
    "WC licht"               = "192.168.1.59"
    "Joula vaatwasser"       = "192.168.1.60"
    "Onbekend (.70)"         = "192.168.1.70" # On the Zyxel too; what it is isn't known yet.
    "SenseGuard sensor"      = "192.168.1.71"
    "Airco"                  = "192.168.1.80"
  }
}

# --- Interface lists: the firewall works with these -----------------------------------------------

resource "routeros_interface_list" "wan" {
  name = "WAN"
}

resource "routeros_interface_list" "lan" {
  name = "LAN"
}

# --- Internet: VLAN 300 on ether1, address by DHCP -------------------------------------------------

# Removing mac_address later doesn't restore ether1's own MAC: do that in WinBox (Interfaces → ether1
# → Reset MAC Address).
resource "routeros_interface_ethernet" "wan" {
  factory_name = "ether1"
  name         = "ether1"
  comment      = "To the Odido ONT"
  mac_address  = local.wan_mac
}

resource "routeros_interface_vlan" "wan" {
  name      = "odido"
  interface = routeros_interface_ethernet.wan.name
  vlan_id   = local.wan_vlan_id
  comment   = "Odido internet"
}

resource "routeros_interface_list_member" "wan" {
  list      = routeros_interface_list.wan.name
  interface = routeros_interface_vlan.wan.name
}

resource "routeros_ip_dhcp_client" "wan" {
  interface         = routeros_interface_vlan.wan.name
  add_default_route = "yes"
  use_peer_dns      = false
  use_peer_ntp      = false
  comment           = "Odido"
}

# --- LAN: bridge with ether2-5 and the Wi-Fi, 192.168.1.1/24 -----------------------------------------

resource "routeros_interface_bridge" "lan" {
  name    = "bridge"
  comment = "LAN"
}

resource "routeros_interface_bridge_port" "lan" {
  for_each  = toset(local.lan_ports)
  bridge    = routeros_interface_bridge.lan.name
  interface = each.key
}

resource "routeros_interface_list_member" "lan" {
  list      = routeros_interface_list.lan.name
  interface = routeros_interface_bridge.lan.name
}

resource "routeros_ip_address" "lan" {
  address   = "${local.router_ip}/24"
  interface = routeros_interface_bridge.lan.name
  comment   = "LAN"
}

# --- DHCP -----------------------------------------------------------------------------------------
# Like the Zyxel: .2-.199, one day. Except .50-.99, kept for the reservations. .200 and up have fixed
# addresses: the nodes (.201-.203), the NAS (.211), MetalLB (.230-.239).

resource "routeros_ip_pool" "lan" {
  name   = "lan"
  ranges = ["192.168.1.2-192.168.1.49", "192.168.1.100-192.168.1.199"]
}

# bootstrap.rsc starts it with 10-minute leases.
resource "routeros_ip_dhcp_server" "lan" {
  name         = "lan"
  interface    = routeros_interface_bridge.lan.name
  address_pool = routeros_ip_pool.lan.name
  lease_time   = "1d"
}

resource "routeros_ip_dhcp_server_network" "lan" {
  address    = local.lan_subnet
  gateway    = local.router_ip
  dns_server = local.dns_servers
}

resource "routeros_ip_dhcp_server_lease" "static" {
  for_each    = local.static_leases
  server      = routeros_ip_dhcp_server.lan.name
  mac_address = upper(module.secrets.dhcp_macs[each.key])
  address     = each.value
  comment     = each.key

  lifecycle {
    precondition {
      condition     = contains(module.secrets.dhcp_names, each.key)
      error_message = "The 1Password item mikrotik-router has no field \"${each.key}\" (with the MAC) in its \"dhcp\" section."
    }
  }
}

# --- The router's own DNS (for NTP and updates); not offered to the LAN ----------------------------

resource "routeros_ip_dns" "this" {
  servers               = local.dns_servers
  allow_remote_requests = false
}

# --- IPv6: off, as on the Zyxel's LAN now ----------------------------------------------------------

resource "routeros_ipv6_settings" "this" {
  disable_ipv6 = true
}
