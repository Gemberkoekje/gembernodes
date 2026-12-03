# The minimum by hand, after "/system reset-configuration no-defaults=yes skip-backup=yes": just enough
# for Terraform to reach the router over HTTPS. bootstrap.tf adopts these objects on the first apply.
#
# Connect WinBox to the router's MAC address (Neighbors tab), open New Terminal and paste this.
# Keep your PC off the Zyxel meanwhile: both would be 192.168.1.1.

/interface bridge add name=bridge comment=LAN
/interface bridge port add bridge=bridge interface=ether2
/interface bridge port add bridge=bridge interface=ether3
/interface bridge port add bridge=bridge interface=ether4
/interface bridge port add bridge=bridge interface=ether5
/ip address add address=192.168.1.1/24 interface=bridge comment=LAN

# A self-signed certificate for the REST API (www-ssl). Signing takes a few seconds.
/certificate add name=router common-name=router key-usage=digital-signature,key-encipherment,tls-server days-valid=3650
/certificate sign router
/ip service set www-ssl certificate=router disabled=no

# Which radio is which band: if 2.4 GHz isn't wifi2, swap the two in wifi.tf (local.radios).
/interface wifi radio print

# Last, by hand: a new admin password. Make it in 1Password first, as the password of the item
# mikrotik-router. /password asks for the old one, which is on the sticker.
#   /password
