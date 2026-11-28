# Mosquitto

The MQTT broker for Home Assistant and the devices that speak MQTT. The first is the SONOFF
SenseGuard Presence Core 24G (SNWF-06P24) presence sensor, which announces itself to Home Assistant
through MQTT discovery.

- **Reached at:** `192.168.1.237:1883` from the LAN and Tailscale (MetalLB), and
  `mosquitto.mosquitto.svc.cluster.local:1883` in the cluster. Plain MQTT, no TLS. The router
  forwards nothing here.
- **Image:** `eclipse-mosquitto:<release>-alpine`, pinned in [deployment.yaml](deployment.yaml)
  (twice: the broker and its `passwords` init container). Dependabot bumps it.
- **Namespace `mosquitto`**, pod security `restricted`. The pod runs on any node.

| What | Where |
|---|---|
| `mosquitto.conf` | [mosquitto.conf](mosquitto.conf) in Git, mounted read-only. A change restarts the broker |
| Users and passwords | 1Password item `mosquitto-secrets`. The init container hashes them into a password file in memory on every start |
| Retained messages (the devices' discovery configs and last states) | PVC `mosquitto-data` on the NAS (`infrastructure/pvcs/mosquitto.yaml`) |

## Users

| User | For | 1Password field |
|---|---|---|
| `homeassistant` | Home Assistant's MQTT integration | `HOMEASSISTANT_PASSWORD` |
| `devices` | The devices on the LAN: the SenseGuard sensor, and whatever comes next | `DEVICES_PASSWORD` |

There are no ACLs: every user can read and write every topic. Anonymous clients are refused.

**To add a user:** add a field to the item, add it to the `passwords` init container in
[deployment.yaml](deployment.yaml) (an `env` entry and a `mosquitto_passwd -b` line), and merge.
A changed password needs only a restart once the operator has updated the Secret (a minute or so):
`kubectl -n mosquitto rollout restart deployment mosquitto`.

## Before the first deploy

Item `mosquitto-secrets` in the Gembercluster vault, with exactly these field labels:

- `HOMEASSISTANT_PASSWORD`
- `DEVICES_PASSWORD`

Make each with `openssl rand -hex 32`: the SenseGuard's form takes at most 64 characters, and hex
needs no quoting anywhere. A new field's label defaults to `text`: rename it, or the pod waits in
`CreateContainerConfigError` (and the cluster's "pod stuck" alert emails after 15 minutes).

## Deploying

```bash
flux reconcile kustomization flux-system --with-source
kubectl -n mosquitto get pods,svc,pvc       # 1/1 Running, EXTERNAL-IP 192.168.1.237, PVC Bound
kubectl -n mosquitto logs deploy/mosquitto  # "Opening ipv4 listen socket on port 1883", no errors
```

To watch everything on the broker (10 seconds):

```bash
kubectl -n mosquitto exec deploy/mosquitto -- \
  mosquitto_sub -h localhost -u homeassistant -P '<HOMEASSISTANT_PASSWORD>' -t '#' -v -W 10
```

## Home Assistant

Settings → Devices & services → Add integration → **MQTT** (Dutch UI: Instellingen → Apparaten &
diensten → Integratie toevoegen):

| Field | Value |
|---|---|
| Broker | `mosquitto.mosquitto.svc.cluster.local` |
| Port | `1883` |
| Username | `homeassistant` |
| Password | `HOMEASSISTANT_PASSWORD` from the item |

Discovery is on by default, with the prefix `homeassistant`: devices that publish their configs
there appear under the MQTT integration by themselves. Home Assistant resolves the cluster name
through `dnsPolicy: ClusterFirstWithHostNet` (its own [deployment](../home-assistant/deployment.yaml)).

## The SenseGuard sensor (SNWF-06P24)

On 192.168.1.71 (give it a DHCP reservation, like the lamps). Its web console is at
http://192.168.1.71: user `admin`, with the password set at its first login. Under Connection
Settings → MQTT:

| Setting | Value |
|---|---|
| Enable | on |
| Server | `192.168.1.237:1883` |
| Username | `devices` |
| Password | `DEVICES_PASSWORD` from the item |
| Client ID | empty (the device makes one) |
| TLS / CA | off |
| Home Assistant discovery | on |

SONOFF documents these as the RPC fields `enable`, `server`, `userName`, `pass`, `clientId`,
`ssl_ca` and `enable_ha`; the form's labels may differ. It reconnects by itself after a change,
without a restart. Its topics start with its device ID
(`sonoffsnwf06p24-<mac>`): `<id>/online` (retained, `offline` as last will), `<id>/status`,
and `<id>/rpc` for SONOFF's RPC calls. SONOFF's docs: https://help.sonoff.tech/docs/SNWF06P24_MQTT.
They don't list which entities its discovery creates; SONOFF says MQTT gives more than Matter
(presence and illuminance).

## Gotchas

- **A wrong password** shows in the broker's log as the client being refused ("not authorised").
  Mosquitto reads the password file only at start: after changing a password in 1Password, restart.
- **A stale discovery config** (a removed device keeps coming back in Home Assistant) is a retained
  message. Clear it with an empty retained message on its topic:
  `mosquitto_pub -h localhost -u homeassistant -P '...' -r -n -t 'homeassistant/<component>/<id>/config'`
  (in the pod, as above).
- **Mosquitto 2.1 deprecates `password_file`;** this setup uses its replacement, the password-file
  plugin (`global_plugin` in [mosquitto.conf](mosquitto.conf)), which reads the same file.
