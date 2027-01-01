# Map

What this repository holds and how the pieces connect. It describes the current state only. Why
things are the way they are lives in [NOTES.md](NOTES.md) (a dated log) and in the comments of the
manifests themselves. [CLAUDE.md](CLAUDE.md) says when to update this file.

## How it gets deployed

Flux watches `main`. [clusters/home/flux-system/gotk-sync.yaml](clusters/home/flux-system/gotk-sync.yaml)
points it at `clusters/home/`, which has one Flux Kustomization per folder. Each waits for the ones
before it:

```
namespaces ─► repos ─► infrastructure ─┬─► configuration
           │                           ├─► apps ─► ingress
           │                           └─► system-upgrade-plans
           └─► tailscale
```

| Folder | What's in it | Flux Kustomization |
|---|---|---|
| [namespaces/](namespaces/) | One Namespace per app or component | `namespaces` |
| [repos/](repos/) | The Helm repositories that the HelmReleases install from | `repos` |
| [infrastructure/](infrastructure/) | Shared services, one folder each (see below) | `infrastructure` |
| [infrastructure/tailscale/](infrastructure/tailscale/) | The Tailscale subnet router, applied on its own | `tailscale` |
| [infrastructure/system-upgrade-plans/](infrastructure/system-upgrade-plans/) | k3s upgrade Plans | `system-upgrade-plans` |
| [configuration/](configuration/) | Resources that need infrastructure's CRDs: the MetalLB address pool, cert-manager ClusterIssuers, Traefik's HSTS middleware, the PostgreSQL Cluster and Grafana's database in it, and the router's Terraform object | `configuration` |
| [apps/](apps/) | One folder per app | `apps` |
| [ingress/](ingress/) | The public routes: Gateway API HTTPRoutes, one `<app>-route.yaml` per app, plus the bare domain's redirect (`gemberkoekje-nl-route.yaml`) | `ingress` |
| [router/](router/) | The home router as OpenTofu: a MikroTik hAP ax³, to replace the Odido Zyxel (not in place yet). `bootstrap.rsc` is its base configuration, which the router fetches from GitHub once; the rest is applied by tofu-controller. Secrets and MACs come from the 1Password item `mikrotik-router`; the state is the Secret `flux-system/tfstate-default-mikrotik-router` | none: tofu-controller applies it, through the Terraform object `flux-system/mikrotik-router` in [configuration/router-terraform.yaml](configuration/router-terraform.yaml), suspended until the router is in place ([router/README.md](router/README.md)) |
| [archive/](archive/) | Manifests taken out of the cluster, kept just in case | none: not applied |

Every folder has a `kustomization.yaml` listing its files: a new file only deploys once it's listed
there. A new app usually touches four places: its Namespace in `namespaces/`, its folder in `apps/`,
its routes in `ingress/` (if public), and its NFS volumes in `infrastructure/pvcs/`.

## Network

The three k3s nodes are `gembernode-01` to `-03` (192.168.1.201–.203). All three are servers with
embedded etcd. MetalLB hands out 192.168.1.230–.239 in L2 mode
([configuration/ipaddresspool.yaml](configuration/ipaddresspool.yaml)).

| Address | What answers |
|---|---|
| 192.168.1.1 | The router: the Odido Zyxel for now, to be replaced by the MikroTik in [router/](router/). Forwards public 80/443 to Traefik and 25565 to the Skyseed PC. DHCP hands out .2–.199; the devices with a reservation (lamps, dishwasher, sensor, airco, the Skyseed PC) sit on .50–.90 |
| 192.168.1.90 | The Windows PC that hosts the Skyseed Minecraft server, not part of the cluster: the game on 25565 (public, `skyseed.gemberkoekje.nl`), its dashboard Crafty on 8443 (open to the nodes only, for Caddy) |
| 192.168.1.201:8123 | Home Assistant, on gembernode-01's own network (hostNetwork) |
| 192.168.1.211 | The QNAP NAS (NFS). It keeps a local backup and copies offsite nightly (Hybrid Backup Sync), which covers everything the cluster stores there. The volume holding the PVCs also gets a snapshot daily at 01:00 (Storage & Snapshots), from which single files can be restored |
| 192.168.1.231 | Traefik: the router forwards public 80/443 here. Also serves Grafana at `/grafana` and the SpaceTraders dashboard (LAN only) |
| 192.168.1.232 | PostgreSQL, for LAN clients: the Cluster's `postgres-lan` Service (in the cluster: `postgresql.flux-system.svc.cluster.local`) |
| 192.168.1.233 | print-manager-test (80, 631, 8100, 8101) |
| 192.168.1.234 | The Zeef web UIs, one port per app ([apps/zeef/README.md](apps/zeef/README.md)) |
| 192.168.1.235 | qBittorrent's peer port (49160) |
| 192.168.1.236 | Caddy, the LAN proxy for `*.lan.gemberkoekje.nl` |
| 192.168.1.237 | Mosquitto, the MQTT broker (1883, plain MQTT with a login) |

