# The router's base configuration, without secrets: internet, LAN, DHCP, firewall, and HTTPS for
# tofu-controller. The router runs it once, from its phone setup (README.md, "When it arrives"):
#
#   /tool fetch url="https://raw.githubusercontent.com/Gemberkoekje/gembernodes/main/router/bootstrap.rsc" dst-path=bootstrap.rsc
#   /system reset-configuration no-defaults=yes keep-users=yes skip-backup=yes run-after-reset=bootstrap.rsc
#
# The reset wipes everything but the users (so the admin password from 1Password stays), and runs this
# at boot, with a limit of two minutes. Once the cables are on the ONT and the LAN, everything wired is
# online. The cluster then applies the rest from this folder (Wi-Fi, reservations, forwards).
# bootstrap.tf adopts what this creates: names and comments here must match the .tf files.

:log info "bootstrap: start"

# This runs at boot: wait for the ethernet ports.
:local tries 0
:while ([:len [/interface ethernet find]] < 5) do={
  :if ($tries >= 60) do={
    :log error "bootstrap: the ethernet ports never appeared"
    :error "no ethernet ports"
  }
  :delay 1s
  :set tries ($tries + 1)
}

# --- Internet: ether1 with the Zyxel's WAN MAC (Odido may tie the line to it), VLAN 300, DHCP ---
/interface ethernet set [find default-name=ether1] mac-address=D4:1A:D1:A6:41:3B comment="To the Odido ONT"
/interface vlan add name=odido interface=ether1 vlan-id=300 comment="Odido internet"
/interface list add name=WAN
/interface list add name=LAN
/interface list member add list=WAN interface=odido
/ip dhcp-client add interface=odido add-default-route=yes use-peer-dns=no use-peer-ntp=no comment=Odido disabled=no

# --- LAN: ether2-5 bridged, 192.168.1.1/24 -------------------------------------------------------
/interface bridge add name=bridge comment=LAN
/interface bridge port add bridge=bridge interface=ether2
/interface bridge port add bridge=bridge interface=ether3
/interface bridge port add bridge=bridge interface=ether4
/interface bridge port add bridge=bridge interface=ether5
/interface list member add list=LAN interface=bridge
/ip address add address=192.168.1.1/24 interface=bridge comment=LAN

/ip dns set servers=1.1.1.1,8.8.8.8 allow-remote-requests=no
/ipv6 settings set disable-ipv6=yes

# --- DHCP: the pool skips .50-.99 (the reservations, which tofu-controller adds). A short lease for
# now, so devices move to their reservation soon; tofu-controller sets one day. ---
/ip pool add name=lan ranges=192.168.1.2-192.168.1.49,192.168.1.100-192.168.1.199
/ip dhcp-server add name=lan interface=bridge address-pool=lan lease-time=10m disabled=no
/ip dhcp-server network add address=192.168.1.0/24 gateway=192.168.1.1 dns-server=1.1.1.1,8.8.8.8

# --- Firewall: MikroTik's default rules, as in firewall.tf (the comments are their names there) ---
/ip firewall filter
add chain=input action=accept connection-state=established,related,untracked comment=input-established
add chain=input action=drop connection-state=invalid comment=input-invalid
add chain=input action=accept protocol=icmp comment=input-icmp
add chain=input action=drop in-interface-list=!LAN comment=input-not-lan
add chain=forward action=fasttrack-connection connection-state=established,related hw-offload=yes comment=forward-fasttrack
add chain=forward action=accept connection-state=established,related,untracked comment=forward-established
add chain=forward action=drop connection-state=invalid comment=forward-invalid
add chain=forward action=drop connection-state=new connection-nat-state=!dstnat in-interface-list=WAN comment=forward-wan-not-forwarded
/ip firewall nat add chain=srcnat action=masquerade out-interface-list=WAN comment=masquerade

# MAC WinBox and neighbour discovery only on the LAN, not towards Odido.
/tool mac-server set allowed-interface-list=LAN
/tool mac-server mac-winbox set allowed-interface-list=LAN
/ip neighbor discovery-settings set discover-interface-list=LAN

# --- HTTPS for tofu-controller (the REST API), with a self-signed certificate. Signing takes a few
# seconds; www-ssl only takes the certificate once it's signed, so this tries for a minute. ---
/certificate add name=router common-name=router key-usage=digital-signature,key-encipherment,tls-server days-valid=3650
/certificate sign router
:local https false
:for i from=1 to=30 do={
  :if (!$https) do={
    :do {
      /ip service set www-ssl certificate=router disabled=no
      :set https true
    } on-error={ :delay 2s }
  }
}
:if ($https) do={ :log info "bootstrap: done" } else={ :log error "bootstrap: done, but HTTPS (www-ssl) is off" }
