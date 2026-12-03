# Everything secret or personal, from the 1Password item mikrotik-router in the Gembercluster vault
# (this repository is public). A module of its own so tests/ can replace it with made-up values.
#
# The item: a Login, with the router's username and password, and these sections (only fields inside a
# section are read):
#   wan    mac       the Zyxel's WAN MAC (optional)
#   2ghz   ssid      the 2.4 GHz network name, exactly as on the Zyxel
#          password  its Wi-Fi password
#   5ghz   ssid, password: the same for 5 GHz
#   dhcp   <name>    one field per DHCP reservation in ../network.tf, with the device's MAC

terraform {
  required_providers {
    onepassword = {
      source = "1Password/onepassword"
    }
  }
}

data "onepassword_vault" "gembercluster" {
  name = "Gembercluster"
}

data "onepassword_item" "router" {
  vault = data.onepassword_vault.gembercluster.uuid
  title = "mikrotik-router"
}

locals {
  sections = data.onepassword_item.router.section_map
}

output "router_username" {
  value = data.onepassword_item.router.username
}

output "router_password" {
  value     = data.onepassword_item.router.password
  sensitive = true
}

output "wan_mac" {
  description = "null when the item has no wan/mac field."
  value       = try(local.sections["wan"].field_map["mac"].value, null)
  sensitive   = true
}

output "wifi" {
  description = "Band (2ghz, 5ghz) => ssid and password."
  value = {
    for band in ["2ghz", "5ghz"] : band => {
      ssid     = local.sections[band].field_map["ssid"].value
      password = local.sections[band].field_map["password"].value
    }
  }
  sensitive = true
}

output "dhcp_macs" {
  description = "Reservation name => MAC."
  value       = { for name, field in try(local.sections["dhcp"].field_map, {}) : name => field.value }
  sensitive   = true
}

output "dhcp_names" {
  description = "The reservation names in the item (the field labels aren't secret)."
  value       = keys(try(local.sections["dhcp"].field_map, {}))
}