There are three ways in:

- **From the internet:** `*.gemberkoekje.nl` → public IP → router (80/443) → Traefik (.231) → an
  HTTPRoute in `ingress/` → the app's Service. The routes attach to the Gateway `traefik/public`
  (`infrastructure/traefik/gateway.yaml`), which has these listeners:
  - **`http`:** every host's redirect to HTTPS (308), plus the LAN-only paths below.
  - **`https-gemberkoekje-nl`:** the bare domain, shared by the apps that also answer on a path of
    it (`/adventureengine`, `/dnd`, `/plotboek`...). Every other path, `/` included, is the front
    page (`frontpage`): its `PathPrefix: /` loses to any longer path.
  - **`https-<app>`:** one per subdomain.

  cert-manager issues each HTTPS listener's certificate through `letsencrypt-gateway` (HTTP-01 via a
  temporary HTTPRoute).
- **On the LAN, by name:** `<app>.lan.gemberkoekje.nl` → Caddy (.236) →
  the in-cluster Service, or for `skyseed.lan` the Skyseed PC (.90). The routes are in
  [infrastructure/lan-proxy/Caddyfile](infrastructure/lan-proxy/Caddyfile). Caddy serves a wildcard
  certificate from `letsencrypt-lan` (DNS-01 via acme-dns) and puts Maintainerr behind a login. The
  router forwards nothing to these names.
- **Over Tailscale:** the subnet router (`gembercluster`) routes 192.168.1.200/29 (the nodes) and
  192.168.1.224/28 (the MetalLB addresses) to the tailnet. Away from home, LAN names and IPs work the
  same as at home. At home with Tailscale on, these narrower routes beat the home /24, so that
  traffic goes through the router pod too.

Reachable on the LAN by IP only: the SpaceTraders dashboard
(`http://192.168.1.231/spacetraders/dashboard/`) and Grafana (`http://192.168.1.231/grafana`).
Both are HTTPRoutes without a hostname on the `http` listener, behind a Traefik `lan-only`
Middleware that allows only 192.168.0.0/16 and 10.0.0.0/8. Dockhand listens on NodePort 30080 on
every node.

## Shared services the apps lean on

