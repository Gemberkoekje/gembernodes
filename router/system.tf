resource "routeros_system_identity" "this" {
  name = "router"
}

resource "routeros_system_clock" "this" {
  time_zone_name = "Europe/Amsterdam"
}

resource "routeros_system_ntp_client" "this" {
  enabled = true
  servers = ["0.nl.pool.ntp.org", "1.nl.pool.ntp.org"]
}

# --- Management: HTTPS (Terraform), WinBox and SSH, from the LAN only; the rest off ---------------

locals {
  services = {
    www-ssl = { port = 443, disabled = false }
    winbox  = { port = 8291, disabled = false }
    ssh     = { port = 22, disabled = false }
    www     = { port = 80, disabled = true }
    api     = { port = 8728, disabled = true }
    api-ssl = { port = 8729, disabled = true }
    ftp     = { port = 21, disabled = true }
    telnet  = { port = 23, disabled = true }
  }
}

resource "routeros_ip_service" "this" {
  for_each    = local.services
  numbers     = each.key
  port        = each.value.port
  disabled    = each.value.disabled
  address     = local.lan_subnet
  certificate = each.key == "www-ssl" ? "router" : null # Made by bootstrap.rsc.
}

# MAC WinBox and neighbour discovery only on the LAN, not towards Odido.
resource "routeros_tool_mac_server" "this" {
  allowed_interface_list = routeros_interface_list.lan.name
}

resource "routeros_tool_mac_server_winbox" "this" {
  allowed_interface_list = routeros_interface_list.lan.name
}

resource "routeros_ip_neighbor_discovery_settings" "this" {
  discover_interface_list = routeros_interface_list.lan.name
}

# --- UPnP and NAT-PMP ------------------------------------------------------------------------
# Off: only the forwards in firewall.tf. On, any device on the LAN can open ports itself, as on the
# Zyxel now (Tailscale, the NAS's torrent client, something on .128 with UDP 9308). Tailscale works
# without it, possibly through a relay.

locals {
  enable_upnp = false
}

resource "routeros_ip_upnp" "this" {
  enabled                          = local.enable_upnp
  allow_disable_external_interface = false
}

resource "routeros_ip_upnp_interfaces" "this" {
  for_each  = local.enable_upnp ? { external = routeros_interface_vlan.wan.name, internal = routeros_interface_bridge.lan.name } : {}
  type      = each.key
  interface = each.value
}

resource "routeros_ip_nat_pmp" "this" {
  enabled = local.enable_upnp
}

resource "routeros_ip_nat_pmp_interfaces" "this" {
  for_each  = local.enable_upnp ? { external = routeros_interface_vlan.wan.name, internal = routeros_interface_bridge.lan.name } : {}
  type      = each.key
  interface = each.value
}
