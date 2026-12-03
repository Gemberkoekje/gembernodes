# Router: the MikroTik hAP ax³, as OpenTofu

Replaces the Odido Zyxel DX5401-B1 with the same settings: LAN 192.168.1.1/24, DHCP with the
reservations, 80/443 to Traefik (192.168.1.231), the same Wi-Fi names and passwords. OpenTofu with the
[terraform-routeros](https://search.opentofu.org/provider/terraform-routeros/routeros/latest) provider,
over the router's REST API.

Two steps, neither needs a PC:

1. **`bootstrap.rsc`**, once, from the phone: the router downloads it from this repository, wipes
   itself and comes back with internet, the wired LAN, DHCP and the firewall. No secrets in it.
2. **tofu-controller**, in the cluster (`configuration/router-terraform.yaml`): plans this folder when
   `main` changes and every hour, and applies the plan by itself, with the secrets from 1Password. That adds the Wi-Fi, the
   reservations and the forwards, and puts back whatever changed on the router by hand.

| File | What |
|---|---|
| `network.tf` | Internet (VLAN 300 on ether1, DHCP), LAN bridge (ether2-5), DHCP server and reservations, DNS, IPv6 off |
| `firewall.tf` | MikroTik's default firewall, NAT, 80/443 to Traefik (with hairpin), 49160 to qBittorrent, 6881 to the NAS |
| `wifi.tf` | One network per radio, WPA2/WPA3, WPS off |
| `system.tf` | Name, clock, NTP, management (LAN only), UPnP/NAT-PMP (off) |
| `secrets.tf`, `secrets/` | Everything secret or personal, read from 1Password |
| `bootstrap.rsc` | The base configuration the router runs once (step 1) |
| `bootstrap.tf` | Adopts what `bootstrap.rsc` made into the state, on the first run |
| `tests/` | A plan against mock providers with made-up secrets, run by CI |

## Secrets: the 1Password item `mikrotik-router`

This repository is public, so the passwords, the Wi-Fi names (they contain a name) and the MAC
addresses of the devices are in 1Password, in the Gembercluster vault. tofu-controller reads them
through the Connect server, with Connect's own token. The item is a **Login**. Every field other than
username and password has to be inside a section, or OpenTofu doesn't see it:

| Section | Field | Value |
|---|---|---|
| | username | `admin` |
| | password | The router's admin password. Letters and digits only (generator: symbols off), so it pastes anywhere |
| `2ghz` | `ssid`, `password` | The 2.4 GHz network name and password, exactly as on the Zyxel |
| `5ghz` | `ssid`, `password` | The same for 5 GHz |
| `dhcp` | one per reservation | The device's MAC. The field labels are the names in `network.tf` (`Voorkamer`, `WC licht`, `Onbekend (.70)`...) |

The IP addresses of the reservations are in Git (`network.tf`); their MACs aren't. A new reservation
is a line in `network.tf` and a field in the `dhcp` section, with the same name. Without the field,
the plan stops and says so. The one MAC in Git is the Zyxel's WAN MAC, which ether1 takes over.

**The state** (what OpenTofu manages, with every value in plain text) is the Secret
`flux-system/tfstate-default-mikrotik-router`. Not in Git, not on a PC.

## Changing the router

Change the `.tf` files and merge to `main`. tofu-controller plans and applies it within minutes, once
Flux has the new commit. To run it again without a commit, from a PC with kubectl (PowerShell):
`kubectl -n flux-system annotate terraform mikrotik-router reconcile.fluxcd.io/requestedAt="$(Get-Date -Format o)" --overwrite`.

What it did, or why it failed: `kubectl -n flux-system describe terraform mikrotik-router` (the
conditions and events at the bottom). A change made by hand on the router (WinBox, the app) is undone
on the next run, unless OpenTofu doesn't manage that setting.

## Before the router arrives

1. Make the 1Password item (above), with a new generated password.
2. Merge this folder to `main`: the router downloads `bootstrap.rsc` from there. The Terraform object
   in `configuration/router-terraform.yaml` stays suspended until the router is in place.
3. Optional: confirm the VLAN. On the Zyxel, Netwerkinstelling → Breedband → `ETH_Internet`: its VLAN
   ID should be 300 (`wan_vlan_id` in `network.tf`, and in `bootstrap.rsc`).

## When it arrives

All from the phone, with 1Password on it. The internet is down from step 4 until step 5 is done.

1. **Power and internet.** The MikroTik's ether1 into a LAN port of the Zyxel (for the update). Join
   the MikroTik's own Wi-Fi with the name and password from its sticker, and open the MikroTik app (or
   http://192.168.88.1 in the phone's browser). Log in as `admin` with the sticker's password.
2. **Your password.** Terminal: `/password`, the sticker's password as the old one, the one from
   1Password as the new one. The reset below keeps it.
3. **Update RouterOS**, in the terminal:
   ```
   /system package update check-for-updates once
   /system package update install
   ```
   It reboots (a few minutes; rejoin its Wi-Fi). Then `/system routerboard upgrade` and `/system reboot`.
   While you're there, `/interface wifi radio print detail`: the radio with `2g-channels` (2.4 GHz)
   should be `wifi2`. If it's `wifi1`, swap the two in `local.radios` (`wifi.tf`) before step 5.
4. **Bootstrap**, one line in the terminal; answer `y`:
   ```
   /tool fetch url="https://raw.githubusercontent.com/Gemberkoekje/gembernodes/main/router/bootstrap.rsc" dst-path=bootstrap.rsc; /system reset-configuration no-defaults=yes keep-users=yes skip-backup=yes run-after-reset=bootstrap.rsc
   ```
   The router wipes itself and reboots with `bootstrap.rsc`. Its Wi-Fi is gone now; that's expected.
   While it reboots, **move the cables**: ether1 out of the Zyxel; the ONT cable from the Zyxel's WAN
   port to ether1; the LAN cables (switch, NAS, nodes) to ether2-5. Zyxel off.
5. **Start tofu-controller.** Within a few minutes the wired network has internet again (your PC is
   the quickest check). Then in the GitHub app, edit `configuration/router-terraform.yaml` on `main`:
   `suspend: true` → `suspend: false`, commit. Flux picks it up within a minute, and the first run
   takes some minutes more: the Wi-Fi comes back with the Zyxel's names, the reservations, and the
   forwards to Traefik, qBittorrent and the NAS.
6. **Check:**
   - https://gemberkoekje.nl from the phone on 4G (the forward) *and* on Wi-Fi (the hairpin).
   - The same public IP as on the Zyxel's Systeeminformatie page? If not, point the
     DNS records of gemberkoekje.nl at the new one.
   - The lamps, dishwasher and sensor in Home Assistant (reservations .50-.71). Devices that got a
     different address from the bootstrap move to their reservation within ten minutes (the
     bootstrap's short lease).
   - qBittorrent: the connection icon at the bottom of its web UI (hover it for the text) says
     connected, not firewalled. It can take a few minutes after the forward appears.
   - Tailscale: `tailscale status` on the PC or phone shows the cluster's subnet router as `direct`
     or `relay`. Relay works, just slower.
   - `kubectl -n flux-system get terraform mikrotik-router`: Ready.

Keep the Zyxel until it all works: putting it back is a matter of moving cables.

**If the wired network has no internet after step 4:** your PC on the LAN gets an address from the
MikroTik if the bootstrap ran (192.168.1.2-.49 or .100-.199). Open http://192.168.1.1 (WebFig; tofu-controller
switches plain HTTP off later), log in, and look at Log: the bootstrap writes `bootstrap: start` and
`bootstrap: done`. `/ip dhcp-client print` should say `bound`; see "Not certain" for `searching`. If
the PC gets no address at all, the bootstrap didn't run: the router is empty but for your user.
WinBox → Neighbors → connect by MAC → New Terminal → paste `bootstrap.rsc` by hand.

## Without tofu-controller, from a PC

For when tofu-controller is broken, or to see a plan first. Needs OpenTofu
(`winget install --exact --id=OpenTofu.Tofu`) and kubectl on the PC; uses the same state, and the
state's lock keeps the two from running at the same time.

1. Make `router/backend_local.tf` (gitignored), the backend tofu-controller adds by itself:
   ```hcl
   terraform {
     backend "kubernetes" {
       namespace     = "flux-system"
       secret_suffix = "mikrotik-router"
       config_path   = "~/.kube/config"
     }
   }
   ```
2. 1Password through Connect, in a second window: `kubectl -n flux-system port-forward svc/onepassword-connect 8080`.
3. In PowerShell, in `router/`:
   ```powershell
   $env:OP_CONNECT_HOST = "http://localhost:8080"
   $env:OP_CONNECT_TOKEN = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(
     (kubectl -n flux-system get secret onepassword-token -o jsonpath='{.data.token}')))
   tofu init
   tofu plan
   ```
   and `tofu apply` if the plan is what you want.

## Resetting the router again

After a new `bootstrap.rsc` (a reset, a replacement router), the state still describes the old
objects. Delete it, and the next run adopts the new ones again:
`kubectl -n flux-system delete secret tfstate-default-mikrotik-router`.

## Gotchas

- **`bootstrap.rsc` and `bootstrap.tf` go together.** The names and comments the bootstrap gives its
  objects are how `bootstrap.tf` finds them. Change one, change the other.
- **No import block for a new resource** the bootstrap doesn't make: the import of an object that
  doesn't exist fails.
- **Order matters in the firewall.** `routeros_move_items` puts the filter rules in the order of the
  list in `firewall.tf`.
- **The hairpin rule** (`traefik_hairpin`) isn't just for convenience: cert-manager checks its
  HTTP-01 challenges through the public address from inside the cluster. Without it, certificates
  stop renewing.
- **The radios can't be created**, only adopted (the import in `bootstrap.tf`).
- **Removing the Terraform object** leaves the router as it is; it doesn't wipe it.
- **A provider update** (Dependabot) reaches the router on the next run after its merge. CI only
  plans it against mock providers.
- **Setting a MAC back:** removing `mac_address` from ether1 doesn't give it its own MAC back. Do that
  in WinBox (Interfaces → ether1 → Reset MAC Address).

## Not certain, check after cutover

- **VLAN 300** for Odido fibre comes from user reports, unless you confirmed it on the Zyxel. The
  Zyxel does show IPoE, which is plain DHCP. If `/ip dhcp-client print` stays at `searching`, the
  VLAN is the first suspect.
- **The bootstrap's time limit.** MikroTik gives a `run-after-reset` script two minutes. This one
  normally takes seconds, but waits up to a minute for the ports and a minute for the certificate.
  If the log has `bootstrap: start` without `bootstrap: done`, paste it by hand (above).
- **UPnP/NAT-PMP is off** (`local.enable_upnp` in `system.tf`). The Zyxel has it on, and three things
  used it: Tailscale (UDP 41641 from node .201), the NAS's torrent client (6881, now a fixed forward),
  and something on 192.168.1.128 (UDP 9308). If Tailscale is slow through its relay, or the .128
  device misbehaves, turn it on.
- **IPv6 is off**, as on the Zyxel's LAN. Whether Odido gives you IPv6 here is unknown.

## Testing

`tofu init && tofu test` plans the whole configuration against mock providers, with made-up values in
place of the 1Password item. CI runs it, with `tofu fmt -check` and `tofu validate`. It proves the
configuration fits together, not that the router accepts it. OpenTofu can't import in a test, so the
tests turn the imports of `bootstrap.tf` off (`adopt_bootstrap`).
