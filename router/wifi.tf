# One network per radio, with the Zyxel's names and passwords (from 1Password, secrets/main.tf), so
# nothing has to be paired again: the lamps, the
# dishwasher and the sensor are 2.4 GHz only. WPA2 and WPA3 both, as now; WPS off. Channel and width
# on automatic, as on the Zyxel.

locals {
  # Which radio has which band on the hAP ax³. bootstrap.rsc prints it: swap these if it differs.
  radios = {
    "2ghz" = "wifi2"
    "5ghz" = "wifi1"
  }
}

resource "routeros_wifi_datapath" "lan" {
  name   = "lan"
  bridge = routeros_interface_bridge.lan.name # Adds each radio to the bridge as a dynamic port.
}

resource "routeros_wifi_security" "net" {
  for_each             = local.radios
  name                 = each.key
  authentication_types = ["wpa2-psk", "wpa3-psk"]
  passphrase           = module.secrets.wifi[each.key].password
  wps                  = "disable"
}

resource "routeros_wifi_configuration" "net" {
  for_each = local.radios
  name     = each.key
  mode     = "ap"
  ssid     = module.secrets.wifi[each.key].ssid
  country  = "Netherlands"

  datapath = {
    config = routeros_wifi_datapath.lan.name
  }
  security = {
    config = routeros_wifi_security.net[each.key].name
  }
}

resource "routeros_wifi" "radio" {
  for_each = local.radios
  name     = each.value
  disabled = false

  configuration = {
    config = routeros_wifi_configuration.net[each.key].name
  }

  # The lamps, dishwasher, sensor and airco are Wi-Fi only: their reservations must exist before they
  # connect, or they get a pool address.
  depends_on = [routeros_ip_dhcp_server_lease.static]
}
