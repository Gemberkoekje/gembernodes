# What bootstrap.rsc creates, adopted into the state on the first apply; after that these blocks do
# nothing. Import IDs are "field=value" lookups (the routeros provider's ImportStateCustomContext).
# A new resource that bootstrap.rsc doesn't create must not get an import block: the import would
# fail on an object that doesn't exist.

variable "adopt_bootstrap" {
  description = "Import what bootstrap.rsc created. Only tests/ turn it off: OpenTofu can't import in a test."
  type        = bool
  default     = true
}

locals {
  adopt = var.adopt_bootstrap ? toset(["bootstrap"]) : toset([])

  # The firewall rules bootstrap.rsc adds, by the comment it gives them.
  bootstrap_filter_rules = [
    "input-established", "input-invalid", "input-icmp", "input-not-lan",
    "forward-fasttrack", "forward-established", "forward-invalid", "forward-wan-not-forwarded",
  ]
}

import {
  for_each = local.adopt
  to       = routeros_interface_list.wan
  id       = "name=WAN"
}

import {
  for_each = local.adopt
  to       = routeros_interface_list.lan
  id       = "name=LAN"
}

import {
  for_each = local.adopt
  to       = routeros_interface_vlan.wan
  id       = "name=odido"
}

import {
  for_each = local.adopt
  to       = routeros_interface_list_member.wan
  id       = "interface=odido"
}

import {
  for_each = local.adopt
  to       = routeros_ip_dhcp_client.wan
  id       = "interface=odido"
}

import {
  for_each = local.adopt
  to       = routeros_interface_bridge.lan
  id       = "name=bridge"
}

import {
  for_each = var.adopt_bootstrap ? toset(local.lan_ports) : toset([])
  to       = routeros_interface_bridge_port.lan[each.key]
  id       = "interface=${each.key}"
}

import {
  for_each = local.adopt
  to       = routeros_interface_list_member.lan
  id       = "interface=bridge"
}

import {
  for_each = local.adopt
  to       = routeros_ip_address.lan
  id       = "address=${local.router_ip}/24"
}

import {
  for_each = local.adopt
  to       = routeros_ip_pool.lan
  id       = "name=lan"
}

import {
  for_each = local.adopt
  to       = routeros_ip_dhcp_server.lan
  id       = "name=lan"
}

import {
  for_each = local.adopt
  to       = routeros_ip_dhcp_server_network.lan
  id       = "address=${local.lan_subnet}"
}

import {
  for_each = var.adopt_bootstrap ? toset(local.bootstrap_filter_rules) : toset([])
  to       = routeros_ip_firewall_filter.rule[each.key]
  id       = "comment=${each.key}"
}

import {
  for_each = local.adopt
  to       = routeros_ip_firewall_nat.masquerade
  id       = "comment=masquerade"
}

# The radios are built in: the provider can't create them, only adopt them.
import {
  for_each = var.adopt_bootstrap ? local.radios : {}
  to       = routeros_wifi.radio[each.key]
  id       = "name=${each.value}"
}
