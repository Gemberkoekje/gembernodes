# Home Assistant

Local control of the Calex (Tuya) lamps and the living-room airco, and monitoring of the Itho
Daalderop boiler. The phases, decisions and open steps are in
[docs/home-assistant-plan.md](../../docs/home-assistant-plan.md).

- **Reached at:** https://homeassistant.lan.gemberkoekje.nl (Caddy, LAN and Tailscale only), or
  directly at http://192.168.1.201:8123. Other cluster apps:
  `http://homeassistant.home-automation.svc.cluster.local:8123`.
- **Image:** `ghcr.io/home-assistant/home-assistant:<release>`, pinned in
  [deployment.yaml](deployment.yaml) (twice: the app and its `prepare-config` init container).
- **Runs on gembernode-01**, on the node's own network (`hostNetwork`), so discovery works. Its
  namespace's pod security level is therefore `privileged`.

| What | Where |
|---|---|
| `configuration.yaml` | [configuration.yaml](configuration.yaml) in Git, mounted read-only. Change it here, never in the pod |
| Everything set up in the UI (`.storage`), and what the Marketplace installs (`custom_components`) | PVC `homeassistant-config` (local-path on gembernode-01) |
| HTTP server settings: trusted proxies for Caddy, IP bans | The UI (Settings → System → Network), so `.storage` on that PVC. Values [below](#http-server-settings) |
| Automations, scripts and scenes made in the UI | `automations.yaml`, `scripts.yaml`, `scenes.yaml` on the same PVC |
| History, logbook, statistics (the recorder) | Database `homeassistant` on the shared PostgreSQL |
| Backups | `/config/backups`: PVC `homeassistant-backups` on the NAS |
| Secrets | 1Password items `homeassistant-secrets` and `homeassistant-monitoring` (the second shared with `monitoring`) |
| Monitoring: Prometheus reads every entity; Grafana's alerts arrive here and on the phone; a warning when Grafana's heartbeat stops | [configuration.yaml](configuration.yaml) (`prometheus:`, `template:`, `automation git:`) and `infrastructure/monitoring`. [Below](#monitoring) |
| Our own Tuya Local device definitions | [tuya-local/](tuya-local/) in Git, copied into Tuya Local on every start (below) |
| MQTT devices (the SenseGuard presence sensor) | The MQTT integration, set up in the UI, against Mosquitto: [apps/mosquitto](../mosquitto/README.md), "Home Assistant" |
| The airco and its Woonkamer thermostat | Set up in the UI: Gree Climate, Versatile Thermostat (Marketplace), the `Buitentemperatuur` template helper and the `Airco overdag` schedule. [Below](#the-airco-and-the-woonkamer-thermostat) |
| The Shelly plugs (power and energy) | Set up in the UI (Shelly integration); the cluster plug's one-minute power average is in [configuration.yaml](configuration.yaml). [Below](#the-shelly-plugs) |
| The Calex PTZ camera | Its video and settings through Home Assistant's own Tuya integration (cloud, set up in the UI with the Calex app's QR code); its pan/tilt through Tuya Local and [our definition](#our-own-tuya-local-device-definitions). The camera has no local video. The Tuya integration also brings cloud copies of the lamps and the dishwasher: keep those disabled, since Tuya Local runs them. [Below](#the-calex-camera) |

## Before the first deploy

Do both before the PR merges. A missing 1Password item keeps the pod in
`CreateContainerConfigError`, and the cluster's "pod stuck" alerts start emailing after 15
minutes.

### 1. Database and login on the shared PostgreSQL

In DBeaver: open [create-database.sql](create-database.sql) on a connection to the database
`postgres` as `postgres`, with auto-commit on, and follow its steps (it makes the password too).
Or in psql:

```bash
psql -h 192.168.1.232 -U postgres -d postgres
```

```sql
CREATE ROLE homeassistant LOGIN;
\password homeassistant
CREATE DATABASE homeassistant OWNER homeassistant;
REVOKE CONNECT, TEMPORARY ON DATABASE homeassistant FROM PUBLIC;
```

Make the password with `openssl rand -hex 32` (hex keeps the URL below valid). Home Assistant
creates its own tables at its first start.

### 2. The 1Password item

Item `homeassistant-secrets` in the Gembercluster vault, with exactly this field label:

- `RECORDER_DB_URL`:
  `postgresql://homeassistant:<password from step 1>@postgresql.flux-system.svc.cluster.local:5432/homeassistant`

A new field's label defaults to `text`: rename it, or the Secret gets the key `text` and the pod
waits in `CreateContainerConfigError`.

## Deploying

```bash
flux reconcile kustomization flux-system --with-source
kubectl -n home-automation get pods,pvc -o wide        # 1/1 Running on gembernode-01, both PVCs Bound
curl -sI https://homeassistant.lan.gemberkoekje.nl     # 302 to /onboarding.html before onboarding
```

Then open https://homeassistant.lan.gemberkoekje.nl and onboard (plan, phase 2).

If every page through Caddy answers **400: Bad Request**, Home Assistant doesn't trust the address
Caddy's requests arrive from, or isn't set up for a proxy at all (a fresh install isn't). Its log
says which:

```bash
kubectl -n home-automation logs deploy/homeassistant | grep -i "proxy"
```

Fix it in the [HTTP server settings](#http-server-settings), from http://192.168.1.201:8123 (no
proxy in the way).

## HTTP server settings

Since 2026.11 these are set in the UI, under **Settings → System → Network** (Dutch UI:
Instellingen → Systeem → Netwerk), and kept in `.storage` on the config volume, so they are in Home
Assistant's backups. They used to be the `http:` block in `configuration.yaml`; the first start
imported that block, after which Home Assistant ignores it (and 2027.2 refuses it), so it is gone
from Git (NOTES.md, 2026-11-17). They should read:

| Setting | Value | Why |
|---|---|---|
| Use X-Forwarded-For | on | Caddy passes the client's address in that header |
| Trusted proxies | `10.42.0.0/16`, `192.168.1.201`, `192.168.1.202`, `192.168.1.203` | Caddy reaches the pod through the Service, which points at gembernode-01's own address (hostNetwork). So a request arrives from Caddy's pod address (the pod network, k3s's default cluster CIDR) when Caddy runs on gembernode-01, and otherwise from the node Caddy runs on: flannel masquerades pod traffic to node addresses. Home Assistant answers 400 to a proxied request from any other address |
| IP ban | on | Bans an address after the failed logins below (`ip_bans.yaml` on the volume; delete its line to lift a ban). With the header above that is the client's address, never Caddy's |
| Login attempts threshold | 5 | Off by default |

**Saving restarts Home Assistant on the new settings as a trial.** An admin then has to confirm
them within 5 minutes; otherwise Home Assistant restarts on the previous settings. Make changes from
http://192.168.1.201:8123, which works whatever the proxy settings say, so you can still reach the
confirmation if Caddy breaks.

**A fresh install** (not restored from a backup) starts with the defaults, which trust no proxy:
every page through Caddy answers 400. Onboard at http://192.168.1.201:8123 and enter these first.

## Monitoring

Two links with `infrastructure/monitoring`, both through Home Assistant's Service:

- **Home Assistant → Prometheus → Grafana.** Home Assistant's Prometheus integration (`prometheus:`
  in [configuration.yaml](configuration.yaml)) publishes every entity's current state at
  `/api/prometheus`. Prometheus reads it every minute (job `homeassistant` in
  `prometheus-release.yaml`) with the token of a Home Assistant user of its own, and keeps it 31
  days. Grafana's **Home Assistant** dashboard draws one graph per metric. Home Assistant names a
  sensor's metric after its device class and unit (`homeassistant_sensor_data_rate_kib_per_s` for
  the router's speeds), so a new device appears by itself. The alert **Prometheus can't read Home
  Assistant** fires after 15 minutes without a scrape.
- **Grafana → Home Assistant.** Every Grafana alert goes by email as before, and also to a Home
  Assistant webhook (contact point Email, in `grafana-alerting-provisioning.yaml`). The automation
  **Grafana alerts** (`automation git:` in [configuration.yaml](configuration.yaml), read-only in
  the UI) shows each one as a notification under the bell and pushes it to every phone with the
  Companion app; when the alert resolves, it clears the notification and replaces the push with
  "Resolved: …". Tapping the push opens Grafana (LAN and Tailscale only).
- **The Grafana watchdog.** Grafana is the only thing that sends alerts, so when it is down, or
  can't start, nothing tells you. It sends a heartbeat every 5 or 6 minutes: the rule **Grafana
  heartbeat**, which always fires, through its own contact point **Heartbeat** to a webhook of its own
  here (never by email). `template:` in [configuration.yaml](configuration.yaml) keeps the time of
  the last one (`sensor.grafana_heartbeat`). `binary_sensor.grafana_alerting` turns on (Problem)
  after 15 minutes without one. The automation **Grafana watchdog** then makes a notification under
  the bell and pushes "Grafana's alerting is down" to every phone, and "Grafana's alerting is back"
  when heartbeats return. The heartbeat travels the alerts' own path (rule evaluation, Grafana's
  Alertmanager, the webhook to here), so this also catches a Grafana that runs but whose alerts
  don't go out.

### Setting it up

Everything starts without these steps; until they're done Prometheus can't read Home Assistant
(that alert emails after 15 minutes) and the alerts only go by email.

1. **A user for Prometheus.** Settings → People → Add person (Dutch UI: Instellingen → Personen →
   Persoon toevoegen): name `Prometheus`, allowed to log in, username `prometheus`, a long random
   password, **not** an administrator. The Prometheus endpoint needs no admin rights.
2. **Its token.** In a private browser window, log in as `prometheus`. Open the profile (bottom
   left) → Security → Long-lived access tokens → Create token, named `Prometheus`, and copy it: it is
   shown once. Log out.
3. **A webhook ID:** `openssl rand -hex 32`.
4. **The 1Password item** `homeassistant-monitoring` in the Gembercluster vault, with exactly these
   field labels (a new field's label defaults to `text`: rename it):
   - `HOMEASSISTANT_TOKEN`: the token from step 2;
   - `GRAFANA_WEBHOOK_ID`: the ID from step 3.
5. **Restart** Home Assistant and Grafana once the operator has made the Secrets (a minute or so),
   so both read the webhook ID:
   ```bash
   kubectl -n home-automation get secret homeassistant-monitoring    # exists in both namespaces
   kubectl -n monitoring get secret homeassistant-monitoring
   kubectl -n home-automation rollout restart deployment homeassistant
   kubectl -n monitoring rollout restart deployment grafana
   ```
   Prometheus reads the token from its file at every scrape. If the dashboard's "Prometheus reads
   Home Assistant" still says No after a few minutes, restart it too
   (`kubectl -n monitoring rollout restart deployment prometheus-server`).

**To check:** the dashboard's top-left panel says Yes. In Grafana, Alerting → Contact points →
Email → Test sends a test alert to both the email address and Home Assistant: a notification
"TestAlert" appears under the bell and on the phone. A test alert never resolves, so dismiss that
one yourself.

**The watchdog** needs no setup of its own. The heartbeat's webhook ID is `GRAFANA_WEBHOOK_ID`
plus `-heartbeat`: [deployment.yaml](deployment.yaml) builds it as `GRAFANA_HEARTBEAT_WEBHOOK_ID`,
and Grafana's contact point Heartbeat builds the same URL. To check: Developer tools → States,
`sensor.grafana_heartbeat` is less than 7 minutes old, and `binary_sensor.grafana_alerting` is
`off`. Grafana's alert list shows **Grafana heartbeat** as firing: that is it working. To see the
warning for real, scale Grafana down for 16 minutes (Flux puts it back at its next reconcile, so
suspend the HelmRelease first: `flux suspend helmrelease grafana -n monitoring`, then `kubectl -n
monitoring scale deployment grafana --replicas 0`, and `flux resume helmrelease grafana -n
monitoring` afterwards).

### Gotchas

- **A wrong token counts as a failed login.** Five in a row ban the address Prometheus scrapes from
  (a pod address, or a node's when Prometheus runs on another node) in `ip_bans.yaml` on the volume;
  the log says "Login attempt or request with invalid authentication". Fix the token, delete that
  line, restart Home Assistant.
- **Pushes go to every phone** with the Companion app logged in to this Home Assistant
  (`notify.notify` without a target). For one phone, use its own action instead,
  `notify.mobile_app_<phone>` (Developer tools → Actions lists it). A wrong name there fails the
  whole loop, which is why it isn't used.
- **The bell's notifications don't survive a restart** of Home Assistant (they're kept in memory).
  The pushes on the phone stay.
- **Without the 1Password item** the webhook has the placeholder ID `not-configured`, reachable from
  the LAN and Tailscale only, and Grafana posts to an empty ID, which reaches nothing. The
  heartbeat doesn't arrive either, so 15 minutes after Home Assistant starts the watchdog warns
  that Grafana's alerting is down. That's true: no alert reaches Home Assistant then.
- **After a restart of Home Assistant** the watchdog counts its 15 minutes from the start, not from
  the last heartbeat, so it doesn't warn about the time Home Assistant itself was away. If Grafana
  is still silent then, it warns again (the bell's notification is gone after a restart).
- **What the watchdog can't see:** Home Assistant down too (the alert "Prometheus can't read Home
  Assistant" emails, if Grafana is up), the email side of Grafana's alerts (only the webhook is
  tested), or the whole house offline. An outside dead-man's switch on the contact point
  Heartbeat would cover those; there is none.
- **What is exported:** everything. To leave entities out, add a `filter:` (include or exclude by
  domain, entity or glob) under `prometheus:` in [configuration.yaml](configuration.yaml).

## Updating

- **Home Assistant:** bump the tag in both places in [deployment.yaml](deployment.yaml). Read the
  release notes' breaking changes first; a new release may migrate the recorder's tables, which
  takes a few minutes on the first start.
- **Community integrations** (tuya-local, the Itho integration, Versatile Thermostat) update from
  the **Marketplace** (Settings → Marktplaats): HACS, built into Home Assistant since 2026.11. It
  needs no install.
  Connecting it to GitHub (Settings → Devices & services → Marktplaats → Reconfigure) is only
  needed for custom repositories.
- **`configuration.yaml`:** edit it here; the content-hashed ConfigMap restarts Home Assistant.

## Our own Tuya Local device definitions

Tuya Local recognises a device by a definition file in `custom_components/tuya_local/devices`.
For a device it doesn't know, we keep our own in [tuya-local/](tuya-local/):

| File | Device |
|---|---|
| [joula_diamond_dishwasher.yaml](tuya-local/joula_diamond_dishwasher.yaml) | Joula "Diamond" mini dishwasher, 192.168.1.60 (mapped 2026-11-15; NOTES.md) |
| [calex_ptz_camera.yaml](tuya-local/calex_ptz_camera.yaml) | Calex PTZ camera, 192.168.1.72: only its pan/tilt buttons (2026-12-21; the file says why) |

A Tuya Local update from the Marketplace replaces that folder wholesale, so the `prepare-config`
init container copies these files back in on every start. Updates need a restart anyway, so the
files are back before Tuya Local loads. Its log says `installed Tuya Local definition <file>` or
`... is up to date`.

**To add one:** put the file in `tuya-local/`, with a name Tuya Local's own folder doesn't use,
and list it under `homeassistant-tuya-local-devices` in [kustomization.yaml](kustomization.yaml).
Tuya Local can't switch an existing device to another type: after the deploy, remove the device and
add it again, choosing the new type (the top suggestion). A change to an existing file needs
nothing more: the content-hashed ConfigMap restarts Home Assistant, which copies it in first. If
Tuya Local ever ships its own definition for one of these devices, delete ours.

## The airco and the Woonkamer thermostat

The Sinclair airco in the living room is a Gree unit; its vendor app, Ewpe Smart, keeps working
alongside. It is on 192.168.1.80 (a DHCP reservation on the router), MAC `58:0d:0d:3b:38:39`,
firmware V3.4.M. Added 2026-12-03.

- **Airco** (`climate.580d0d3b3839`): Home Assistant's own Gree Climate integration, local over
  the LAN (UDP 7000, the newer GCM encryption). It finds the airco by broadcast, which needs
  `hostNetwork`, and scans again every 5 minutes, so a new IP address heals itself (but see the
  gotchas). It takes whole degrees only. The airco beeps at every command, and the integration has no switch to silence it.
- **Woonkamer** (`climate.woonkamer_woonkamer`): a Versatile Thermostat of the type "over a
  climate". It reads the room from the Shelly H&T
  (`sensor.woonkamer_shellyhtg3_9070695beb00_temperatuur`) and steers the airco's setpoint, because
  the airco's own sensor sits up near the ceiling and reads about 2° high. **Set the temperature
  here, not on the airco.** The airco's display shows the setpoint Woonkamer sends, not the room
  target, so it often reads a degree or two above it.

| Setting | Value | Why |
|---|---|---|
| Self-regulation | Medium (corrects up to 2°) | Light stops at 1.5°, less than the airco's error |
| Regulation threshold and minimum period | 1° and 15 minutes | The airco takes whole degrees only; fewer commands, fewer beeps |
| AC mode | On | Heating and cooling |
| Auto fan | Off | The fan stays as it is set |
| Minimum, maximum, step | 16, 30 and 0.5 °C | The airco's range; the room target in half degrees |
| Outdoor temperature | `sensor.buitentemperatuur`: a template helper, `state_attr('weather.thuis', 'temperature')` (Met.no) | The form requires one; the regulation uses it a little |
| Presets (number entities on the device) | Heating: comfort 20, eco 18, boost 23, frost 16. Cooling: comfort 24, eco 26, boost 22 | They start at 30 °C |
| Follow underlying temperature changes (a switch) | Off | So a change on the remote or in the Ewpe app doesn't become Woonkamer's target. Woonkamer doesn't undo it either: it sends only when its own setpoint moves a whole degree from what it last sent, and an airco switched off on the remote stays off |

**When the Shelly stops reporting**, Woonkamer carries on with the last temperature it got: it
skips `unavailable` and `unknown`, and its safety mode never starts for a thermostat over a
climate (hard-coded off in 10.6.6, `feature_safety_manager.py`, VT issue #99). The regulation keeps
running on the frozen value, so its correction runs to the 2° limit: with comfort at 20 the airco
gets 22 (frozen below 20) or 18 (frozen above). After a restart without a reading it sends the plain
target. Woonkamer itself doesn't warn, so the automation **Shelly woonkamer stil**
(`automations.yaml`, id `shelly_woonkamer_stil`) does: when the Shelly's "Laatst gezien" is older
than 30 minutes, or its temperature is `unavailable`/`unknown`, for 5 minutes in a row, it creates a
notification here and pushes one to the phones (`notify.notify`, tag `shelly_woonkamer_stil`). Once
the Shelly reports again it dismisses the first and replaces the push with "weer terug". A restart
during the wait loses the "weer terug".

**At night and in an empty room** the automation **Airco woonkamer zuinig** (`automations.yaml`,
id `airco_woonkamer_zuinig`) puts Woonkamer on eco: outside the schedule helper **Airco overdag**
(`schedule.airco_overdag`, 08:00–23:00 every day), and when the living room's SenseGuard
(`binary_sensor.snwf_06p24_a735f4_occupancy`) has seen nobody for an hour. It goes back to comfort
once it is day and someone is in the living room, so at 08:00 it waits until you walk in. It only
moves between comfort and eco: a temperature set by hand, or boost, stays until night or an empty
room, frost always stays, and it does nothing while Woonkamer is off. In cooling, eco is the warmer
preset (26 °C), so the same automation works in summer.

**Heating or cooling** is switched by the automation **Airco woonkamer verwarmen of koelen**
(id `airco_woonkamer_seizoen`). Every morning at 07:00 it asks Met.no for today's high
(`weather.get_forecasts` on `weather.thuis`, daily). 24 °C or more: Woonkamer goes from heat to
cool; 16 °C or less: back to heat. Days in between change nothing, so it switches a few times a
year rather than daily. Each switch pushes a message to the phones (tag `airco_woonkamer_seizoen`).
It leaves Woonkamer alone when it is off or on another mode (auto, dry, fan only). The limits are
`koelen_vanaf` and `verwarmen_tot` in the automation's `variables`. A forecast, not the temperature
now, because spring and autumn have warm afternoons and cold nights: switching on the current
temperature would flip the mode twice a day.

- **The hour** is `leeg_minuten` in the automation's `trigger_variables`; the trigger's delay and
  the check in its actions both read it. An hour, because in its first week the sensor's empty
  spells in the daytime were mostly short (122 of 156 under 5 minutes) and the rest mostly 30–60
  minutes: kitchen, other rooms. Lowering at 30 minutes would drop the setpoint for a few minutes
  at a time, for two beeps and no saving.
- **The times** are in the helper: Settings → Devices & services → Helpers → Airco overdag →
  settings. Click a block to type its times; drag on an empty day to add one.

Gotchas:

- **Creating a Versatile Thermostat switches the airco off.** It starts in `off`, with every
  preset at 30 °C (log: "No previously saved temperature, setting to 30.0"). Set the presets first,
  then switch it to heat.
- **Woonkamer never resends a setpoint the airco missed.** It compares with what it last sent, not
  with the airco's setpoint. When the airco's IP address changes, Gree finds it again only at its
  next scan (up to 5 minutes; reloading the integration does it at once), and what Woonkamer sent
  in between is lost. The airco then keeps its old setpoint until Woonkamer's own value moves a
  degree. To fix it at once, set the airco (`climate.580d0d3b3839`) to Woonkamer's
  `regulated_target_temperature` attribute in Developer tools → Actions; Woonkamer ignores that
  change and carries on from there.
- **The Shelly stays on USB power.** On USB it reports about every 6 minutes; on battery much less
  often, and the regulation slows down with it.
- **Versatile Thermostat 11.0.0** (a pre-release on 2026-12-02) moves its configuration to a
  separate dashboard. Read its release notes before updating from 10.6.6.

## The Shelly plugs

Shelly Plug M Gen3s (a pack of four, the first two added 2026-12-17), on Home Assistant's Shelly
integration: local over the LAN, not over Matter. Each has a fixed address, set on the plug itself.

| Plug | Address | Powers |
|---|---|---|
| AircoPlug | 192.168.1.81 | The living-room airco. Only measures: Woonkamer ([above](#the-airco-and-the-woonkamer-thermostat)) controls the airco, so the switch stays on |
| GemberNodesPlug | 192.168.1.82 | **The whole cluster, Home Assistant included** |

- **Never switch GemberNodesPlug off.** Home Assistant runs on what it powers, so it can switch it
  off but never back on; only the button on the plug can. Keep its switch
  (`switch.woonkamer_gembernodesplug_gembernodes`) disabled in the UI (Settings → Entities), which
  keeps it out of dashboards, automations, scenes and "everything off in the living room"; power
  and energy keep working. On the plug's own page: Power on default **On** (so the cluster comes
  back after a power cut), no auto-off, Shelly Cloud off.
- **Its power is recorded as a one-minute average.** The cluster's load never stands still, so the
  plug reports a new power every 1 to 3 seconds: some 43,000 rows a day, more than twice the rest
  of Home Assistant together. The recorder skips the plug's power sensor, and
  `sensor.gembernodes_vermogen_minuutgemiddelde` (a filter sensor in
  [configuration.yaml](configuration.yaml): a time-weighted average, then at most one value a
  minute) is recorded instead, with long-term statistics. The energy (kWh) and the Energy
  dashboard are untouched, and Prometheus still gets the live power. Should another plug turn out
  as chatty (the airco's while it runs), give it the same pair: an `exclude` entry and a filter
  sensor.

## The Calex camera

The Calex PTZ camera is at 192.168.1.72 (a DHCP reservation). The only port it opens is 6668,
Tuya's control port: there is no RTSP or ONVIF, so its video comes only through Tuya's cloud.

- **Two integrations.** Home Assistant's own Tuya integration (cloud) gives the video
  (`camera.calex_ptz_camera`), the motion and recording switches and the picture settings. It has
  no pan/tilt: Tuya Local gives the 8 direction buttons and Pan stop, from
  [our definition](tuya-local/calex_ptz_camera.yaml).
- **A direction button keeps turning** until Pan stop, or until the camera reaches the end of its
  travel. `script.camera_pan_step` (in [configuration.yaml](configuration.yaml)) turns it for a
  moment and then stops it: `direction` is `up`, `up_right`, `right`, `down_right`, `down`,
  `down_left`, `left` or `up_left`; `seconds` is 0.5 when left out. For a dashboard button, make
  the tap action run the script with, for example, `direction: left`.
- **The switches stay on the cloud.** The camera ignores Tuya Local's status query. It answers
  only when asked for data points by number, and asking for many at once rebooted it 3 times
  (2026-12-21). Local switches would need that request on every poll (Tuya Local's `force`), and
  its numbers don't all match the usual ones (104 read off while the cloud's time watermark was
  on). Don't probe it with tinytuya.

## Restoring onto a fresh volume

The PVC lives on gembernode-01's disk. If that disk is lost, or Home Assistant has to move, restore
from the NAS: on a fresh install, onboarding offers **Restore from backup**; upload the newest
`.tar` from the QNAP share `gembernodes-pvcs/home-automation/homeassistant-backups/`. Onboard at
http://192.168.1.201:8123: until the backup brings back the [HTTP server settings](#http-server-settings),
Caddy's address answers 400. History is in
PostgreSQL and isn't in these backups; the nightly database dump covers it. To move to another node,
change the `nodeSelector` and delete the PVC `homeassistant-config` (Flux doesn't prune it) so it is
made again there.
