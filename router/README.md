# Router: the MikroTik hAP ax³, as Terraform

Replaces the Odido Zyxel DX5401-B1 with the same settings: LAN 192.168.1.1/24, DHCP with the
reservations, 80/443 to Traefik (192.168.1.231), the same Wi-Fi names and passwords. Terraform with
the [terraform-routeros](https://registry.terraform.io/providers/terraform-routeros/routeros/latest)
provider, over the router's REST API. Flux doesn't touch this folder: you run `terraform apply`
yourself, from the LAN.

| File | What |
|---|---|
| `network.tf` | Internet (VLAN 300 on ether1, DHCP), LAN bridge (ether2-5), DHCP server and reservations, DNS, IPv6 off |
| `firewall.tf` | MikroTik's default firewall, NAT, 80/443 to Traefik (with hairpin), 6881 to the NAS |
| `wifi.tf` | One network per radio, WPA2/WPA3, WPS off |
| `system.tf` | Name, clock, NTP, management (LAN only), UPnP/NAT-PMP (off) |
| `secrets.tf`, `secrets/` | Everything secret or personal, read from 1Password |
| `bootstrap.rsc`, `bootstrap.tf` | The few things done by hand so Terraform can connect, and their adoption |
| `tests/` | A plan against mock providers with made-up secrets, run by CI |

## Secrets: the 1Password item `mikrotik-router`

This repository is public, so the passwords, the Wi-Fi names (they contain a name) and the MAC
addresses are in 1Password, in the Gembercluster vault. The item is a **Login**. Every field other
than username and password has to be inside a section, or Terraform doesn't see it:

| Section | Field | Value |
|---|---|---|
| | username | `admin` |
| | password | The router's admin password (bootstrap.rsc) |
| `wan` | `mac` | The Zyxel's WAN MAC (Systeeminformatie → WAN-informatie). Optional |
| `2ghz` | `ssid`, `password` | The 2.4 GHz network name and password, exactly as on the Zyxel |
| `5ghz` | `ssid`, `password` | The same for 5 GHz |
| `dhcp` | one per reservation | The device's MAC. The field labels are the names in `network.tf` (`Voorkamer`, `WC licht`, `Onbekend (.70)`...) |

The IP addresses of the reservations are in Git (`network.tf`); their MACs aren't. A new reservation
is a line in `network.tf` and a field in the `dhcp` section, with the same name. Without the field,
the plan stops and says so.

**Signing in.** Terraform reads the item as you, in one of two ways:

- **The 1Password desktop app** (unlock with Windows Hello). For now this takes the *beta* version of
  the app, with Settings → Developer → "Integrate with 1Password SDKs" turned on. Then
  `$env:OP_ACCOUNT = "<account name>"`: the name at the top of the app's sidebar.
- **A service account** that can read the Gembercluster vault: `$env:OP_SERVICE_ACCOUNT_TOKEN = "..."`.

**The state** (what Terraform manages, with every value in plain text) is in the cluster: the Secret
`default/tfstate-default-mikrotik-router`, with a Lease as the lock. Terraform reaches it through
`~/.kube/config`, the same as kubectl. It's not in Git and not on your PC.

## Before the router arrives

1. Install Terraform (`winget install Hashicorp.Terraform`).
2. Make the 1Password item (above), with a new generated password: bootstrap puts it on the router.
3. In this folder: `terraform init`. It installs the providers and connects to the state in the
   cluster.
4. Optional: confirm the VLAN. On the Zyxel, Netwerkinstelling → Breedband → `ETH_Internet`: its VLAN
   ID should be 300 (`wan_vlan_id` in `network.tf`).

## When it arrives

1. **Update RouterOS first**, with its factory config: ether1 into a LAN port of the Zyxel, your PC on
   ether2, WinBox. System → Packages → Check For Updates → latest *stable*, install. Then System →
   RouterBOARD → Upgrade, and reboot.
2. **Wipe it:** `/system reset-configuration no-defaults=yes skip-backup=yes`.
3. **Bootstrap:** your PC only on the MikroTik (ether2), with a fixed address 192.168.1.10/24 (there's
   no DHCP yet, and no Zyxel on the same cable: both would be 192.168.1.1). WinBox → Neighbors →
   connect by MAC address → New Terminal → paste `bootstrap.rsc`. Then `/password`, with the password
   from the 1Password item. If the radio print shows 2.4 GHz on `wifi1`, swap `local.radios` in
   `wifi.tf`.
4. **Cut over.** Terraform needs the router, the cluster (the state) and 1Password (the internet) at
   once, and both routers are 192.168.1.1, so this happens with the cables already moved. The
   internet is down until the apply is done, some 15 minutes:
   - The ONT cable from the Zyxel's WAN port to the MikroTik's ether1; the LAN cables (switch, NAS,
     nodes) to ether2-5. Zyxel off.
   - Your PC stays on the MikroTik's cable with 192.168.1.10 (the router and the cluster), and gets
     the internet from your phone's hotspot over Wi-Fi (1Password). The hotspot has its own subnet, so
     the two don't collide.
   - `terraform plan`, read it, then `terraform apply`.
   - Hotspot off, your PC's cable back to DHCP.
5. **Check:**
   - `/ip dhcp-client print` in WinBox: status `bound`, with a public address.
   - The same public IP as on the Zyxel's Systeeminformatie page? If not, point the DNS records of
     gemberkoekje.nl at the new one.
   - https://gemberkoekje.nl from your phone on 4G (the forward) *and* on Wi-Fi (the hairpin).
   - The lamps, dishwasher and sensor in Home Assistant (reservations .50-.71).
   - Tailscale: `tailscale status` on your PC or phone shows the cluster's subnet router as `direct`
     or `relay`. Relay works, just slower.
   - `terraform plan` once more: no changes.

Keep the Zyxel until it all works: putting it back is a matter of moving cables.

## Gotchas

- **Order matters in the firewall.** `routeros_move_items` puts the filter rules in the order of the
  list in `firewall.tf`; Terraform alone creates them in any order.
- **The hairpin rule** (`traefik_hairpin`) isn't just for convenience: cert-manager checks its
  HTTP-01 challenges through the public address from inside the cluster. Without it, certificates
  stop renewing.
- **The radios can't be created**, only adopted (the import blocks in `bootstrap.tf`).
- **"Drop all but LAN"** depends on the bridge being in the LAN list first, or Terraform would lock
  itself out halfway through the first apply.
- **Setting a MAC back:** removing `wan`/`mac` from the item doesn't give ether1 its own MAC back. Do
  that in WinBox (Interfaces → ether1 → Reset MAC Address).

## Not certain, check after cutover

- **VLAN 300** for Odido fibre comes from user reports, unless you confirmed it on the Zyxel. The
  Zyxel does show IPoE, which is plain DHCP. If `/ip dhcp-client print` stays at `searching`, the
  VLAN is the first suspect.
- **UPnP/NAT-PMP is off** (`local.enable_upnp` in `system.tf`). The Zyxel has it on, and three things
  used it: Tailscale (UDP 41641 from node .201), the NAS's torrent client (6881, now a fixed forward),
  and something on 192.168.1.128 (UDP 9308). If Tailscale is slow through its relay, or the .128
  device misbehaves, turn it on.
- **IPv6 is off**, as on the Zyxel's LAN. Whether Odido gives you IPv6 here is unknown.

## Testing

`terraform test` (after `terraform init -backend=false`, which skips the cluster) plans the whole
configuration against mock providers, with made-up values in place of the 1Password item. CI runs it,
with `terraform fmt -check` and `terraform validate`. It proves the configuration fits together, not
that the router accepts it.
