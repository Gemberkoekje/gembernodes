# The firewall: MikroTik's own default rules (defconf), plus the forwards the Zyxel has now.

locals {
  traefik_ip     = "192.168.1.231" # MetalLB address of the cluster's Traefik (MAP.md)
  qbittorrent_ip = "192.168.1.235" # MetalLB address of qBittorrent's peer port (apps/zeef/qbittorrent.yaml)
  nas_ip         = "192.168.1.211"

  # Every key a rule below may use, so the list has one type; unset keys stay null.
  rule_keys = {
    chain                = null
    action               = null
    protocol             = null
    dst_port             = null
    connection_state     = null
    connection_nat_state = null
    in_interface_list    = null
    hw_offload           = null
  }

  # Applied in this order (routeros_move_items below). The names are also the rules' comments, by which
  # bootstrap.tf adopts the ones bootstrap.rsc made.
  filter_rules = [for r in [
    # To the router itself: answers to its own traffic, and anything from the LAN. The rest is dropped,
    # so the REST API, WinBox and SSH are LAN only.
    { name = "input-established", chain = "input", action = "accept", connection_state = "established,related,untracked" },
    { name = "input-invalid", chain = "input", action = "drop", connection_state = "invalid" },
    { name = "input-icmp", chain = "input", action = "accept", protocol = "icmp" },
    { name = "input-not-lan", chain = "input", action = "drop", in_interface_list = "!LAN" },

    # Through the router: everything outward; inward only what a dst-nat rule below forwards.
    { name = "forward-fasttrack", chain = "forward", action = "fasttrack-connection", connection_state = "established,related", hw_offload = true },
    { name = "forward-established", chain = "forward", action = "accept", connection_state = "established,related,untracked" },
    { name = "forward-invalid", chain = "forward", action = "drop", connection_state = "invalid" },
    { name = "forward-wan-not-forwarded", chain = "forward", action = "drop", connection_state = "new", connection_nat_state = "!dstnat", in_interface_list = "WAN" },
  ] : merge(local.rule_keys, r)]
}

resource "routeros_ip_firewall_filter" "rule" {
  for_each = { for r in local.filter_rules : r.name => r }

  chain                = each.value.chain
  action               = each.value.action
  protocol             = each.value.protocol
  dst_port             = each.value.dst_port
  connection_state     = each.value.connection_state
  connection_nat_state = each.value.connection_nat_state
  in_interface_list    = each.value.in_interface_list
  hw_offload           = each.value.hw_offload
  comment              = each.key

  # "Drop all but LAN" must not exist before the bridge is in LAN, or the first apply locks itself out.
  depends_on = [routeros_interface_list_member.lan, routeros_interface_list_member.wan]
}

resource "routeros_move_items" "filter" {
  resource_path = "/ip/firewall/filter"
  sequence      = [for r in local.filter_rules : routeros_ip_firewall_filter.rule[r.name].id]
}

# --- NAT --------------------------------------------------------------------------------------
# These rules don't overlap, so their order doesn't matter.

resource "routeros_ip_firewall_nat" "masquerade" {
  chain              = "srcnat"
  action             = "masquerade"
  out_interface_list = routeros_interface_list.wan.name
  comment            = "masquerade" # bootstrap.rsc's; bootstrap.tf finds it by this
}

# 80 and 443 to Traefik, as on the Zyxel. dst-address-type=local catches the public address from
# outside and from the LAN alike (hairpin); 192.168.1.1 is excluded so its own HTTPS (the REST API)
# stays reachable.
resource "routeros_ip_firewall_nat" "traefik" {
  chain            = "dstnat"
  action           = "dst-nat"
  dst_address_type = "local"
  dst_address      = "!${local.router_ip}"
  protocol         = "tcp"
  dst_port         = "80,443"
  to_addresses     = local.traefik_ip
  comment          = "Kubernetes cluster (Traefik)"
}

# Hairpin: a LAN client (or a pod, such as cert-manager checking its HTTP-01 challenge) that visits
# *.gemberkoekje.nl reaches Traefik through the public address; without this rule Traefik would reply
# straight to the client and the connection would break.
resource "routeros_ip_firewall_nat" "traefik_hairpin" {
  chain         = "srcnat"
  action        = "masquerade"
  src_address   = local.lan_subnet
  dst_address   = local.traefik_ip
  out_interface = routeros_interface_bridge.lan.name
  protocol      = "tcp"
  dst_port      = "80,443"
  comment       = "Hairpin to Traefik"
}

# qBittorrent's peer port, TCP and UDP: the Service qbittorrent-peers in apps/zeef/qbittorrent.yaml,
# which keeps the peers' own addresses. Without it, qBittorrent only reaches peers that accept
# incoming connections themselves.
resource "routeros_ip_firewall_nat" "qbittorrent" {
  for_each          = toset(["tcp", "udp"])
  chain             = "dstnat"
  action            = "dst-nat"
  in_interface_list = routeros_interface_list.wan.name
  protocol          = each.key
  dst_port          = "49160"
  to_addresses      = local.qbittorrent_ip
  comment           = "qBittorrent peers (${each.key})"
}

# A torrent client on the NAS (libtorrent 1.2.18, port 6881), which opened this on the Zyxel itself
# through UPnP. Not the cluster's qBittorrent (libtorrent 2.0, above).
resource "routeros_ip_firewall_nat" "nas_torrent" {
  for_each          = toset(["tcp", "udp"])
  chain             = "dstnat"
  action            = "dst-nat"
  in_interface_list = routeros_interface_list.wan.name
  protocol          = each.key
  dst_port          = "6881"
  to_addresses      = local.nas_ip
  comment           = "NAS torrent client (${each.key})"
}