| Service | Where | Used by |
|---|---|---|
| **PostgreSQL**: one server, one database per app | A CloudNativePG Cluster, [configuration/postgresql-cluster.yaml](configuration/postgresql-cluster.yaml) (namespace `postgresql`, one instance, data on `qnap-nfs`). Its secrets and the `postgresql.flux-system` name (an ExternalName for `postgres-rw.postgresql`) are in [infrastructure/postgresql/](infrastructure/postgresql/) | Every app with a `ConnectionStrings__*` value in its 1Password item: adventureengine, armabotcs, bot-on-the-clocktower, charactercreator, datumprikker, dungeontable, ebi-cs-api, gemberfit, kasboek, klaverjas, kluskat, plotboek-generator and spacetraders. Also Home Assistant's recorder (`RECORDER_DB_URL`), Zeef's Sonarr, Radarr, Prowlarr, Seerr, Bazarr, Cleanuparr, AudioBookRequest and the Zeef app, and Grafana. Grafana's and the Zeef app's roles and databases are declared in Git (the Cluster's `managed.roles`, [configuration/grafana-database.yaml](configuration/grafana-database.yaml) and [configuration/zeef-database.yaml](configuration/zeef-database.yaml), passwords in the 1Password items `grafana-postgres` and `zeef-postgres`); the others were made by hand. Several wait for it in a `postgres` init container, on the server's major version |
| PostgreSQL backup | [infrastructure/postgresql-backup/](infrastructure/postgresql-backup/) | Nightly at 01:00 UTC, written to a `qnap-nfs` volume |
| SQLite backups | [apps/zeef/sqlite-backup.yaml](apps/zeef/sqlite-backup.yaml) | Nightly at 03:30 Amsterdam time: consistent copies of every SQLite database on `local-path` (Jellyfin, Chaptarr, Audiobookshelf, Maintainerr) to the `zeef/sqlite-backups` volume on the NAS. Restore steps in [apps/zeef/README.md](apps/zeef/README.md) |
| qBittorrent config backup | [apps/zeef/qbittorrent-config-backup.yaml](apps/zeef/qbittorrent-config-backup.yaml) | Nightly at 03:40: `qBittorrent.conf` and `categories.json` to `zeef/sqlite-backups` (`qbittorrent/`). It fails instead of copying a config that looks reset (no WebUI password, no API key, save path off `/data`), so "Backup is stale" reports it |
| **Secrets**: 1Password Connect and operator | [infrastructure/externalsecrets/](infrastructure/externalsecrets/) | Each `OnePasswordItem` (`vaults/Gembercluster/items/<name>`) becomes a Secret of the same name in its namespace. The items sit next to the app that uses them. [router/](router/) reads its item (`mikrotik-router`) without an operator Secret: the OpenTofu 1Password provider asks Connect (`onepassword-connect.flux-system:8080`) directly, with Connect's own token (`onepassword-token`) |
| Image pull secret `ghcr-login` | [infrastructure/reflector/](infrastructure/reflector/) | Reflector copies it into every namespace (a few apps also have their own copy as a `OnePasswordItem`) |
| **NFS volumes**: StorageClass `qnap-nfs` | [infrastructure/nfs-provisioner/](infrastructure/nfs-provisioner/) | Most PVCs, kept in [infrastructure/pvcs/](infrastructure/pvcs/) (one file per namespace). On the NAS at `/gembernodes-pvcs/<namespace>/<pvc>` |
| **Node disk**: StorageClass `local-path` | built into k3s | SQLite, which must stay off NFS: Jellyfin, Maintainerr, Audiobookshelf's config, Chaptarr. Also Home Assistant's config. Each pins its pod to one node. These volumes aren't on the NAS; the SQLite databases reach it through the nightly SQLite backups (row above), Home Assistant's config through its own backups |
| The Multimedia share | `infrastructure/pvcs/zeef.yaml` (static PV `multimedia-nfs`, PVC `zeef/multimedia`) | Zeef's media apps, mounted at `/data` (Jellyfin: `/media`, read-only) |
| **Certificates**: cert-manager | [infrastructure/certmanager/](infrastructure/certmanager/), issuers in [configuration/](configuration/) | The public Gateway's listeners (`letsencrypt-gateway`, Secrets in `traefik`) and Caddy's wildcard certificate (`letsencrypt-lan`) |

## Apps

| App | Folder → namespace | Reached at | Depends on |
|---|---|---|---|
| adventureengine | `apps/adventureengine` | `adventureengine.gemberkoekje.nl` | PostgreSQL, NFS volume (data protection keys) |
| armabotcs | `apps/armabotcs` | Discord bot, no web | PostgreSQL |
| beacon-test ([README](apps/beacon-test/README.md)) | `apps/beacon-test` | `beacon-test.gemberkoekje.nl` | Nothing: a test copy of Eos Frontier's Beacon for the Beacon phone app. No image: an init container downloads the source at a pinned commit from GitHub and runs `npm ci` into an `emptyDir`, so every start is fresh. Its admin login comes from the 1Password item `beacon-test-secrets` |
| bot-on-the-clocktower | `apps/bot-on-the-clocktower` | Bot, no web | PostgreSQL |
| bygalacticaccord | `apps/bygalacticaccord` | `bygalacticaccord.gemberkoekje.nl` | |
| charactercreator | `apps/charactercreator` | `charactercreator.gemberkoekje.nl` | PostgreSQL |
| cov-website | `apps/cov-website` | `cov-website.gemberkoekje.nl` | Mail (SMTP) |
| datumprikker | `apps/datumprikker` | `datumprikker.gemberkoekje.nl` | PostgreSQL |
| dockhand | `apps/dockhand` | NodePort 30080 | |
| dungeontable | `apps/dungeontable` | `dungeontable.gemberkoekje.nl` | PostgreSQL, NFS volumes (uploads, data protection keys) |
| ebi-cs-api, ebi-cs-frontend | `apps/ebi-cs-api`, `apps/ebi-cs-frontend` → both in `ebi-cs-api` | `ebi-cs-api.`, `ebi-frontend.gemberkoekje.nl` | PostgreSQL |
| fileserver (File Browser) | `apps/fileserver` → `file-server` | `fileserver.gemberkoekje.nl` | NFS volume |
| frontpage | `apps/frontpage` | `gemberkoekje.nl/` | Its own read-only ClusterRole (`apps/frontpage/rbac.yaml`): nodes, pods, Deployments, StatefulSets, node metrics (metrics-server) and the `flux-system` GitRepository, for the page's live cluster view |
| gemberfit ([README](apps/gemberfit/README.md)) | `apps/gemberfit` | `gemberfit.lan.gemberkoekje.nl` (LAN and Tailscale only, through Caddy; no public route on purpose: health data). An API for the phone, so not on Caddy's start page | PostgreSQL. 1Password item `gemberfit-secrets` (connection string and the phone's device token) |
| gembermarket ([README](apps/gembermarket/README.md)) | `apps/gembermarket` | `market.gemberkoekje.nl` | Nothing: the website of the game GemberMarket Logistics and the beta to download, both in one image served by Caddy. Image from the private repo Gemberkoekje/GemberMarket; its tag is the version of the beta on offer |
| hackerminigames | `apps/hackerminigames` | `hackerminigames.gemberkoekje.nl` | |
| home-assistant ([README](apps/home-assistant/README.md)) | `apps/home-assistant` → `home-automation` | `homeassistant.lan.gemberkoekje.nl` (LAN and Tailscale), 192.168.1.201:8123 | PostgreSQL (recorder), `local-path` on gembernode-01, NFS volume (backups). hostNetwork, so its namespace's pod security level is `privileged`. Prometheus reads its entities and Grafana posts its alerts to it (1Password item `homeassistant-monitoring`, also in `monitoring`), plus a heartbeat: Home Assistant warns on the phone when that stops (Grafana down, or its alerting stopped). Mosquitto, through the MQTT integration (set up in the UI) |
| healthcheck | `apps/healthcheck` → `cluster-healthcheck` | `healthcheck.gemberkoekje.nl` | A static page served by Caddy |
| kasboek ([README](apps/kasboek/README.md)) | `apps/kasboek` | `kasboek.lan.gemberkoekje.nl` (LAN and Tailscale only, through Caddy; no public route on purpose: bank data) | PostgreSQL. Enable Banking (outbound only, reads the ASN account; the bank sends the browser back to the LAN name). Image from the private repo Gemberkoekje/Kasboek. Prometheus reads its burndown at `/metrics` (cluster only: Caddy blocks it) with a token, for Grafana's daily warning below the line (1Password item `kasboek-monitoring`, also in `monitoring`) |
| klaverjas | `apps/klaverjas` | `samenspelers.gemberkoekje.nl` (`klaverjas.gemberkoekje.nl` and `gemberkoekje.nl/klaverjas` redirect there) | PostgreSQL, Mail (SMTP, optional: the shared `mail-secret`) |
| kluskat | `apps/kluskat` | `kluskat.gemberkoekje.nl` | PostgreSQL |
| mock | `apps/mock` | `mock.gemberkoekje.nl/<name>/`, a folder per design mock (no bare-domain path; `/` is a 404, so there is no list of mocks). The old addresses of the mocks that moved here redirect to their folder, keeping the path: `geneaducatie.gemberkoekje.nl`, `gemberkoekje.nl/geneaducatie`, `kris.gemberkoekje.nl`, `gemberkoekje.nl/kris`, `ltr-hud.gemberkoekje.nl` and `gemberkoekje.nl/ltr-hud` | NFS volume: every design mock in a folder of its own, served by Caddy with no line per mock, and copied in with [scripts/deploy-mock.sh](scripts/deploy-mock.sh) (not in Git). The other mock apps move here one by one, their old addresses redirecting ([docs/mock-site-plan.md](docs/mock-site-plan.md)) |
| mosquitto ([README](apps/mosquitto/README.md)) | `apps/mosquitto` | 192.168.1.237:1883 (LAN and Tailscale), `mosquitto.mosquitto.svc.cluster.local:1883` in the cluster | NFS volume (retained messages), 1Password item `mosquitto-secrets` (its users' passwords). Home Assistant and the LAN devices that speak MQTT (the SenseGuard presence sensor) log in to it |
| plotboek-generator | `apps/plotboek-generator` | `plotboek.gemberkoekje.nl` | PostgreSQL. A CronJob resets the demo at 04:00 (Amsterdam) |
| print-manager-test | `apps/print-manager-test` | 192.168.1.233 | NFS volume |
| qowaiv-mock | `apps/qowaiv-mock` | `qowaiv-mock.gemberkoekje.nl`, `gemberkoekje.nl/qowaiv-mock`; `qowaiv-preview.gemberkoekje.nl` (no bare-domain path: Jekyll links from the site root) | NFS volume: the new qowaiv.org (Qowaiv/Qowaiv#766), served by Caddy, which picks the site by hostname: the design mock (`/srv/mock`) and a test build of the real site (`/srv/preview`, with its own `404.html` for unknown pages, as on GitHub Pages). Both copied in with `kubectl cp` (not in Git) |
| spacetraders (API and web UI) | `apps/spacetraders` | LAN only (above) | **Switched off**: both deployments at 0 replicas, its alert rules paused; how to bring it back in its [README](apps/spacetraders/README.md). PostgreSQL (the database stays). Grafana reads its API (`infrastructure/monitoring`) |
| vortexplotboek | `ingress/vortexplotboek-route.yaml` → `vortexplotboek` | `vortexplotboek.gemberkoekje.nl`, `gemberkoekje.nl/vortexplotboek` | Redirects only, to `plotboek.the-vortex.nl` (the app runs on the-vortex cluster): no Service or pods, the Gateway answers them itself. The old app manifests are in `archive/vortexplotboek/` |
| **Zeef** (media stack) | `apps/zeef` ([README](apps/zeef/README.md)) | `<app>.lan.gemberkoekje.nl`, 192.168.1.234:`<port>` (the Zeef app itself: `zeef.lan.gemberkoekje.nl`, port 80) | PostgreSQL, the Multimedia share, `local-path`, the `zeef-stack` and `zeef-postgres` 1Password items. The Zeef app's image from Gemberkoekje/projects (`Zeef/`) |

Inside Zeef: Seerr sends requests to Sonarr and Radarr. They search through Prowlarr, download
through qBittorrent and tell Jellyfin about new files. Recyclarr sets their quality rules nightly,
Bazarr adds subtitles, Cleanuparr clears bad or stalled downloads and Maintainerr removes what's
been watched. For audiobooks, AudioBookRequest feeds Chaptarr, which uses Prowlarr and qBittorrent,
and Audiobookshelf plays them. The Zeef app (`zeef.yaml`) is the path for software and games: it
searches through Prowlarr, downloads through qBittorrent (categories `software` and `games`), streams
every finished file to ClamAV (`clamav.yaml`, a cluster-only Service with no UI and no LAN address)
and hardlinks what passes into `Software/` and `Games/` on the share. Most of these links are set in
the apps' own settings, not in the manifests: see the README; the Zeef app's are in its manifest.

App images mostly come from `ghcr.io/gemberkoekje/<app>`, built by each app's own repository.
Designs and runbooks live in Gemberkoekje/projects.

## Infrastructure

| Component | Folder | Role |
|---|---|---|
| MetalLB | `infrastructure/metallb` | LoadBalancer IPs (pool in `configuration/`) |
| Traefik | `infrastructure/traefik` | Public entry point on .231, serving the Gateway API routes. Also holds the public Gateway (`gateway.yaml`) |
| cert-manager | `infrastructure/certmanager` | Certificates |
| 1Password Connect | `infrastructure/externalsecrets` | Secrets from the `Gembercluster` vault |
| tofu-controller | `infrastructure/tofu-controller` | Runs OpenTofu for Terraform objects, in runner pods in `flux-system`. Its one user is the router ([router/](router/)) |
| Reflector | `infrastructure/reflector` | Copies `ghcr-login` into namespaces |
| CloudNativePG operator | `infrastructure/cloudnative-pg` → `cnpg-system` | Runs the PostgreSQL Cluster (`configuration/postgresql-cluster.yaml`) |
| PostgreSQL, backup | `infrastructure/postgresql`, `infrastructure/postgresql-backup` | The database's secrets, its in-cluster name, the old Bitnami data (kept for a rollback); the nightly dump |
| NFS CSI driver | `infrastructure/nfs-provisioner` | The `qnap-nfs` StorageClass |
| PVCs | `infrastructure/pvcs` | NFS volumes for the apps |
| Monitoring | `infrastructure/monitoring` | Prometheus, Grafana and Loki. Grafana Alloy (one pod per node, clustered) ships the container logs to Loki, and the Kubernetes events as `{job="kubernetes-events"}` (labelled `object_namespace`, not `namespace`, so they stay out of the log alerts). The "Kubernetes status" dashboard shows workloads, pods, events and pod logs, as Lens would. Prometheus also reads Home Assistant's entities and Kasboek's burndown, each with a token. Grafana keeps its database in PostgreSQL (it waits for it at start); its NFS volume only holds plugins. Dashboards are `dashboards/*.json`, loaded through `configMapGenerator`; alert rules are in `grafana-alerting-provisioning.yaml`. Every alert goes by email and to Home Assistant, which shows it and pushes it to the phone. The rule "Grafana heartbeat" always fires and goes only to Home Assistant (contact point Heartbeat), which warns on the phone after 15 minutes without one: the watchdog over Grafana, the only thing that sends alerts |
| Caddy LAN proxy | `infrastructure/lan-proxy` | `*.lan.gemberkoekje.nl` on .236. Restarts weekly to load the renewed certificate |
| Tailscale subnet router | `infrastructure/tailscale` | Tailnet access to the nodes and MetalLB IPs |
| kured | `infrastructure/kured` | Reboots nodes after updates, between 02:00 and 05:00 UTC |
| system-upgrade-controller | `infrastructure/system-upgrade`, `infrastructure/system-upgrade-plans` | k3s upgrades |

## Checks

- [scripts/validate.py](scripts/validate.py) builds every Flux Kustomization the way Flux does,
  checks the result against the schemas and renders the HelmReleases.
- [scripts/check_images.py](scripts/check_images.py) checks that the images a pull request adds or
  changes exist in their registries.
- [.github/workflows/validate.yaml](.github/workflows/validate.yaml) runs both on every pull request,
  and runs `validate.py` on pushes to `main`. Its `router` job checks [router/](router/) on both:
  `tofu fmt`, `validate`, and `test` (a plan against mock providers, with made-up secrets), with the
  OpenTofu version of tofu-controller's runner.
- [.github/dependabot.yml](.github/dependabot.yml) opens pull requests every Monday:
  - for newer image tags in `apps/` and `infrastructure/`, one per image across all folders;
  - for GitHub Actions, all in one;
  - for the router's OpenTofu providers (`router/`), all in one. tofu-controller applies them once
    merged.

  It leaves out:
  - the app images built by their own repositories (`ghcr.io/gemberkoekje/*`,
    `ghcr.io/eosfrontier/*`);
  - the linuxserver images (the Servarr apps, Bazarr, qBittorrent), whose tags it misreads, and
    which are bumped by hand;
  - Python's minor versions;
  - PostgreSQL's major versions: the `postgres` client images follow the server's, by hand;
  - the Helm charts: Dependabot can't read HelmReleases, and Flux follows their `x` ranges itself.

## Other documents

- [NOTES.md](NOTES.md): one dated entry per change (why, gotchas, what was tested), newest at the
  bottom.
- [docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md): the move to Traefik.
- [docs/cloudnativepg-migration-plan.md](docs/cloudnativepg-migration-plan.md): the move from the
  Bitnami PostgreSQL chart to CloudNativePG, and what's left to clean up.
- [docs/home-assistant-plan.md](docs/home-assistant-plan.md): Home Assistant's phases, from deploy
  to the lamps, the boiler and its standby automation.
- [docs/mock-site-plan.md](docs/mock-site-plan.md): one site for the design mocks, mock.gemberkoekje.nl,
  and moving the mock apps there.
- [apps/zeef/README.md](apps/zeef/README.md): Zeef's ports, apps and setup.
