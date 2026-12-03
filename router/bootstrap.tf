# The objects bootstrap.rsc creates by hand, so Terraform can reach the router at all. These blocks
# adopt them into the state on the first apply; after that they're ordinary resources. Import IDs
# are "field=value" lookups (the provider's ImportStateCustomContext).

import {
  to = routeros_interface_bridge.lan
  id = "name=bridge"
}

import {
  for_each = toset(local.lan_ports)
  to       = routeros_interface_bridge_port.lan[each.key]
  id       = "interface=${each.key}"
}

import {
  to = routeros_ip_address.lan
  id = "address=${local.router_ip}/24"
}

# The radios are built in: the provider can't create them, only adopt them.
import {
  for_each = local.radios
  to       = routeros_wifi.radio[each.key]
  id       = "name=${each.value}"
}
