# Cluster notes

## 2026-09-26 — health check and cleanup

To understand this phase, start by reading this file top to bottom, then
[infrastructure/monitoring/loki-release.yaml](infrastructure/monitoring/loki-release.yaml),
[infrastructure/postgresql/postgresql-release.yaml](infrastructure/postgresql/postgresql-release.yaml) and
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md).

### What was wrong

| Finding | Since | Fix in this phase |
|---|---|---|
| Loki never ran; Promtail dropped every log line; the "Error logs detected" alert could not evaluate | 2026-06-18 (install) | Loki storage class set explicitly (chart has no `existingClaim`); reset runbook step 2 |
| `longhorn` StorageClass still marked default (next to `local-path`) although Longhorn was gone — this is what caught Loki | 2026-05-29 | Runbook step 3 removes Longhorn completely |
| `longhorn-system` stuck Terminating: 18 `longhorn.io` objects with finalizers nothing will clear, 22 CRDs, CSIDriver, PriorityClass, RBAC, two Released PVs | 2026-05-29 | Runbook step 3 |
| k3s ServiceLB and MetalLB both handling the LoadBalancer Services; ServiceLB overwrote their status with node IPs every ~6h and bound 80/443/5432 on every node | since MetalLB | Runbook step 4 (disable ServiceLB) |
| sts2viewer failing (`database "sts2" does not exist`), spacetraders ingress/cert without an app, empty aiusagemonitor namespace | — | Removed from the repo (see file map) |
| PostgreSQL on `bitnami/postgresql:latest` (already drifted 18.3 → 18.4); a major bump would not start on the 18 data dir | — | Digest pinned |
| `postgresql` Service owned by both Helm (ClusterIP) and `postgresql-loadbalancer.yaml` (LoadBalancer) | — | Both now say LoadBalancer; step 2 in "Follow-ups" removes the Flux copy |
| PostgreSQL killed instead of shut down during node drains (crash recovery on every start) | — | preStop `pg_ctl stop -m fast` + 60s grace |
| Rolling reboot took all 3 nodes in ~8 minutes, pods moved twice, Postgres down ~7 min, armabotcs/curatool crash-looped, adventureengine restarted by its liveness probe | every kured run | kured lock delay + taint, wait-for-postgres init containers, tcpSocket liveness, 2 ingress replicas, CoreDNS ×2 (runbook step 5) |
| grafana-internal's LAN-only allowlist matched everyone: with `externalTrafficPolicy: Cluster` nginx only saw node/pod IPs | — | ingress-nginx Service now `externalTrafficPolicy: Local` |
| Every app's TLS secret named `ebi-cs-api-tls` (copy-paste) | — | Per-app `<app>-tls` names; runbook step 6 removes the old secrets |
| AdventureEngine regenerated its DataProtection keys on every restart (everyone logged out) | — | Keys on an NFS volume |
| Grafana: repo dashboards never provisioned, Flux dashboard queried metrics that don't exist, Promtail's `extraScrapeConfigs` silently ignored (not a chart value), Angular piechart plugin | — | Dashboards provisioned from `infrastructure/monitoring/dashboards/`, Flux state exported via kube-state-metrics, dead Promtail config dropped |
| Deprecated Flux APIs (`helm.toolkit.fluxcd.io/v2beta1`, `source.toolkit.fluxcd.io/v1beta2` HelmRepositories); system-upgrade-controller applied from `releases/latest` | — | Bumped to v2/v1; SUC pinned to v0.20.2 |
| ingress-nginx retired upstream (no security fixes since March 2026) | — | Plan in `docs/ingress-nginx-migration-plan.md` |

### Key decisions

- **Loki on NFS via the chart's volumeClaimTemplate.** The chart cannot use a pre-made claim, so the old `loki-qnap` claim was removed. Retention is 31 days; without compactor retention Loki keeps logs forever.
- **Promtail kept for now.** It is deprecated in favour of Grafana Alloy, but switching agents while also fixing Loki doubles the unknowns. Moving to Alloy is in the version-update list.
- **Postgres image pinned by digest, not tag.** Bitnami's free catalog only publishes `latest`, so a digest is the only stable reference. Bump it deliberately. Long-term: move off the Bitnami chart (CloudNativePG).
- **Postgres Service moves to Helm in two commits.** Removing `postgresql-loadbalancer.yaml` in the same commit would let Flux prune the Service Helm also owns. The Flux copy now carries `kustomize.toolkit.fluxcd.io/prune: disabled`; delete the file only after this phase has reconciled. `upgrade.force` was dropped from the Postgres HelmRelease because a forced (replace) upgrade strips that annotation.
- **`spec.loadBalancerIP`, not the `metallb.io/loadBalancerIPs` annotation, for Postgres.** MetalLB refuses a Service that has both, and the Flux copy still sets the field. Switch to the annotation once Helm is the only owner.
- **Liveness ≠ readiness.** Liveness/startup probes must not include dependency checks (a DB outage then restarts healthy pods). adventureengine now uses tcpSocket for both; readiness keeps `/healthz`. The proper app-side fix is separate `/healthz/live` and `/healthz/ready` endpoints.
- **CoreDNS is scaled with kubectl, not Git.** It is k3s-managed. Its k3s manifest doesn't set `replicas` (checked from the `objectset.rio.cattle.io/applied` annotation), so a one-time scale sticks; having Flux own a partial k3s object is riskier than that.
- **Flux dashboard/alerts use kube-state-metrics custom resource state** (`gotk_resource_info`), the approach from fluxcd/flux2-monitoring-example. Its GVK list must match the API versions Flux serves (OCIRepository is `v1beta2` on Flux 2.5).

### Gotchas

- **Helm chart values that don't exist are silently ignored.** That is how Loki (`existingClaim`) and Promtail (`extraScrapeConfigs`) broke without any error. Check new keys against the chart's `values.yaml` for the installed version.
- **Grafana only reads alert provisioning at startup.** After editing `grafana-alerting-provisioning.yaml` alone, run `kubectl -n monitoring rollout restart deployment grafana`. Dashboards reload by themselves.
- **mcp-k8s is read-only** and `list-k8s-resources` returns only names (Deployments aside): use `get-k8s-resource` with a `go_template` per object.
- **Renaming a TLS secret re-issues the certificate.** For a minute or two nginx serves its default certificate for that host.
- **kured `period` is the check interval**, not a delay between nodes. `lockReleaseDelay` is the delay.
- **`fsGroup` on NFS volumes is slow with the default `fsGroupChangePolicy: Always`.** The kubelet re-applies group ownership to every file on each mount; for the PostgreSQL data directory that took about 4 minutes per pod start (it was also why Postgres took 4+ minutes to return after every reboot). Postgres, Grafana and Prometheus now use `OnRootMismatch`; Loki's chart sets it by default.
- **HelmRelease `timeout` defaults to 5m, and a timed-out upgrade is remediated by a rollback**, which restarts the pods again. Stateful releases with slow starts need a longer `spec.timeout` (Postgres: 15m).
- **Old container images pile up on the nodes.** Every deploy with a new tag leaves the previous image behind, and the kubelet only garbage-collects them above 85% disk use; by September they took ~27 GB on gembernode-01. `crictl rmi --prune` needs `--timeout 120s`: with the default 2s most deletions fail with `DeadlineExceeded` (harmless, but nothing gets freed).

### What happens when this lands

- PostgreSQL restarts (new image reference + shutdown hook). Planned as about a minute of downtime; it took ~20 minutes, see "Rollout log" below. armabotcs and curatool wait for it on start instead of crash-looping.
- The 8 renamed sites briefly serve nginx's default certificate while their new certificates are issued.
- ingress-nginx goes to 2 replicas and `externalTrafficPolicy: Local`; MetalLB moves the .230 announcement to a node running a controller pod (a blip of seconds).
- Grafana restarts and loads the new dashboards (folder "Gembercluster") and alerts. Expect a "Pod stuck Pending" / "Flux resource not ready" email about Loki if runbook step 2 isn't done within 15 minutes.
- The sts2viewer, spacetraders and aiusagemonitor namespaces are deleted with everything in them. Their 1Password items and any spacetraders database in Postgres are not touched.

### Rollout log (2026-09-26)

- ~10:05Z pushed `0814511`; all eight Kustomizations applied it within 73 seconds.
- The PostgreSQL upgrade hit the 5m Helm timeout: the new pod spent ~4.5 minutes on the NFS ownership walk (see Gotchas), Flux rolled back, and the rollback pod did the walk again. That repeated once more before `d159e12` (`fsGroupChangePolicy: OnRootMismatch`, `timeout: 15m`) was picked up. The database was unavailable from about 10:07 to 10:27Z, apart from two short windows; the final upgrade (10:26–10:27Z) took about a minute. No data was affected: each stop was a crash-style stop recovered from WAL.
- armabotcs and curatool passed their wait-for-postgres init step during one of those short windows, then crash-looped until the kubelet's backoff retried at 10:29Z. The init step only covers the first start.
- Everything else rolled out cleanly: the removed namespaces are gone, all 10 certificates were re-issued under the new names, ingress-nginx runs 2 replicas with `externalTrafficPolicy: Local` on .230, kured has its new settings, kube-state-metrics exports `gotk_resource_info`, and Grafana loaded the dashboards and alert rules.
- Loki still needs runbook step 2. Until then Grafana sends alert emails for it (DatasourceError from the error-log rule, then "Pod stuck Pending" and "Flux resource not ready").

### Runbook (cluster-side steps, in order)

Status 2026-09-26: all steps are done (Loki runs on `qnap-nfs`, Longhorn is gone from the cluster
and the node disks, ServiceLB is disabled on all three servers, CoreDNS runs 2 replicas, the old
TLS secrets are deleted, every app reaches Postgres by its DNS name).

Node disks, same day: after removing `/var/lib/longhorn` (8.6 GB on gembernode-02, empty elsewhere)
and pruning unused container images (`sudo k3s crictl --timeout 120s rmi --prune` on each node,
~45 GB in total), root disk usage went from 74% / 66% / 65% to 34% / 22% / 33%.

How k3s is configured on these nodes (found while doing step 4): there is no `config.yaml`. Each
node's flags come from `/etc/systemd/system/k3s.service.d/override.conf`, identical on all three:
`ExecStart=/usr/local/bin/k3s server --disable traefik --disable servicelb`. That override replaces
the base unit's command line, which had `--cluster-init` (gembernode-01) or
`--server https://192.168.1.201:6443` (02 and 03). This is harmless while each node keeps its etcd
data, but a node whose data is wiped would start a new cluster instead of rejoining; restore the
`--server` flag on 02/03 (separately, it changes how the node starts) before ever doing that.
Disabling ServiceLB needed no special ordering: each server was restarted one at a time with no
critical-config error, and k3s deleted the `svclb-*` DaemonSets itself after the last one.

OS updates on the nodes (2026-09-26): Ubuntu's `unattended-upgrades` only installs security
updates by default, so ~60 regular updates had piled up on each node. Each node now has
`/etc/apt/apt.conf.d/51unattended-upgrades-updates`, which adds the
`"${distro_id}:${distro_codename}-updates"` origin, and all three were caught up (24.04.5).
Updates now install daily. When one needs a reboot, Ubuntu creates `/var/run/reboot-required`
(the login banner then says "System restart required") and kured reboots the node in its window.
kured only checks for that file between 02:00 and 05:00 UTC and logs nothing outside the
window, so its logs can't show whether a reboot is pending. Firmware: the OptiPlex 9020's BIOS
can't be updated through fwupd, but its Secure Boot `db` (Microsoft UEFI CA 2023) and `dbx`
updates can. Those were applied on gembernode-01 first. They take effect at the next boot, which
is done through kured with `sudo touch /var/run/reboot-required`; nodes 02 and 03 follow after
that works.

Commands are bash (Git Bash works). kubectl uses the `default` context.

**0. Before disabling ServiceLB (step 4), check:**
- The router's port-forward for 80/443 points at **192.168.1.230** (MetalLB), not a node IP (192.168.1.201–203). Node IPs stop answering on 80/443 once ServiceLB is off.
- Nothing on the LAN talks to Postgres via a node IP on 5432; use 192.168.1.232.
- Grafana is at `http://192.168.1.230/grafana`.

**1. Merge/push the changes** and wait until Flux has applied them:
```bash
kubectl -n flux-system get kustomizations      # all Ready at the new revision
kubectl get helmrelease -A
```

**2. Reinstall Loki.** Its first install failed and the StatefulSet's volume template can't be changed in place, so start over. Flux recreates the HelmRelease from Git within a minute; deleting the StatefulSet also deletes the stuck `storage-grafana-loki-0` claim (owner reference).
```bash
kubectl -n monitoring get helmrelease grafana-loki -o jsonpath='{.spec.values.singleBinary.persistence.storageClass}'; echo   # must print qnap-nfs
kubectl -n monitoring delete helmrelease grafana-loki
kubectl -n monitoring get pvc,pods -l app.kubernetes.io/name=loki -w   # claim Bound on qnap-nfs, pod Running
```

**3. Remove Longhorn completely.**
```bash
# Strip the finalizers nothing will ever clear (no Longhorn controller left); the namespace then finishes deleting
for crd in $(kubectl get crd -o name | grep 'longhorn.io' | cut -d/ -f2); do
  for obj in $(kubectl -n longhorn-system get "$crd" -o name 2>/dev/null); do
    kubectl -n longhorn-system patch "$obj" --type merge -p '{"metadata":{"finalizers":null}}'
  done
done
kubectl get namespace longhorn-system            # gone after a minute

# Cluster-wide leftovers
kubectl get crd -o name | grep 'longhorn.io' | xargs kubectl delete
kubectl delete storageclass longhorn longhorn-static
kubectl delete csidriver driver.longhorn.io
kubectl delete priorityclass longhorn-critical
kubectl delete clusterrolebinding longhorn-bind longhorn-support-bundle
kubectl delete clusterrole longhorn-role

# The two Released PVs: old data-postgresql-0 (24Gi) and postgresql-backup-pvc (5Gi) from before the NFS move
for pv in pvc-f9d51161-e669-49ff-a007-2c377c70a523 pvc-413849e0-1100-4d60-917c-8a59a4f348ff; do
  kubectl delete pv "$pv" --wait=false
  kubectl patch pv "$pv" --type merge -p '{"metadata":{"finalizers":null}}'
done

# Replica data still on each node's disk (irreversible: this is the only copy of the pre-May Postgres data)
ssh <user>@192.168.1.201 'sudo du -sh /var/lib/longhorn; sudo rm -rf /var/lib/longhorn'   # repeat for .202 and .203
```

**4. Disable k3s ServiceLB** so MetalLB is the only load balancer (done 2026-09-26). On each server, one at a time:
```bash
sudo sed -i 's|^ExecStart=/usr/local/bin/k3s server --disable traefik$|ExecStart=/usr/local/bin/k3s server --disable traefik --disable servicelb|' /etc/systemd/system/k3s.service.d/override.conf
sudo systemctl daemon-reload
sudo systemctl restart k3s
sudo k3s kubectl get nodes              # wait for Ready before the next server
```
Afterwards:
```bash
kubectl -n kube-system get ds -l svccontroller.k3s.cattle.io/svcnamespace    # svclb-* should be gone; if not:
kubectl -n kube-system delete ds -l svccontroller.k3s.cattle.io/svcnamespace
kubectl get svc -A | grep LoadBalancer                                       # EXTERNAL-IP only 192.168.1.230 / .232
```

**5. Two CoreDNS replicas** (the spread constraint puts them on different nodes):
```bash
kubectl -n kube-system scale deployment coredns --replicas=2
```

**6. Remove the old TLS secrets** once the new certificates are Ready (not in `ebi-cs-api`, which still uses its `ebi-cs-api-tls`):
```bash
kubectl get certificate -A
for ns in adventureengine cluster-healthcheck cov-website curatool dungeontable file-server hackerminigames vortexplotboek; do
  kubectl -n "$ns" delete secret ebi-cs-api-tls
done
```

**7. Point the apps at Postgres by DNS name.** In 1Password (vault Gembercluster), change the host in the connection strings from `192.168.1.232` to `postgresql.flux-system.svc.cluster.local`. The logs showed armabotcs, curatool and adventureengine use `.232`; bot-on-the-clocktower, ebi-cs-api, dungeontable and vortexplotboek also read `ConnectionStrings__Postgres` from a secret, so check those too. Then restart each deployment:
```bash
kubectl -n armabotcs rollout restart deployment armabotcs   # etc. for each changed app
```
Status 2026-09-26: done. All seven apps connect to `postgresql.flux-system.svc.cluster.local`
and were restarted. The 1Password operator syncs every 10 minutes (`POLLING_INTERVAL=600`) and
doesn't restart pods (`AUTO_RESTART=false`), so after changing an item, wait for the next sync
(its log says `Updating kubernetes secret '<name>'`) and then restart the deployment.

### Follow-ups

- **Postgres Service step 2: done** (2026-09-26). `postgresql-loadbalancer.yaml` is removed; the live Service kept its `kustomize.toolkit.fluxcd.io/prune: disabled` annotation, so Flux left it in place and Helm is now its only owner. To move Postgres' IP to the `metallb.io/loadBalancerIPs` annotation later, drop `primary.service.loadBalancerIP` in the same change.
- **Done 2026-09-26:** unused manifests deleted (`infrastructure/pvcs/loki.yaml`, `infrastructure/monitoring/kube-state-metrics-release.yaml`, `ingress/grafana-ingress.yaml`, `dashboards/`); "Node disk filling up" alert (root filesystem over 85% for 30 minutes); `fsGroupChangePolicy: OnRootMismatch` for Grafana and Prometheus (Loki's chart already sets it); DataProtection keys persisted for vortexplotboek and dungeontable (`infrastructure/pvcs/{vortexplotboek,dungeontable}.yaml`), as for adventureengine.
- **Version updates** (through this repo; mcp-k8s can't change anything and Flux would revert out-of-band changes):
  1. Flux 2.5 → current: regenerate `clusters/home/flux-system/gotk-components.yaml` with the flux CLI (not installed on this machine), then move OCIRepository to `v1`.
  2. ingress-nginx → Traefik: `docs/ingress-nginx-migration-plan.md`.
  3. Promtail → Grafana Alloy.
  4. prometheus chart 25.x → current (Prometheus 3), grafana chart 8.x → current, MetalLB 0.14 → 0.15, system-upgrade-controller past v0.20.2, cert-manager `installCRDs` → `crds.enabled`.
  5. Bitnami PostgreSQL → CloudNativePG.

### File map

- Removed: `apps/{sts2viewer,spacetraders,aiusagemonitor}/`, `ingress/{sts2viewer,spacetraders,spacetraders-assets}-ingress.yaml`, `namespaces/{sts2viewer,spacetraders,aiusagemonitor}-namespace.yaml`; references dropped from `apps/`, `ingress/` and `namespaces/kustomization.yaml`.
- Monitoring: `infrastructure/monitoring/{loki,grafana,promtail,prometheus}-release.yaml`, `grafana-alerting-provisioning.yaml` (5 new cluster-health alerts), `kustomization.yaml` (dashboards ConfigMap), `dashboards/*.json` (new).
- PostgreSQL: `infrastructure/postgresql/postgresql-release.yaml`; `postgresql-loadbalancer.yaml` removed in the follow-up.
- Reboots: `infrastructure/kured/kured-release.yaml`, `infrastructure/nginx/nginx-release.yaml`, `apps/adventureengine/deployment.yaml`, `apps/armabotcs/deployment.yaml`, `apps/curatool/web-deployment.yaml`.
- AdventureEngine keys: `infrastructure/pvcs/adventureengine.yaml` (+ kustomization), `apps/adventureengine/deployment.yaml`.
- TLS: `ingress/*-ingress.yaml` (8 secret names).
- APIs/pins: `repos/*.yaml`, `infrastructure/certmanager/certmanager-helmrelease.yaml`, `infrastructure/system-upgrade/kustomization.yaml`.
- Docs: `NOTES.md`, `docs/ingress-nginx-migration-plan.md`.

## 2026-10-02 — error-log alert emails say what failed

The "Error logs detected" email only said `B0=1`: the rule added every matching line into one
number without labels (a classic condition), so it could not say which app or which line.

The rule (`loki-error-logs` in `infrastructure/monitoring/grafana-alerting-provisioning.yaml`) now:

- alerts per namespace, and the subject names it: `[FIRING:1] Error logs detected armabotcs (Alerts)`;
- says in the summary how many lines contained "error" in the last 5 minutes, and quotes the most
  frequent of those lines in the description (cut at 300 characters);
- adds View dashboard / View panel buttons that open the new "Error logs" dashboard
  (`dashboards/error-logs-dashboard.json`) from an hour before the alert started until the email
  was sent.

It still needs errors in two consecutive 5-minute evaluations to fire, now per namespace.
`loki-release.yaml` gained `min_sharding_lookback: 15m` (see Gotchas).

### Gotchas

- **A Grafana rule is NoData as soon as any of its queries returns nothing**, an error included,
  and NoData is OK (silent) for this rule. So the query that quotes the line must never fail where
  the count succeeds.
- **Loki applies `max_query_series` (500) to each shard's result, before `topk`.** The quote query
  groups by line, so once more than 500 different lines matched in 5 minutes it failed, which muted
  the alert while an app was flooding errors. With `min_sharding_lookback: 15m`, queries (and the
  15-minute splits of longer ones) that end in the last 15 minutes run unsharded, and only the
  final result (one line per namespace) counts.
- **`$values` also matches query series with more labels than the alert:** the quote query's
  `{namespace, line}` series attaches to the `{namespace}` alert without becoming an alert of its
  own. When several match, the last one wins, hence `topk by (namespace) (1, ...)`.
- **Loki's `trunc` cuts bytes**, which breaks accented characters (`�`); the rule cuts with
  `regexReplaceAll`, which counts characters.
- **Grafana's default email shows `summary` and `description` as text**, other annotations as a
  plain-text table, `runbook_url` as a button, and View dashboard / View panel buttons for
  `__dashboardUid__` / `__panelId__`.

### How it was tested

Locally, not on the cluster: Grafana 11.6.1 and Loki 3.6.7 (what the `8.x` / `6.x` chart ranges
resolve to), Loki running the config chart 6.55.0 renders from `loki-release.yaml`, Grafana
provisioned with this repo's alerting ConfigMap and dashboards, fake pod logs pushed into Loki, and
the emails caught by a local SMTP server and rendered in Chromium. The current rule's email came out
identical to the real one. Cases: two namespaces erroring, 1,200 different lines in 5 minutes (the
quote query failed on it before the Loki change), a 2,000-character line, an accented line, HTML in a
line (escaped), and errors in a namespace the rule doesn't watch (ignored). The upgrade was replayed
too: old rule firing, then Grafana restarted on the new provisioning.

### Rollout

1. Merge and let Flux apply it. Loki restarts by itself (its config changed); Grafana only reads
   alert provisioning at startup, so restart it:
   ```bash
   kubectl -n monitoring rollout restart deployment grafana
   ```
2. If the old alert is firing at that moment, a `[RESOLVED] Error logs detected (Alerts)` email
   follows: it has no namespace, and the per-namespace alerts replace it.

## 2026-10-02 — CI: the repository is checked the way Flux reads it

`.github/workflows/validate.yaml` runs `scripts/validate.py` on every pull request and every push to
`main` (and on demand from the Actions tab). Problems show up as annotations on the files in the pull
request. It checks:

- every YAML/JSON file parses, without duplicate keys (YAML otherwise keeps the last one silently);
- every Flux Kustomization builds with `flux build kustomization`, as kustomize-controller does;
- the result passes kubeconform in strict mode, so a misspelled field fails: Kubernetes 1.36
  schemas, Flux's schemas for the installed Flux version, and the CRD catalog for cert-manager,
  MetalLB, 1Password, Traefik and system-upgrade-controller;
- Flux references resolve: Kustomization `sourceRef`/`dependsOn`, HelmRelease chart sources,
  `dependsOn` and `valuesFrom` (a OnePasswordItem counts as the Secret of the same name);
- YAML/JSON inside ConfigMaps parses, and Grafana's alert rules use data sources, dashboards and
  panels that exist, and its policies use contact points that exist;
- every HelmRelease renders with its real chart and values (`helm template`) and the result passes
  kubeconform.

Three findings are warnings that don't fail the run: a file no Kustomization applies (commenting an
app out of a kustomization is allowed), a top-level HelmRelease value the chart doesn't have (the
first run found Grafana's `replicaCount`; the chart's value is `replicas`), and a chart registry
that stays busy after two retries. Shared CI runners hit Docker Hub's limit for anonymous pulls
(the Bitnami PostgreSQL chart) now and then; that chart just goes unchecked for that run.

To run it locally: `python3 scripts/validate.py` (needs PyYAML, and `flux`, `kubeconform` and `helm`
on PATH). Versions: the flux CLI follows the `# Flux Version` line in `gotk-components.yaml`; Helm
is pinned in the workflow to what helm-controller uses, so bump it with Flux; `KUBERNETES_VERSION`
and the CRD catalog commit are at the top of the script.

What it can't see: chart values below the top level that the chart ignores (charts document many
only as comments), the contents of secrets (`valuesFrom` gets placeholders), and anything that needs
the cluster: CRDs being installed, admission webhooks, resources already owned by something else.

## 2026-10-05 — CI: a pull request's images have to exist

Asked on 2026-10-05: "Is it possible to add the 'does this version exist upstream' check to the PR
validation checks of gembernodes?" A deploy PR (an image tag bumped to a commit of another repository)
can be opened, and merged, before that repository's CI has pushed the image: Flux then rolls out a tag
the registry doesn't have, and the pods sit in ImagePullBackOff. The SpaceTraders deployments are
`Recreate`, so the old pod is already gone by then.

- `scripts/check_images.py` (Python 3 and git only) reads the `image:` lines the pull request adds or
  changes (`git diff <base>...HEAD`) and asks each image's registry for the manifest, the way
  `docker pull` does: the token service its `WWW-Authenticate` challenge names, then a `HEAD` of
  `/v2/<repository>/manifests/<tag>`. Any OCI registry works this way: ghcr.io, Docker Hub, quay.io.
- A 404 is looked for again every 30 seconds for `IMAGE_WAIT_MINUTES` (20), so a deploy PR opened while
  the image builds turns green by itself once it is pushed; after that it is an error on the line.
- A registry that won't show the image is a warning, not an error: a private package. Anonymously, on
  2026-10-05, ghcr.io showed spacetraders-api/-webui, thecuratool, hackerminigames, adventureengine
  and bot-on-the-clocktower, and refused armabotcs, cov-website, dungeontable and
  eosfrontier/ebi-cs-api (a private package answers 401, never 404, so it can't pass for a missing
  tag). The workflow's `GITHUB_TOKEN` (`packages: read`) is tried on ghcr.io for those; it reads a
  private package only once the package gives this repository access (the package's settings,
  "Manage Actions access").
- `.github/workflows/validate.yaml` runs it as the `images` job, on pull requests only.

### How it was tested

- Locally against throwaway commits: spacetraders-api set to a tag of forty zeros was an error on its
  line, spacetraders-webui set to an older tag passed, and armabotcs set to another tag was a warning.
  Without image changes the script says so and passes.

### What it can't see

- An image a Helm chart builds from separate `repository` and `tag` values; a templated reference.
- That the image runs: only that the registry has the tag.
- It doesn't block a merge by itself: `main` has no branch protection. To make it block, require the
  `images` check (and `validate`) in a branch protection rule or ruleset for `main`.

### File map

- `scripts/check_images.py`: the check.
- `.github/workflows/validate.yaml`: the `images` job.

## 2026-10-02 — SpaceTraders errors by log level

The SpaceTraders bot came back on 2026-10-02 (PR #11), and five minutes later "Error logs detected
spacetraders" fired on a healthy start. The shared rule counts lines containing "error", and the
bot logs Serilog's compact JSON, whose ordinary lines contain the word: the startup settings dump
(`Health.Errors.MaxRepeatsIn10Minutes`), a library's note at Warning ("…this is an error",
Wolverine) and the bot's own `RepeatingError` anomaly. Gemberkoekje/projects `SpaceTraders/PLAN.md`
has it as B44.

- `spacetraders` left the shared rule (`loki-error-logs`) and the "Error logs" dashboard's
  namespace list.
- A rule of its own, `spacetraders-error-logs` ("SpaceTraders logged errors"), in the same group
  and with the same timing (errors in two consecutive 5-minute evaluations), counts the bot's JSON
  lines whose level (`"@l"`) is `Error` or `Fatal`, and the lines that aren't JSON (nginx, the
  init container) containing "error". Its email quotes the most frequent line, like the shared
  rule's, and opens the new Errors panel of the SpaceTraders dashboard.

### How it was tested

- Against the cluster's Loki, read-only: over the bot's first two hours the shared rule's filter
  matched 14 of its lines, all ordinary, and the new one none. Its plain-text branch matches in
  other namespaces, so Loki takes the filter.
- Against a throwaway Loki 3.4.2 holding nine lines shaped like the bot's: the rule's count (A) was
  3 (an Error line, a Fatal line, an nginx `[error]`) and its quote (B) one of them; the settings
  dump, the Wolverine note, the anomaly line, nginx's notice and access lines and the init
  container's line didn't count. The old filter counted 5 of the 9: three false alarms, and it
  missed the Fatal line. The Errors panel showed the JSON lines by their message, the nginx line as
  it is.
- `scripts/validate.py` without kubeconform and the HelmRelease rendering (not installed on that
  PC; CI runs them): syntax, Flux builds, references, and the Grafana checks, which find the rule's
  dashboard and panel.

### Rollout

1. Merge and let Flux apply it. Grafana only reads alert provisioning at startup, so restart it:
   ```bash
   kubectl -n monitoring rollout restart deployment grafana
   ```
2. If the shared rule's alert for spacetraders is firing then, a resolved email follows.

## 2026-10-02 — SpaceTraders fleet table: where, doing, cargo, mined

The SpaceTraders dashboard's fleet table showed each ship's role, state, goal and time in state;
the contract's drone was mining at its asteroid and nothing showed it. With the bot's new metrics
(Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.7, its PR #117) the table is full width and
also shows where each ship is (the waypoint and its type, or an arrow and where it goes), what it
does, when it arrives, its cargo and capacity, and the units it mined in the dashboard's time range.
A new row under it has "Holds" (units per ship and good) and "Mined and jettisoned per hour", next
to "Ships by role and state", which moved there; the panels below moved down by that row.

- The table merges six instant queries on `ship` (Grafana's Merge transformation). An empty hold has
  no series per good, so the cargo query adds 0 for every ship with a hold (`or 0 * ...`).
- Until the bot runs an image with PR #117, the new columns and panels stay empty.
- Tested with `promtool test rules` (`prom/prometheus` v2.55.1) against synthetic series: each query
  gives the expected value, an empty hold 0 included. `scripts/validate.py` without kubeconform and
  the HelmRelease rendering: no errors.

## 2026-10-02 — SpaceTraders markets dashboard

A second SpaceTraders dashboard, "SpaceTraders markets" (`dashboards/spacetraders-markets-dashboard.json`,
uid `spacetraders-markets`): pick a system, and see its markets and shipyards as the bot has
cached them, plus the game's production chains (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice
2.8, its PR #118, which adds the metrics).

- Variables: `system` (every system with a cached market or shipyard), `waypoint` (all by default)
  and `good` (for the price graph).
- Panels: counts and the age of the oldest market data; "Places" (each market and shipyard with
  its waypoint type, data age and goods priced); "Shipyards" (ship types with price and supply);
  "Trade goods" (each good at each market: buy and sell price, volume, supply and activity as
  words); "Prices of $good" over time; the market tree for the goods traded in the system, and in a
  collapsed row for all goods.
- Supply and activity arrive as numbers (1 SCARCE to 5 ABUNDANT; 0 RESTRICTED to 3 STRONG) and the
  tables map them back to words.
- An empty label is no label in Prometheus: a raw good has no `made_from`, an empty cell.
- Tested with `promtool test rules` against synthetic series in two systems (each query gives the
  expected rows, the other system left out) and `scripts/validate.py` without kubeconform and the
  HelmRelease rendering: no errors. Until the bot runs an image with PR #118 the dashboard is
  empty. Dashboards reload without a Grafana restart.

## 2026-10-02 — SpaceTraders survey section

The SpaceTraders dashboard gains a survey section under the mining panels, asked for to see whether
the bot surveys too much or too little (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 6.4, its
PR #122, which adds the metrics and journal lines). The panels below it moved down by its height.

- Stats over the last 24 hours: surveys taken; the share of ended surveys no extraction used (high:
  too many surveys); the share of extractions made with a survey (low while a surveyor works: too
  few); and the usable surveys now.
- Per hour: surveys taken and ended (expired, exhausted, not_verified; used or not); usable surveys
  per asteroid, used or not; extractions with and without a survey.
- "Survey journal": the bot's `Surveyed` and `SurveyEnded` lines from Loki, every survey with its
  deposits and expiry, and how it ended after how many extractions.
- Tested with `promtool test rules` (`prom/prometheus`) against synthetic series, every query taken
  verbatim from the JSON: each gives the expected value (1,440 taken, 25% ended unused, 75% of
  extractions surveyed, 7 usable). `scripts/validate.py`'s syntax check: no errors (no flux,
  kubeconform or helm on this PC; CI runs the rest). Until the bot runs an image with PR #122 the
  section is empty. Dashboards reload without a Grafana restart.

## 2026-10-02 — SpaceTraders settings table

The SpaceTraders dashboard gains a "Settings" table under the database size and the anomalies, asked
for to see which settings exist and which are on (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice
2.9, branch `ccr-212dac2b-p2ent0`, which adds the metric `spacetraders_setting_info`). The panels
below it moved down by its height.

- One row per setting: its value and what it does. The switches (values `true` or `false`) come
  first, on in green and off in plain text, then the other settings by name. The bot's `Runtime.*`
  status flags are left out; a value that may hold a secret shows `(hidden)`, an empty one `(empty)`.
- One instant query: `label_replace` gives each row a sort key (`1 <setting>` for a switch,
  `2 <setting>` for the rest), the table sorts on it and hides it. Grafana's sort transformation
  takes one field only.
- Until the bot runs an image with the metric, the table says "No data".
- Tested against a local Prometheus (`prom/prometheus` v2.53.0) scraping the metric as the bot writes
  it, with the seed's settings as test data, and Grafana 11.6.1 (what the chart's newest 8.x ships),
  in a browser: 34 rows, the 9 switches first, the empty webhook URL as `(empty)`, no `Runtime.*`.
  `scripts/validate.py` with flux, kubeconform and helm: no errors, no warnings.

## 2026-10-02 — SpaceTraders roles table

The SpaceTraders dashboard gains a "Roles" table under the fleet table, for the bot's new role board
(Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 6.9, branch `claude/ship-role-profitability-ghjzlb`,
which adds the metrics `spacetraders_ship_role_info` and `spacetraders_ship_role_credits_per_hour`).
The panels below it moved down by its height.

- One row per ship: its role (Survey, Mine, Siphon, Trade or None), why it has it (`only_role`,
  `survey_first`, `contract`, `most_profitable`, `no_work`, `no_role`), and what mining, siphoning and
  trading would earn it per hour by the board's estimate. An empty cell: the ship can't take that role,
  or its plan is off. Surveying has no estimate: it comes first.
- Four instant queries, merged on `ship` (Grafana's Merge transformation), as in the fleet table.
- The bot exports the roles only while the role board is on (`Automation.Plan.Roles.Enabled`, off by
  default), so until it is switched on, on an image with slice 6.9, the table says "No data".
- Tested with `promtool test rules` (`prom/prometheus` v2.55.1) against synthetic series, every query
  taken verbatim from the JSON: each gives the expected rows, another namespace's left out.
  `scripts/validate.py` with flux, kubeconform and helm: no errors, no warnings. Dashboards reload
  without a Grafana restart.

## 2026-10-03 — SpaceTraders log budget per ship, and the panels of slice 6.10a

After the bot's first day on the cluster (Gemberkoekje/projects `SpaceTraders/PLAN.md`: the health check's B53, and
slice 6.10a with decisions D46, D49 and D50), the log budget follows the fleet and the dashboards show what each ship can
do, what each kind of work earns, and what selling into a market does.

- **Log budget, alert `spacetraders-log-volume`:** the lines of the last 24 hours divided by the ships averaged over the
  same 24 hours (`count(count by (ship) (spacetraders_ship_info))`, at least 1), above 5,000 a ship. A working ship logs
  2,000 to 2,700 lines a day since B53; it was 50,000 lines a day whatever the fleet. Grafana reads alert rules only at
  startup, so the rule changes at its next restart; restart it once B53 has run a few hours (the rule read 4,619 a ship
  on the day of the change, on the old logging). The "Log lines per hour" panel draws the budget as a dashed line,
  ships × 5,000 / 24.
- **Markets, "Market tree: goods traded in $system":** where each good is cheapest to buy and where it sells best, with
  both prices and the difference per unit (green above 0), at the prices last seen.
- **Markets, row "What we sell into a market, and what it makes"** (variable `market`): the units we sell into it per
  hour (`spacetraders_goods_sold_units_total`), and the price, supply and trade volume of what it exports, side by side,
  to read off how many units of an input make one of output, and how fast (D50).
- **Fleet and Roles tables:** a "can do" column from `spacetraders_ship_capabilities_info` (Survey, Mine, Siphon,
  Trade): drones of both kinds report the registration role EXCAVATOR as their type. The Roles table still says "No
  data" while the role board is off.
- **"Profit per hour by activity"** (stacked bars, under "Total value"; the panels below moved down by its height): what
  trade, mining, siphoning, spare time and contracts earned per hour, booked when each trip ends (D46), from
  `spacetraders_trip_profit_credits_total` minus `spacetraders_trip_loss_credits_total`.
- **"Total value" no longer drops to 0 at a restart:** its ships and cargo queries turned "no data yet" into 0 for the
  first scrape of a new pod; now ships have no fallback and cargo falls back to 0 only while the bot reports its
  credits, so the panel's `spanNulls` bridges the restart.
- Until the bot runs an image with slice 6.10a, the new columns and panels say "No data".
- Tested: the alert's two queries against the live Loki and Prometheus; the seven new panel queries with `promtool test
  rules` (`prom/prometheus` v2.55.1) against synthetic series, an activity with only a profit or only a loss series
  included; the Total value queries replayed over the restart of 2026-10-03 08:17Z. `kubectl kustomize
  infrastructure/monitoring` renders; `scripts/validate.py` wasn't run locally (no kubeconform here), the PR's
  validate workflow runs it.

## 2026-10-03 — SpaceTraders purchase order and credit reserve (slice 6.10b)

For the bot's slice 6.10b (Gemberkoekje/projects `SpaceTraders/PLAN.md`, decisions D43, D47, D48 and D51, branch
`claude/spacetraders-purchase-order`): ships are bought in one order across the plans, and the credit reserve a ship
purchase keeps grows with what the trading ships can carry.

- **"Purchase order"** (a table under "Roles"; the panels below moved down by its height): what each plan that buys ships
  would buy now, from `spacetraders_purchase_need_credits{plan,tier,position,ship_type,shipyard}`, with its price and the
  credits needed, the price and the reserve. The lowest position is what the credits are saved up for.
- **"Credits"** draws the reserve a ship purchase leaves, `spacetraders_credit_reserve`, next to the credits.
- **"Roles"**: the description lists the new reason `coverage` (one drone per SCARCE or LIMITED mineral, D48).
- Until the bot runs an image with slice 6.10b, the new table and line say "No data".
- Tested: the panel queries with `promtool test rules` (`prom/prometheus` v2.55.1) against synthetic series, another
  namespace left out; `kubectl kustomize infrastructure/monitoring` renders. `scripts/validate.py` wasn't run locally;
  the PR's validate workflow runs it.

## 2026-10-03 — SpaceTraders API request rates, and legends as tables

Asked on 2026-10-03: a graph of the bot's request rates like a screenshot of another dashboard's (requests initiated,
executed and completed, and rate limited, per second, with each one's min, max, mean and last in a table), and table
legends "where appropriate" (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.10, branch `ccr-ff72b415-uqqj4q`, which
adds the metric `spacetraders_api_requests_initiated_total`).

- **"API request rates"** (full width, above "API requests per minute, by endpoint"; the panels below moved down):
  initiated (`spacetraders_api_requests_initiated_total`: each request once, as it starts, before the bot's budget and
  the pause after a 502), executed (each request that went out, retries of a 429 included: `spacetraders_api_requests_total`),
  completed (those that got an answer: `status!="error"`) and rate limited (`spacetraders_api_throttled_total`), per
  second over 5 minutes, in green, yellow, blue and orange as in the screenshot. A new pod has no 429 series until its
  first 429, so rate limited falls back to 0 while the bot makes requests (`or 0 * ...`). The graph joins gaps of up to
  10 minutes (a restart), not longer ones.
- **Table legends:** every graph with a list legend on both SpaceTraders dashboards. Mean, max and last for rates and
  counts per minute or hour; min, max and last for levels (credits, ships, usable surveys, the database size, prices,
  supply); total, mean and max for the hourly bars of "Units we sold into $market per hour". Graphs with many series
  sort by mean (levels by last), so the biggest come first. The graphs that had tables already ("Total value", "Profit
  per hour by activity", "Prices of $good") are unchanged.
- Grafana gives a legend under a graph at most 35% of the panel, so the graphs with more series grew from 8 to 10 rows
  (on the markets dashboard from 9 to 10): three or four table lines, the rest scrolls. On a phone, a table wider than
  the panel scrolls sideways too: long names, such as the endpoints, push the numbers off to the right.
- Until the bot runs an image with slice 2.10, "initiated" has no data; the other three lines work now.
- Tested: the graph's four queries with `promtool test rules` (`prom/prometheus` v2.55.1) against synthetic series: a
  run with retried 429s and a request that got no answer, a new pod without 429s (rate limited 0), an image without the
  new metric (no initiated line), the bot down (no data, not 0), another namespace left out. Both dashboards in Grafana
  11.6.1 against a local Prometheus holding a day of synthetic data, looked at in a browser at desktop and phone width.
  `scripts/validate.py` with flux, kubeconform and helm: no errors, no warnings. Dashboards reload without a Grafana
  restart.

## 2026-10-04 — SpaceTraders systems dashboard (slice 6.11)

Asked on 2026-10-04: "a systems grafana dashboard with a more wide view of which systems have been explored and what
kind of mining, trading and shipyard opportunities it gives" (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 6.11,
branch `ccr-c7061120-est7c1`, which adds the explore plan and the eleven `spacetraders_system_*` metrics).

- A third SpaceTraders dashboard, "SpaceTraders systems" (`dashboards/spacetraders-systems-dashboard.json`, uid
  `spacetraders-systems`), plus its `configMapGenerator` entry. The SpaceTraders and markets dashboards link to it, and
  it links to them.
- Variable: `system` (every system the bot knows, all by default). The tables keep to it; the counts at the top don't.
- Panels:
  - counts: systems known, explored (home counts once the explore plan runs), to explore, gates under construction, and
    what the jumps' antimatter cost over 24 hours (`spacetraders_credits_spent_total{category="AntimatterPurchase"}`);
    the command ship's location and activity next to them;
  - "Systems": per system its state (in words, coloured), its gate (built, under construction, no gate, not known),
    jumps from home, how long ago it was explored, markets, shipyards, asteroids, gas giants, uncharted waypoints and
    its best trade margin; by jumps from home;
  - "Mining and siphoning": per system and good, at how many waypoints it can be mined or siphoned, the best price a
    market there pays for it and which, and the lowest supply among the markets that buy it (in words);
  - "Trades": each system's five best trades within it, one per good: where to buy, where to sell, the margin per unit
    before fuel, and the units one trade moves;
  - "Shipyards": the ship types each shipyard sells, with price and supply as last seen (the existing shipyard metrics);
  - "Gates": which systems each gate connects to, and what is known of the system at the other end;
  - "Systems over time": explored, to explore and gates under construction, with a table legend (min, max, last);
  - "Exploring journal": jumps with what the antimatter cost, systems explored, the plan taking the command ship and
    bringing it home, its waits for credits, and refused jumps (Loki, parsed as the "Journal" panel is).
- Table columns may shrink to 60 px, so every column fits at desktop width; text columns keep room for a whole symbol
  (goods, waypoints, ship types). At 1280 px a few headers are cut short; on a phone the tables scroll sideways.
- A system the command ship has only explored has no per-good market series (the bot keeps those to the systems its
  ships work in), so the markets dashboard shows only its markets' refresh times; this dashboard's summary covers it.
- Until the bot runs an image with slice 6.11, the panels on the new metrics say "No data" (the explored, to explore,
  gates and antimatter counts read 0); the shipyards and the command ship show already. Until the explore plan is
  switched on, only home is there.
- Tested: the panel queries with `promtool test rules` (Prometheus 3.5.0) against synthetic series, 40 checks: five
  systems (home, explored, to explore, gate under construction, jump refused), one or two systems picked, another
  namespace left out, and an image without the metrics (the counts 0 or no data, the tables empty). The dashboard in
  Grafana 11.6.1 against a local Prometheus scraping synthetic metrics while exploring advanced, looked at in a browser
  at 1600 px, 1280 px and phone width; the journal panel had no Loki to read. `scripts/validate.py` with flux 2.5.1,
  kubeconform and helm: no errors, no warnings. Dashboards reload without a Grafana restart.

## 2026-10-04 — SpaceTraders shipyards: tank, hold, can do and equipment

Asked on 2026-10-04: "For spacetraders, can we add some more information to the shipyard ships? I'd like to know fuel
tank size, cargo size, and which special bits they have (e.g. mining laser)", in Grafana, and "Also which role they can
fulfill within my fleet" (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.11, branch `ccr-1e461fef-n6hydk`, which
adds the metrics `spacetraders_shipyard_ship_fuel_capacity_units`, `spacetraders_shipyard_ship_cargo_capacity_units`
and `spacetraders_shipyard_ship_info{can,equipment}`).

- **"Shipyards"** on the markets dashboard has four more columns: **can do** (what the ship could do in the fleet,
  judged as the fleet table's "can do" judges a ship, by its mounts, hold and tank: Survey, Mine, Siphon, Trade; `none`
  for a ship that can do none of them; `Probe` for a probe, which the probe plan buys and flies), **fuel** (what the
  tank holds), **cargo** (what the holds take together) and **equipment** (its mounts, then its modules, without the
  `MOUNT_` and `MODULE_` prefixes, the cargo holds and the crew quarters, such as `MINING_LASER_I, MINERAL_PROCESSOR_I`).
  Like price and supply, they show once a ship has been at the shipyard; a ship type listed without details keeps its
  row, with these columns empty.
- The table is full width now, under "Places", which is full width too; the panels below moved down by its 10 rows. The
  short columns have fixed widths, so equipment takes the rest: the command frigate's six items fit at 1920 pixels.
  On a narrower screen a long list is cut off; the eye icon that hovering over the cell shows opens all of it. On a
  phone the table scrolls sideways, as the other tables do.
- The same branch deploys the bot at projects main `851426a9` (slices 6.11, 2.11 and 6.6; the explore and construction
  plans stay off until switched on). The four columns fill once the new pod runs, for each shipyard a ship has been at.
- Tested: the panel's three new queries and the ship type query with `promtool test rules` (promtool v2.55.1) against
  synthetic series in two systems: each gives the expected rows, the other system left out, and a ship type listed
  without details only in the type query. The dashboard in Grafana 11.6.1 against a local Prometheus scraping the
  series as the bot writes them, looked at in a browser at desktop and phone width: one row per ship type, the
  type-only row empty, every column readable at desktop width. `scripts/validate.py`'s syntax check: no errors (no
  flux, kubeconform or helm here; CI runs the rest). Dashboards reload without a Grafana restart.

## 2026-10-04 — SpaceTraders jump gate progress (slice 6.6)

Asked on 2026-10-04: a "jump gate progress" on the Grafana dashboard, with the percentage and which materials are still
needed (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 6.6, decisions D64–D68, projects#155, which adds a
construction plan and role for the home system's jump gate, and the metrics `spacetraders_construction_units_required` and
`spacetraders_construction_units_fulfilled`, each `{site,trade_symbol}`).

- **Three panels under "Contracts"** (8 rows; the panels below moved down by that):
  - "Jump gate progress" (stat): all units supplied over all units the gate needs, by us or anyone, in percent, named
    by the gate's waypoint; green at 100%.
  - "Jump gate: materials still needed" (table): per material, what is left to supply, what the gate has and what it
    needs in all, the most needed first. A material the gate has all of drops off the table. No gate column: the bot
    considers only the home system's gate (D68), and the stat names it. "still needed" comes next to the material, so
    on a phone it shows without scrolling sideways; "supplied" and "required" scroll.
  - "Jump gate materials" (bar gauge): each material's share of what the gate needs.
  - Two pods exporting the same rows (a rollout) count once (`max by (site, trade_symbol)`).
- **Descriptions brought up to date:** the dashboard's mentions the jump gate. "Roles" lists the reasons `gathers_first`
  (D58, missing until now) and `construction` (D65). "Purchase order" lists the tiers as the bot numbers them now:
  4 SurveyorPerArea (D55, missing until now), 5 CargoShips, 6 Construction (the gate's next load, with the material in
  the ship column and its market in the shipyard column), 7 Probes, 8 Alternating. "Spent per hour" names the ledger
  category ConstructionBuy, and "Profit per hour by activity" the activity construction (always a loss: supplying
  pays nothing). On the markets dashboard, "Shipyards" lists Construct among what a ship for sale can do: a cargo ship
  or the command ship can build the gate (slice 2.11 judges it as the fleet table does).
- The cluster runs slice 6.6 since gembernodes#52 (projects main `851426a9`). The panels say "No data" until its
  construction plan (`Automation.Plan.Construction.Enabled`, off by default) has seen the home gate under construction.
  On 2026-10-04 the home gate, X1-DC53-I55, was already complete, so they stay empty until the server reset (13:00Z)
  gives a new home system, whose agent starts with the plan off.
- Tested: the five queries with `promtool test rules` (`prom/prometheus` v2.55.1) against synthetic series, every query
  taken verbatim from the JSON: a gate under construction exported by two pods (counted once), a complete gate (100%,
  nothing still needed), no gate (no data, not 0), another namespace left out. The panels in Grafana 11.6.1 against a
  local Prometheus scraping a gate under construction and then a complete one, looked at in a browser at desktop and
  phone width. `scripts/validate.py` with flux, kubeconform and helm: no errors, no warnings. Dashboards reload without
  a Grafana restart.

## 2026-10-04 — Tailscale subnet router: Grafana from outside the LAN

Asked on 2026-10-04, from away: reach Grafana remotely. Tailscale used to give access to the LAN and
stopped working. It was never in this repository (nothing in Git or its history), so it was set up by
hand, and with nobody on the LAN there was no way to look at it or restart it.

- **A Tailscale subnet router in the cluster** (`infrastructure/tailscale/`): one pod, tailnet device
  `gembercluster`, routing to `192.168.1.200/29` (the nodes, .201–.203) and `192.168.1.224/28`
  (MetalLB's pool, .230–.239). From a device on the tailnet Grafana is at
  `http://192.168.1.230/grafana`, the same URL (and `root_url`) as at home, so nothing in Grafana
  changes. Postgres (.232) and SSH to the nodes should work the same way (not tried).
- **Narrower routes than the LAN's /24 on purpose:** `192.168.1.0/24` is a common home network, and a
  phone or laptop on such a network elsewhere would send .230 to its own LAN. The more specific routes
  win there. Widen `TS_ROUTES` if more of the LAN is needed.
- **In the cluster, not on the nodes:** Flux can deploy and repair it from Git with nobody home, which
  is what was missing this time. The other side: it is down whenever the cluster is, where tailscaled
  on the nodes would not be.
- **Its own Flux Kustomization** (`clusters/home/tailscale-kustomization.yaml`), like
  `system-upgrade-plans`, depending only on `namespaces`: it doesn't wait for infrastructure to be
  Ready, and a mistake in it doesn't hold up the apps' deploys.
- **State in a Secret** (`subnet-router-state`, `TS_KUBE_SECRET`) plus `TS_AUTH_ONCE`: restarts and
  kured reschedules keep the same device, and the auth key is only used for the first login. The pod
  creates the Secret and Flux doesn't manage it; deleting it (or the namespace) means a new auth key
  and a new device.
- **Userspace networking:** no privileges (UID 1000, all capabilities dropped). Connections to the LAN
  leave from the pod IP, which grafana-internal's allowlist (`10.0.0.0/8`) accepts.
- Image pinned to `ghcr.io/tailscale/tailscale:v1.102.5`, the newest stable tag on 2026-10-04.

### Setup (before merging)

1. Tailscale admin console → Settings → Keys → **Generate auth key**: Reusable on (a failed first start
   can then simply retry), **Ephemeral off** (an ephemeral device is deleted when it's offline for a
   while, e.g. during a reschedule, and could not come back), Pre-approved on if device approval is
   enabled.
2. 1Password, vault Gembercluster: a new **Password** item named `tailscale-authkey` with the key as its
   password. The operator turns it into the Secret `tailscale-authkey`, key `password`.
3. Merge. Flux applies it within a couple of minutes and the pod logs in once the Secret exists.
4. Admin console → Machines → `gembercluster` → ⋯: **Edit route settings** and approve both routes, and
   **Disable key expiry**. Untagged devices otherwise need a new login after 180 days, which for this
   pod means a new auth key.
5. On the phone or laptop: Tailscale on, with subnet routes allowed (the default on iOS, Android, macOS
   and Windows; `--accept-routes` on Linux), then open `http://192.168.1.230/grafana`.

If something is wrong the alert emails say so after 15 minutes ("Container crash-looping or failing to
start"): `CreateContainerConfigError` means the Secret or its `password` key is missing (step 2),
`CrashLoopBackOff` usually a rejected auth key (step 1; replace the key in 1Password and wait for the
operator's 10-minute sync).

```bash
kubectl -n flux-system get kustomization tailscale
kubectl -n tailscale get pods,secrets
kubectl -n tailscale logs deploy/subnet-router
```

### The old setup

Look it up in the admin console (Machines): its name and "Last seen" tell where it ran and when it
stopped. An "Expired" badge means its key expired (180 days by default). Tailscale's docs say an admin
can then use "Temporarily extend key" (30 minutes) and, within that time, "Disable key expiry", without
touching the device, as long as it is still running. Remove the old device once `gembercluster` works.

## 2026-10-04 — SpaceTraders settings: what the next run starts with

Asked on 2026-10-04, after the server reset of 13:00Z left the new agent with most plans off: every plan on by default,
the settings you set carried over to the next agent, and "a separate set of endpoints to only affect future runs"
(Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.12 and decision D69, branch `ccr-856636cc-qj1te0`, which adds the
label `next_run` to `spacetraders_setting_info`).

- **"Settings"** on the SpaceTraders dashboard has a **next run** column after **value**: what the agent the next server
  reset registers starts with, the value chosen for it or else the default, with the same on and off as "value".
- "value" and "next run" are 180 pixels wide each ("value" was 300), so on a phone both fit beside each other once the
  table is scrolled sideways. A longer value (`Trade.ShipPurchases`) is cut off; the eye icon that hovering over the
  cell shows opens all of it.
- The description says how to set them: `PUT /settings/{key}` now and for the next runs, `PUT /settings/next-run/{key}`
  only for the next runs, `DELETE /settings/next-run/{key}` for the default again. It no longer says a setting can be
  changed on the bot's own dashboard: its Settings page only shows them.
- The same branch deploys the bot at projects main `52a73fd5` (slice 2.12, projects#156), in both deployments. Its first
  start adds `agent_settings."FollowsDefault"` and `next_run_settings` to the database, switches on the plans the current
  agent has had off since the reset of 13:00Z, and keeps any setting changed before it (D69). Each switch is a
  `SettingChanged` journal line, so a blue "Setting changes" annotation. Until the new pod runs, the column is empty.
- Tested: the panel in Grafana 11.6.1 against a local Prometheus (v2.55.1) scraping the series as the bot writes them,
  with the seed's settings as test data and three next-run values changed, looked at in a browser at desktop and phone
  width: the columns setting, value, next run and what it does, on and off in both. `scripts/validate.py` with flux
  2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings. Dashboards reload without a Grafana restart.

## 2026-10-04 — SpaceTraders dashboards per server reset

Asked on 2026-10-04, after the server reset: "Can we key all the Grafana data off the agent ID (or something else that's
different between resets) so data does not mix between different agents/different resets?", with the reset date as the
key, on all three dashboards (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.13 and decision D70, branch
`claude/spacetraders-run-label`, which puts the label `reset_date` on every `spacetraders_*` series and the property
`ResetDate` on every log line). The bot registers the same symbol after every reset, so only the reset date tells two
runs apart.

- **A "Reset" picker** is the first variable of the SpaceTraders, markets and systems dashboards: the `reset_date` values of
  `spacetraders_agent_credits` in the time range, newest first, so a dashboard opens on the run that runs now. It is
  multi-value without "All": tick several to compare runs.
- **Every Prometheus query** filters on it (`reset_date=~"$reset_date"` in each selector of a `spacetraders_*` metric),
  the markets and systems pickers too, so their lists hold only that run's systems, markets and goods. An `increase()`, an
  `offset 1h` or a table over the range no longer adds two runs up.
- **The Loki queries:** the journal, the survey journal, the exploring journal and the "Setting changes" markers keep the
  chosen run's lines (`| json …, ResetDate | ResetDate=~"$reset_date"`). "Errors" keeps them and the lines that carry no
  run: the web UI's, the init container's, and a start's first lines before the agent is known. "Log lines per hour"
  counts those too (`drop __error__`), as the log-volume alert does.
- **Left unfiltered:** the "Bot" stat (`up` is Prometheus's own series, without the label) and the "Server resets"
  markers, the line between two runs. The alert rules don't change: they look at what the bot reports now.
- **The links between the three dashboards pass the picker on** (`includeVars`), and the system with it.
- **Data from before the deploy has no reset date**, so the picker can't show it: the run of 2026-10-04 shows from the
  deploy of the bot's build with slice 2.13 on. Deploy that build with these dashboards. Until then the picker is empty.
- Tested against the cluster's Prometheus and Loki through port-forwards, read-only: every changed query, with the picker
  matching anything, against the query as it was. All 131 changed queries ran, the pickers' included: 119 answered
  identically, 11 differed only by the seconds between the two queries, and "Log lines per hour" answered 675 both ways
  once it kept the lines without a run. Not yet looked at in a browser: the picker has no values until the bot's build
  runs.

## 2026-10-04 — SpaceTraders ship names

Asked on 2026-10-04: "SHIPS are now named by the game in ascending order. Can we make custom names within the API which
should be type-number … Bonus points if there's a list of relevant names for each of the types, one of which is picked per
reset to call that type" (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.14 and decision D72, branch
`claude/dreamy-albattani-zo7njw`, which adds `spacetraders_ship_name_info{ship,name,type}` and the property `ShipName` on
every log line about a ship). The API can't rename a ship, so the name is the bot's own, shown beside the game's symbol:
one name per ship type each reset, from a list per type, numbered in the order the ships joined the fleet (MARINER-2 is the
second probe of the run of 2026-10-04).

- **Fleet** and **Roles** on the SpaceTraders dashboard have a **name** column after **ship**:
  `max by (ship, name) (spacetraders_ship_name_info{…})`, merged on `ship` as the other columns are; in Roles only for the
  ships on the board (`and on (ship)` the role series), as its "can do" column is.
- **The journals** (the journal and the survey journal on the SpaceTraders dashboard, the exploring journal on the systems
  dashboard) start a line about a ship with its name in brackets: `[PICKAXE-1] MiningStarted: ship SPECTER-3 mines …`
  (`| json …, ShipName, … | line_format "{{ if .ShipName }}[{{ .ShipName }}] {{ end }}{{ .message }}"`). A line about no
  ship reads as before.
- **The `ship` label and `ShipSymbol` stay the game's symbol,** so every other panel, the alert rules and the links between
  the dashboards work as they did.
- **Until the bot runs a build with slice 2.14,** the column is empty and no journal line has a name: deploy that build
  with these dashboards.
- Tested: `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings. The two
  PromQL queries with `promtool test rules` (v2.55.1) against made-up series: the picker leaves another run's names out,
  and Roles keeps only the ships on the board. The three LogQL queries with `logcli --stdin` (v3.5.5) against lines in the
  bot's JSON: `[PICKAXE-1] MiningStarted: …` for a line with `ShipName`, unchanged without one, another run's left out. Not
  looked at in a browser: the column has no data until the build runs.

## 2026-10-04 — SpaceTraders market tree: trade volumes

Asked on 2026-10-04, after asking why the bot doesn't trade SHIP_PARTS, which the market tree showed bought for 2,870 and
sold for 7,878, a difference of 5,008: "Oh right, not enough trade volume. Can you add the buyers trade volume to the
grafana market tree part?" The trading plan trades only a full hold, in one purchase and one sale (Gemberkoekje/projects
`SpaceTraders/PLAN.md` decision D56): a route counts only when both markets' trade volumes are at least the ship's free
hold. The market tree showed the prices without the volumes, so a large difference looked tradeable when it wasn't.

- **"Market tree: goods traded in $system"** on the markets dashboard has two more columns. **sell volume**, after
  "sell for", is the buyer's: the trade volume at the market that pays most for the good ("sell at"). **buy volume**,
  after "buy for", is the trade volume where the good is cheapest ("buy at"), as D56 needs both. Each is
  `spacetraders_market_trade_volume` at the market the column beside it names, chosen the way that column chooses it:
  `max by (good) (… and on (good, waypoint, reset_date) bottomk by (good) (1, …purchase_price… > 0))`, and `topk` of
  the sell price for sell volume. `reset_date` in the join keeps two ticked runs apart; two pods during a rollout count
  once.
- **The description** says what the volumes are, and that the pair shown is traded only when both volumes are at least
  the trader's free hold (D56); another pair, with a smaller difference, may be.
- **Fixed widths for the short columns**, as in "Shipyards": 120 pixels for "buy at" and "sell at", 100 for the prices,
  the volumes and the difference. At 1920 pixels every column fits, the longest "made from" lists included (before,
  "ELECTRONICS, MICROPROCESSORS" was cut off). At 1440 with Grafana's menu docked the table scrolls sideways, as it
  already did; on a phone it scrolls sideways, as the other tables do.
- Uses the metrics the bot exports now: no new build needed. Dashboards reload without a Grafana restart.
- Tested: the panel's six queries with `promtool test rules` (v2.55.1), taken verbatim from the JSON, against made-up
  series: SHIP_PARTS made at one market (15 at once) and bought at two (6 and 13 at once), FABRICS and FUEL, a second pod
  with a newer volume, an earlier run at the same waypoints, and another system and namespace, left out. With the join on
  `good, waypoint` alone, two ticked runs mixed their volumes and the test failed. The panel in Grafana 11.6.1 against a
  local Prometheus scraping the series from two pods, looked at in a browser at 1920, 1440 and 390 pixels wide: one row
  per good, each volume the one of the market beside it, a tie for the cheapest market included. `scripts/validate.py`
  with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings.

## 2026-10-04 — SpaceTraders snapshots in Grafana (slice 2.15)

Asked on 2026-10-04: "Can you expand the JSON export to include shipyard information, and can you make these jsons
available through Grafana? If we do that, is everything from the webUI covered in Grafana?", then "I'd like the snapshots
to be made whenever a new discovery is made. So a shipyard with a new ship type or a market with a new good type, in
addition to the times they are currently made." (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.15 and decision D73,
branch `ccr-a2ff9235-gidedj`, which puts every cached market and shipyard in the bot's snapshots and takes one at every
discovery.) Grafana read only Prometheus and Loki, which can't hold a JSON document; the choice was the Infinity data
source, reading the bot's internal API with its API key.

- **The Infinity data source** (`yesoreyeram-infinity-datasource` 3.11.1) comes from Grafana's own background preinstall
  (`grafana.ini` `[plugins] preinstall`), next to the plugins Grafana preinstalls itself. Pinned: 4.x needs Grafana
  11.6.11 or later, and the chart's newest 8.x ships 11.6.1. Not the chart's `plugins` value: that installs from the start
  script, which runs with `bash -e`, so a start that can't reach grafana.com stops Grafana (tried: the container exits
  with 1). The preinstall logs it and Grafana runs on, the snapshots dashboard failing until a start that reaches
  grafana.com. Once on Grafana's volume the pinned version isn't fetched again.
- **The SpaceTraders API data source** (uid `spacetraders-api`) calls
  `http://spacetraders-api-service.spacetraders.svc.cluster.local/spacetraders/api` with the header `X-Api-Key`, from
  `$__env{SPACETRADERS_INTERNAL_API_KEY}`. Infinity reads its base URL from `jsonData.url` and calls only the hosts in
  `allowedHosts`; Grafana's data source proxy reads `url`, which the dashboard's downloads go through.
- **The key:** `infrastructure/monitoring/spacetraders-secrets.yaml` copies the bot's 1Password item into the monitoring
  namespace (the operator copies every field), and the Grafana pod gets only `SPACETRADERS_INTERNAL_API_KEY`
  (`envValueFrom`, optional: without it Grafana starts, and only the snapshots dashboard fails, with the bot's 401). No
  step by hand: the item exists.
- **What the key allows:** what it allows the bot's own dashboard, which hands it to every browser that opens it
  (SpaceTraders B22). Through Grafana a logged-in user can also call the API's PUT and POST endpoints, switching
  automation off or changing a setting: the data source proxy forwards every method, and an Infinity query may POST. A key
  that only reads, for Grafana, would close that; it isn't built.
- **The "SpaceTraders snapshots" dashboard** (uid `spacetraders-snapshots`, linked from and to the three other SpaceTraders
  dashboards):
  - **Snapshots of the run under way:** when, why (`Startup`, `Discovery`; the run's first says so) and, for a discovery,
    what was new and where; **JSON** downloads the snapshot as the bot saved it (a new tab, so Grafana's router leaves
    the link alone; the browser needs no key), **show below** picks it. The bot keeps only its own agent's snapshots, the
    run's first and the 10 newest.
  - **The picked snapshot** (the "Snapshot" picker, newest first): a summary row, what it found, its ships, its shipyards
    (one row per ship type: price, supply, activity, tank, hold, mounts and modules where the listing is cached, and
    when it was seen) and its markets (one row per good; without prices, what the market imports, exports and
    exchanges). Each table is a JSONata expression over the snapshot's JSON (Infinity's backend parser), guarded so a
    snapshot without discoveries, shipyards or markets shows an empty table rather than an error.
  - **Discoveries:** the journal's `Discovered` lines for the picked resets (the "Reset" picker, as on the other three),
    which Loki keeps 31 days, after the snapshots themselves are pruned.
- **When this lands** Grafana restarts (its values change) and installs the plugin. Deploy the bot's build with slice 2.15
  with it: an older build lists its snapshots without why, and they hold only the market and shipyard where a ship was.
- Tested in Grafana 11.6.1 with Infinity 3.11.1 and the cluster's settings (served at `/grafana/`), against a stand-in for
  the bot's API that serves two snapshots the bot's own code wrote and checks the key, a local Prometheus for the Reset
  picker and a local Loki fed `Discovered` lines in the bot's JSON:
  - the data source sent the key from the environment, and every panel's query answered for a startup snapshot and a
    discovery snapshot, a market without prices and a ship in transit included;
  - in a browser at 1600 and 390 pixels wide: the pickers filled, no panel showed an error, "show below" picked the
    snapshot, and the JSON link, opened with only Grafana's login, downloaded `discovery-snapshot-2-…json`, the bot's
    file byte for byte;
  - the proxy forwarded POST, PUT and DELETE with the key, as described above;
  - with grafana.com unreachable: the preinstall logged a failure and Grafana served; the chart's `plugins` value
    stopped it; with the plugin already on the volume, it started either way.
  - `helm template` of chart 8.15.0 with these values: `[plugins] preinstall`, the data source with
    `$__env{SPACETRADERS_INTERNAL_API_KEY}` verbatim, and the optional key in the pod's environment.
    `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings.

## 2026-10-04 — SpaceTraders market tree: D74 in its description

Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 6.13 (decision D74, branch `ccr-f3fba810-ie3vm6`) lets a trader carry
less than a full hold where the seller's supply is ABUNDANT: the smaller of the two trade volumes, still in one purchase
and one sale. The market tree's description, merged an hour earlier (gembernodes#61), said a pair is traded only when both
volumes reach the trader's free hold (D56). It now says the ABUNDANT case too.

- Only the description changes; the queries and columns are as gembernodes#61 left them.
- It describes the bot once the bot runs a build with slice 6.13: deploy that build with it.
- Tested: `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings.

## 2026-10-04 — SpaceTraders profit by ship (slice 2.16)

Asked on 2026-10-04: "For spacetraders, I'd like to see each ships total profit. So -purchase price-market buys+market
sales-fuel (plus or minus any other relevant ship-specific credit changes)" (Gemberkoekje/projects `SpaceTraders/PLAN.md`
slice 2.16, branch `ccr-fea929ec-ptl3vh`, which adds `spacetraders_ship_ledger_credits{ship,category}`: each ship's ledger
since it joined the fleet, summed by ledger category, earnings positive and costs negative).

- **"Profit by ship"** on the SpaceTraders dashboard, under Roles; the panels below moved down by its height (10). One row
  per ship, most profitable first: ship, name, **profit**, then what it is made of: **purchase** (`ShipPurchase`,
  `MountPurchase`, `ModulePurchase`), **market buys** (`TradeBuy`), **market sales** (`TradeSell`, and `MiningSell`, which
  the bot doesn't book), **fuel** (`FuelPurchase`) and **other** (every other category: `AntimatterPurchase`,
  `ConstructionBuy`, `Repair`, …), so the columns after profit add up to it. Costs are negative; profit is green from 0 and
  red below; the bottom row sums each column, the fleet's totals.
- Each column is `sum by (ship) (max by (ship, category) (spacetraders_ship_ledger_credits{…, category=~"…"}))`: the
  `max by (ship, category)` first, so two pods during a rollout count once. Then
  `or 0 * max by (ship) (spacetraders_ship_value_credits{…}) and on () count(spacetraders_ship_ledger_credits{…})`: a ship
  with nothing in a column shows 0 rather than an empty cell, but only once the bot exports the ledger, so before that the
  numbers stay empty rather than read 0.
- Fixed widths for ship (105 px), name (130, for HUMMINGBIRD-12) and profit (100): on a phone those three fit and the
  breakdown scrolls sideways, as the other tables do.
- The contract's payments are booked to the agent, not a ship, so no row has them; the description says so and points to
  "Profit per hour by activity".
- **Until the bot runs a build with slice 2.16,** the table lists the ships and their names without numbers: deploy that
  build with this dashboard.
- Tested: the seven queries with `promtool test rules` (v2.55.1), taken verbatim from the JSON, against made-up series:
  a starting ship that trades and jumps, a probe without ledger rows (0 in every column), a mining drone on two pods
  (counted once), a builder with a mount and the jump gate's materials, the run before with the same symbols and another
  namespace (left out), and a bot without the metric (no numbers): 13 checks, each row's columns adding up to its profit.
  The table in Grafana 11.6.1 against a local Prometheus scraping the series as the bot writes them, looked at in a browser
  at 1600 and 390 pixels wide: sorted by profit, zeros for the probe, the totals row, and in place between Roles and
  Purchase order without overlap. (Headless Chromium in a container with a POSIX locale needs an explicit `en-US`:
  Grafana's frontend fails on `en-US@posix`.) `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1:
  no errors, no warnings.

## 2026-10-04 — SpaceTraders: the trading plan's order under the market tree (slice 2.17)

Asked on 2026-10-04: "Can you, in a new pr, add the exact logic to the market tree view that is used to determine which
trade is done first?" (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.17 and decision D75, projects#168, which adds
`GET /status/trading-routes`.) The trading plan ranks each free trader's routes with the trader's hold, fuel and position and
the credits, which Grafana can't recompute from Prometheus; the bot publishes the order it works out instead.

- **"Trade routes, in the order traders take them"**, a table under "Market tree: goods traded in $system" on the markets
  dashboard (12 rows; the panels below moved down by that). It reads `/status/trading-routes` through the SpaceTraders API
  data source (slice 2.15): the trading plan's state as its last pass stored it. First the routes traders hold, with the
  trader; then the lucrative routes no trader holds, numbered best first (a route that feeds a pricier good first, D15, then
  the most profit after fuel). Columns: order, trader (`waiting` for one no trader holds), good, buy at, sell at, units
  (D56, D74), profit after fuel, per unit, feeds, could take it (the free traders it was lucrative for) and as of (when the
  plan last changed the list). The description states the plan's rules.
- **Infinity's backend parser** returns the columns in alphabetical order, so an "organize" transformation puts them back,
  as on the snapshots dashboard; the JSONata expression wraps its rows in `[...]`, so a single route stays a list.
- **Empty:** "No routes: no trader holds one, and none waited at the trading plan's last pass". Not system-filtered: the
  plan's state covers every system its traders work in.
- **The market tree's description** points to the table.
- It shows data once the bot runs a build with slice 2.17; until then the endpoint answers 404 and the panel an error.
  Deploy that build with it.
- Tested in Grafana 11.6.1 with Infinity 3.11.1 and the data source as the cluster has it (the key from the environment),
  against a stand-in for the bot's API that checks the key and serves the JSON the bot's own endpoint wrote in its test:
  - the panel's query through Grafana's query API: seven routes in the bot's order, one route, and none (no rows, no error);
  - in a browser at 1920, 1440 and 390 pixels wide: every column fits at 1920; at 1440 with Grafana's menu docked and on a
    phone the table scrolls sideways, as the market tree does, with the good's name whole; the empty table shows its
    message; the table sits under the market tree, the rows below moved down without overlap.
  - `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings.

## 2026-10-05 — SpaceTraders: why the other goods aren't traded (slice 2.18)

Asked on 2026-10-05: "Can the new list also add why the other goods are not considered for trading?" (Gemberkoekje/projects
`SpaceTraders/PLAN.md` slice 2.18 and decision D76, projects#170, which adds `notTraded` to `GET /status/trading-routes`.)
For each good with a price gap (a market in the system sells it for less than another pays for it) that no listed route
carries, the trading plan says why: the first of its route checks that the good's route failed, for the free trader that
got furthest with it.

- **"Goods not traded, and why"**, a table under "Trade routes, in the order traders take them" on the markets dashboard
  (12 rows; the panels below, and the one inside the collapsed "Market tree: all goods" row, moved down by that). It reads
  `notTraded` from the same endpoint through the SpaceTraders API data source. Columns: good, check (the check that failed,
  in words: buy market out of reach, sell market out of reach, no full hold, too few credits, too little profit, below the
  listed routes), buy at, sell at, why not (the bot's sentence: the trader first, then the check's figures) and as of
  (when the plan's last pass with a free trader found it). The description states the checks in their order.
- **A table of its own**, not rows in the routes table: Grafana 11.6 sizes a table's rows by one wrapped column only, so in
  one table the reasons were either cut off, or long candidate lists and goods spilled over their rows; and a good that
  isn't traded has no units, profit, feeds or candidates, which left five empty cells a row. Here "why not" wraps, and its
  rows grow to fit it.
- **Empty:** "None: every good with a price gap is in the routes above, or no pass of the trading plan with a free trader
  has found one yet". A build without slice 2.18 sends no `notTraded`, and the table shows the same.
- **The routes table** is as slice 2.17 left it; its description and the market tree's point to the new table.
- Tested in Grafana 11.6.1 with Infinity 3.11.1 and the data source as the cluster has it, against a stand-in for the bot's
  API that checks the key and serves the JSON the bot's own endpoint wrote in its test:
  - the panel's query through Grafana's query API: six goods with every check, goods without routes, the routes without
    `notTraded` (an older build) and nothing at all (no rows, no error);
  - in a browser at 1920, 1440 and 390 pixels wide: every column fits at 1920 and 1440, and the reasons wrap; on a phone the
    table scrolls sideways, as the routes table does; the empty table shows its message; the table sits under the routes
    table, the rows below moved down without overlap.
  - `scripts/validate.py` with flux 2.5.1, kubeconform v0.8.0 and helm v3.17.1: no errors, no warnings.

## 2026-10-05 — SpaceTraders: goods that wait for a free trader (B66)

Asked on 2026-10-05: "Assault Rifles should make a tidy profit at 2191, yet it doesn't even show up in the Goods not
traded and why tab." (Gemberkoekje/projects#179, `SpaceTraders/PLAN.md` B66.) A good whose route waited for a free trader
had no row, being listed among the waiting routes, and once every trader was on a trip the waiting routes went: the good
was in neither table. The bot now gives such a good a row with the reason `waiting`.

- **"Goods not traded, and why"** maps `waiting` to "waits for a free trader", and `no_room`, the reason that replaced
  `not_full_hold` in the bot's slice 6.16 (D79), to "no room": both showed as the raw code. `not_full_hold` stays mapped,
  for an older build.
- **The table's description** lists the checks as the bot runs them since D79 (room in the hold and a price and trade
  volume at both markets, a unit the credits pay for, the first unit and the trip earning the minimum) and says what
  "waits for a free trader" means. The table shows every good no trader's route carries.

### How it was tested

- The dashboard JSON parses, and only the panel's mappings and description changed. `scripts/validate.py` runs in CI
  (flux, kubeconform and helm aren't installed on this PC).

## 2026-10-05 — SpaceTraders: the jump gate's miners in the purchase order (slice 6.25)

For the bot's slice 6.25 (Gemberkoekje/projects `SpaceTraders/PLAN.md`, decision D92, branch `ccr-ca2bf7e9-hweozt`):
while the jump gate needs materials, the mining plan buys a mining drone per ore every half hour for the smelters that
make the gate's metals (IRON_ORE into IRON for FAB_MATS, COPPER_ORE into COPPER for ADVANCED_CIRCUITRY), until each has
its ore at HIGH. Asked on 2026-10-05: "Same tier as gate loads, capped. If the gate can be built, it should be built,
otherwise extra miners can be built."

- **"Purchase order"**: the description says that a Mining plan `SHIP_MINING_DRONE` at position 6 (Construction) is one
  of the gate's miners, which waits while a load of the gate can be bought and is bought while the load waits for its
  markets. No query changed: the bot reports it with the existing metric, at the Construction tier.

### How it was tested

- The dashboard JSON parses, and only the panel's description changed. `scripts/validate.py` runs in CI.

## 2026-10-06 — SpaceTraders: trade routes per hour (slice 6.27)

For the bot's slice 6.27 (Gemberkoekje/projects `SpaceTraders/PLAN.md`, decision D95, branch
`claude/spacetraders-profit-per-hour`): the trading plan ranks its routes by what they earn an hour over the whole trip
from where the trader is, within its order (the jump gate's materials first, exchanges last, end products at half). Asked
on 2026-10-06: "I want a "profit per time unit" so the system can choose between a short route that pays less or a long
route that pays more."

- **"Trade routes, in the order traders take them"** (markets dashboard): two columns after "per unit", **minutes** (the
  trip's time, one decimal) and **per hour** (the rate the plan ranks by), from the bot's `expectedMinutes` and
  `creditsPerHour`. A route without a time (cargo a trader already held, or a bot without slice 6.27) shows "—" in both.
  The description now states the plan's order as it is: as many units as each earn the minimum, in batches (D79); the
  gate's materials first (D89, D90), exchanges last (D91), otherwise the most per hour (D95), an end product's rate at
  half (D85); one buyer at a time (D80). It still said full holds (D56, D74) and the most profit after fuel.

### How it was tested

- The dashboard JSON parses. The table's JSONata expression, evaluated with jsonata 2 (JavaScript) against the
  endpoint's answer with the new fields, without them (the bot as it runs now) and with no routes: the two columns
  filled, "—" (null), and no rows. `scripts/validate.py` runs in CI.
- Deploy it with the bot's build of slice 6.27; before that both columns show "—".

## 2026-10-06 — SpaceTraders API: CPU limit 2 cores, memory limit 2 GiB

Asked on 2026-10-06, after a watch on the bot found its CPU limit throttling it in 47% of the scheduling periods and its memory
at 87% of the limit: "Can we up the allowed CPU usage, and can you investigate whether we have memory space to up that as
well without running into issues?" Only the API container's limits change (`apps/spacetraders/deployment-api.yaml`): CPU
500m → 2, memory 1Gi → 2Gi. Its requests (100m, 512Mi) and the web UI stay as they were. To understand this, start by reading
that file's `resources:` block, then the numbers below.

### What the numbers said (Prometheus, 2026-10-05 and 06)

- **CPU.** The container uses 0.22–0.26 cores on average (p99 0.33, worst 0.39, over two-minute windows) yet was throttled in 47%
  of its 100 ms scheduling periods over 24 hours (p99 71%). Throttled time is 7% of wall time at the median, 31% at the 99th
  percentile and 50% at worst. So the bot works in short bursts over the 50 ms a 500m limit gives each period, not in a
  sustained load. The nodes have 4 cores each and were at most 37% busy over seven days (gembernode-01, where the bot runs: 29%).
- **Memory.** The working set is 680–890 MiB across the last day's pods and flat: 780 MiB four minutes after a start, and an
  11.5-hour pod grew 21 MiB in ten hours. The highest peak was 892 MiB (87% of 1 GiB). The managed heap is only about 52 MiB and
  the GC paused 1.4% of the time: the rest is runtime and native memory, reached at startup. So the limit is room, not a
  target. One thing a bigger limit can change: .NET's GC measures its memory load against the limit and turns aggressive
  above 90% (`GCHighMemPercent`), which the 87% peak came close to, so with more room it may keep a little more heap. The heap is
  small, so the effect should be small too; the check after the deploy shows it.
- **Free memory on the nodes** (7.67 GiB each). Over 15 days the least available was 4.0 GiB on gembernode-01 and 3.7 and 3.6 GiB
  on the other two. In that time: no node-level OOM kill, at most 5 seconds of memory stall in a week, no evicted pod and no
  container OOMKilled. The memory limits on gembernode-01 total 2.2 GiB, and 3.2 GiB with this change (41% of the node). The other
  nodes' limits already add up to 101% and 125% of their memory, and what they actually use is 54–62%. The namespace has no
  quota or limit range, and the cluster has no admission policy engine.

### Decisions

- **2 cores, not 1.** It ends the throttling and costs nothing while the bot is quiet. .NET takes its processor count from the CPU
  limit rounded up: 500m gave 1 (`system_runtime_dotnet_process_cpu_count`), 2 gives 2, so the thread pool starts with two
  threads instead of one. Nothing in the bot reads the processor count, and Wolverine's default parallelism is the greater of the
  processor count and 5 (the documentation of `Endpoint.MaxDegreeOfParallelism` in WolverineFx 6.44.0), so messages are
  handled five at a time either way. `1000m` would double the quota without changing the count: the alternative if 2 is too much.
- **2 GiB.** 2.2 times the highest peak. If the bot ever used all of it, the nodes would still have at least 2.5 GiB free, counted from
  their worst moment of the last 15 days.

### Gotchas

- The pod restarts when this merges: `strategy: Recreate`, so about 90 seconds without the bot, like any deploy. The image doesn't
  change, so there is no CI run to wait for.
- The memory request (512Mi) is below what the bot uses (about 800 MiB): the scheduler books less than the bot takes, and under
  memory pressure on its node the bot would be among the first to be evicted. Not changed, because the nodes have gigabytes spare;
  raise it to about 1Gi if the cluster ever fills up. The CPU request (100m) is likewise below the mean use, which matters only
  when a node's CPU is contended.
- Prometheus scrapes once a minute, so the shortest rate window that works is 2m: bursts shorter than that show only in the
  throttling counters.

### How it was measured, and what to check after the deploy

- Container, `container="spacetraders-api"`: `rate(container_cpu_usage_seconds_total[2m])`, throttled share
  `rate(container_cpu_cfs_throttled_periods_total[2m]) / rate(container_cpu_cfs_periods_total[2m])`, throttled time
  `rate(container_cpu_cfs_throttled_seconds_total[2m])`, `container_memory_working_set_bytes`; the .NET side
  `system_runtime_gc_heap_size`, `system_runtime_dotnet_process_cpu_count`. Nodes: `node_memory_MemAvailable_bytes` (min over 15d),
  `node_vmstat_oom_kill`, `node_pressure_memory_waiting_seconds_total`, and `kubectl describe node` (allocated resources).
- After the deploy expect the throttled share to fall well under the 47% above and the working set to stay near 0.8 GiB. If memory
  climbs instead, the 1 GiB limit was hiding a leak.
- The manifest parses and `kubectl kustomize apps/spacetraders` renders with the new limits; `scripts/validate.py` runs in CI.

## 2026-10-09 — SpaceTraders: two runs on one chart (slice 2.19), and 31 days in Prometheus

Asked on 2026-10-09 (Gemberkoekje/projects `SpaceTraders/PLAN.md` slice 2.19, decision D123): "If possible, I'd like the
option to overlay 2 (weekly) runs, so I can compare the value curve and see if it becomes better", with "Picker + 31 days
in Prometheus". Every series already carries its run's reset date (slice 2.13, D70), but each run shows on its own dates.

- **"Compare with"**, the SpaceTraders dashboard's second picker: the runs Prometheus holds, the newest first, but the one
  under Reset (`query_result` over `spacetraders_agent_credits`, 31 days either side of the time range's end, so the list
  doesn't depend on the time range). It opens on the run before the one under Reset.
- **"Total value, two runs"** and **"Value gained per hour, two runs"**, under Total value: the run under Reset as a solid
  line, the compared run dashed and shifted so both runs start at the same moment. A run starts with its
  first sample. The queries are Total value's top line and Value gained per hour's, with an `offset` on every selector of
  the compared run.
- **Two hidden variables**, `shift` and `shift_hour`: the seconds between the two runs' first samples (to 5 minutes:
  `min_over_time(timestamp(...)[62d:5m] offset -31d)`), and that plus an hour. Negative when the compared run is the newer
  one, which Prometheus allows since 2.33. With no run to compare with they are 1 and 3601: PromQL refuses `offset 0s`, and
  the compared run's selectors (`reset_date="$compare_with", reset_date!=""`) then match nothing, the unlabelled data from
  before slice 2.13 included.
- **Prometheus keeps 31 days** (`server.retention: "31d"`; the chart's default was 15 days), like Loki, so runs up to about
  four weeks back can be compared. The TSDB grows to about twice its size on the QNAP NFS share; the claim asks for 2Gi,
  which the NFS driver most likely doesn't enforce. The older data stays until it is 31 days old: right after the deploy only
  the last 15 days are there.
- The Reset picker's description says how to lay two runs over each other.

### How it was tested

- `promtool test rules` (Prometheus 2.55.1, what chart 25.30.2 runs) against two synthetic runs and unlabelled older
  data, the dashboard's own queries with the variables put in as Grafana does: 18 checks, including the newer run under
  Compare with (a negative shift), a time range before the newer run began, no run to compare with, and a compared run that
  had ended.
- Grafana 11.6.1 against a local Prometheus holding a week-long run that ended two days ago and one that began 30 hours ago
  (backfilled with `promtool tsdb create-blocks-from openmetrics`), looked at in a browser at desktop and phone width: the
  pickers chose 2026-10-04 and 2026-09-27, the shift came out at 670,500 s against the 670,620 s between the first samples,
  both panels drew the two runs from the same start, and the reverse (the older run under Reset, over its own dates) drew
  the newer run over it. The dashboard JSON parses; `scripts/validate.py` runs in CI.

## 2026-10-09 — SpaceTraders: descriptions for slices 6.37–6.40

For the bot's slices 6.37–6.40 (Gemberkoekje/projects `SpaceTraders/PLAN.md`, decisions D119–D122, branch
`claude/laughing-babbage-f8yqdj`), the descriptions say what changes on the dashboards; no query changes.

- **Purchase order** (SpaceTraders): position 12, `MiningAbroad`, a miner for a system abroad, last of all (D122); an ore
  hound wherever a drone is bought, where the shipyard sells one (D120), the gate's miners included; an interceptor in a
  probe's place (D119); no ship bought where its shipyard has it SCARCE, and no row for a plan whose ship is SCARCE
  everywhere (D121).
- **Probes abroad** (systems): the interceptors count with the probes (the bot's `FleetRoles.IsProbe` counts them), and
  neither is bought at SCARCE.
- **Shipyards** (markets): an interceptor's "can do" is Probe, as a probe's.
- The dashboard JSON parses. Deploy with the bot's build of those slices; until then the text runs ahead of the bot.

## 2026-11-02 — Plotboek Generator demo on plotboek.gemberkoekje.nl; vortexplotboek down to its redirect

Asked on 2026-11-02 (Gemberkoekje/plotboek-generator, phase 5 of the generic split): a public demo of the
now-open-source Plotboek Generator, at plotboek.gemberkoekje.nl with gemberkoekje.nl/plotboek redirecting there.
Visitors read only, the owner grants write access to whoever asks, and a filled example comes back every night.
The vortexplotboek leftovers go, except the redirect.

To understand this, start by reading [apps/plotboek-generator/README.md](apps/plotboek-generator/README.md), then
[apps/plotboek-generator/deployment.yaml](apps/plotboek-generator/deployment.yaml) and
[ingress/plotboek-generator-ingress.yaml](ingress/plotboek-generator-ingress.yaml).

- **The app** (`apps/plotboek-generator`, namespace `plotboek-generator`): image
  `ghcr.io/gemberkoekje/plotboek-generator:1.1.0`, the first release with demo mode. Google sign-in;
  `Authentication__DefaultRole=Reader` makes everyone who signs in a Reader (sees everything, changes nothing);
  `Demo__Enabled=true` gives the banner, the example plotboek on the first start, and `POST /api/demo/reset`.
  `Localization__DefaultCulture=en` with `SupportedCultures=en,nl`: English by default, Dutch for a Dutch
  browser or through the switcher; the example data and the Word export are English.
  It runs as UID 1654 (the .NET image's `app` user) since the image itself runs as root.
- **The nightly reset** (`reset-cronjob.yaml`, 04:00 Europe/Amsterdam): curl with `Demo__ResetApiKey`. It wipes every
  event and plot document, removes visitors' accounts and writes the example again. Admins (`Authentication__Admins`)
  and everyone with an override role keep their account, so write access granted on the Admin page lasts.
- **No volume for the data-protection keys**: a redeploy signs everyone out, which a demo can live with, and a volume
  on the NFS share would need write access for UID 1654. The nightly reset doesn't restart the pod.
- **Ingress**: `plotboek.gemberkoekje.nl` with the 32k proxy buffers every OIDC app here needs, and a second Ingress
  that redirects `gemberkoekje.nl/plotboek` (nginx answers it; the target has no trailing slash, as with vortexplotboek).
- **vortexplotboek**: the deployment (replicas 0), the suspended sync cronjob, its seven OnePasswordItems and its
  data-protection PVC are gone; Flux prunes them. Left: the namespace, `vortexplotboek-service` and
  `ingress/vortexplotboek-ingress.yaml`, which still redirects the old URLs to plotboek.the-vortex.nl.
- **Error alerting**: the error-log alert and dashboard watched the `vortexplotboek` namespace, which logs nothing any
  more; they watch `plotboek-generator` instead.

### Left for the owner

- Before merging: release 1.1.0 (CI's image check fails until it exists), then steps 1–4 of the README: the database,
  the Google client, the 1Password item and the DNS name.
- After merging: dump and drop the old `vortexplotboek` database on the shared PostgreSQL once nothing needs it.
- The 1Password items `postgress-vortexplotboek-secret`, `oauth-google-vortexplotboek-secret`,
  `oauth-microsoft-vortexplotboek-secret`, `oauth-google-refreshtoken`, `sync-api-key` and `gemini-secret` are no
  longer used by the cluster. Check whether the Portainer stack on plotboek.the-vortex.nl still reads them before
  deleting them. Keep `bearer-secret` and `discord-secret`: ebi-cs-api and armabotcs use them too.

### How it was tested

- The product side: 1390 specs in the plotboek-generator repository, plus the demo host against a local PostgreSQL 18.
  On first start it wrote 1 plotboek, 7 paginas, 1 plotlijn, 5 dummy spelleiders and 5 domains (8 streams, 107 events).
  The reset answered 401 to a missing or wrong key and `{"removedAccounts":1}` to the right one: the visitor went, the
  editor and the admin stayed, and the same example came back. A second reset removed nothing.
- Every changed kustomization renders with `kubectl kustomize` (apps, ingress, namespaces, infrastructure/pvcs). `scripts/validate.py` was not run locally (no kubeconform here); CI runs it on the pull request.

## 2026-11-05 — DungeonTable: CPU limit 2 cores

Asked on 2026-11-05, after the player view lagged seconds behind the DM screen at the table: "increase the CPU limit as I
should have CPU to spare." Only the container's CPU limit changes (`apps/dungeontable/deployment.yaml`): 500m → 2. Its
requests (250m, 512Mi) and its memory limit (1Gi) stay as they were. To understand this, start by reading that file's
`resources:` block, then the numbers below.

### What the numbers said (a local run, not Prometheus)

- Measured on a copy of DungeonTable 1.7.0 running the campaign's largest level (138×177 squares, half of it revealed), in a
  cgroup with the same quota as the pod (50 ms per 100 ms period), with a DM screen and a player view open.
- One move of the projector's frame cost the server 60–560 ms of CPU (median 170 ms), and dragging the party token 30
  squares cost 1.4–2.2 s. Each change re-renders the DM screen as well as the projector, and the DM screen's renders
  dominate. Bursts like these run past the 50 ms a period allows: the cgroup was throttled in 25–40% of its periods
  during the runs.
- The same 500m limit throttled the SpaceTraders bot in 47% of its periods (2026-10-06, above); the nodes have 4 cores
  each and were at most 37% busy over seven days then.
- Throttling alone did not reproduce the seconds of lag at the table: the rest is the DM screen's traffic over a phone
  hotspot and the projector laptop redrawing the map, which DungeonTable addresses itself. The limit is the part this
  repository owns.

### Decisions

- **2 cores, as for SpaceTraders.** It ends the throttling and costs nothing while nobody is at the table. .NET takes its
  processor count from the limit rounded up, so the thread pool starts with two threads instead of one. Nothing in
  DungeonTable reads the processor count.
- **The request stays at 250m.** The app is idle except during a session, so the scheduler need not book more.

### Gotchas

- The pod restarts when this merges (rolling update), and every open DM screen and player view reconnects to the new pod.
  The table's state is in PostgreSQL and comes back, but don't merge it during a session.

### What to check after the deploy

- Container `container="dungeontable"`: the throttled share
  `rate(container_cpu_cfs_throttled_periods_total[2m]) / rate(container_cpu_cfs_periods_total[2m])` during a session should
  be near zero. (The pod exports no metrics of its own; these come from the kubelet.)
- The manifest parses (PyYAML). `scripts/validate.py` and `kubectl kustomize` were not run locally (no flux, kubeconform or
  kubectl here); CI runs the validation on the pull request.

## 2026-11-06 — Zeef phase 0, and CI: app-defined YAML tags in ConfigMaps

To understand this, start by reading `apps/zeef/README.md`, then `infrastructure/pvcs/zeef.yaml` and
the `EmbeddedLoader` in `scripts/validate.py`. The design and runbook are in Gemberkoekje/projects
`Zeef/DESIGN.md`, `Zeef/DEPLOY.md` and `Zeef/NOTES.md`.

- **Zeef phase 0** (PR #115) adds Download Station's replacement in namespace `zeef`: qBittorrent,
  Prowlarr, Sonarr, Radarr, Cleanuparr and a nightly Recyclarr CronJob.
  - The web UIs are LAN/Tailscale only, on MetalLB `192.168.1.234`. qBittorrent's peer port is on
    `192.168.1.235`.
  - The QNAP `Multimedia` share is a static PV with `Retain` and Flux pruning disabled, mounted
    without `fsGroup`.
  - The prerequisites (NFS export, databases, 1Password item `zeef-stack`) must exist before the
    merge.
- **CI: local tags are allowed in ConfigMap contents.** The first run failed on Recyclarr's
  `!env_var` in `apps/zeef/recyclarr.yaml`: PyYAML's safe loader has no constructor for tags it
  doesn't know.
  - Recyclarr resolves `!env_var`, `!secret` and `!file` itself when it reads its config, so the YAML
    is valid. `scripts/validate.py` now parses ConfigMap contents with `EmbeddedLoader`, which reads
    any `!tag` as the plain value it tags.
  - Syntax errors and duplicate keys (also inside tagged mappings) are still errors.
  - The repository's own manifests still go through the strict loader.

## 2026-11-06 — PostgreSQL restart loop: startup probe, slower liveness

To understand this, read the `startupProbe`/`livenessProbe` comments in
`infrastructure/postgresql/postgresql-release.yaml`.

- **What happened.** From about 13:09 CET, PostgreSQL was in a restart loop. Every app on the
  shared database lost it: armabotcs and curatool crash-looped, Grafana errored, and the Zeef apps
  logged connection failures.
  - The QNAP was extremely slow at the time. The end-of-recovery checkpoint wrote 8 MB in 20 s.
    The user had just grown the Multimedia volume from 496 GB to 3.1 TB, which very likely put
    background I/O on the same disks.
  - Each start syncs the data directory over NFS (~30 s), replays the WAL, then runs the
    end-of-recovery checkpoint.
  - The chart's default liveness probe (initialDelay 30 s, 6 × 10 s) killed it during that
    checkpoint four times in a row. Every kill forced the next start into a new recovery.
  - It came back at 13:29:48, when one checkpoint finished just in time.
- **Fix.**
  - `primary.startupProbe` is enabled with 90 × 10 s = 15 minutes, the HelmRelease timeout.
    Liveness and readiness only start once it passes.
  - Liveness now allows 18 × 10 s (3 minutes, with a 10 s timeout) without an answer, instead of
    60 s. A restart doesn't help a database that is stalled on slow storage; it only adds a crash
    recovery.
  - Checked by rendering chart 18.5.14 with the new values (`helm template`).
- **What merging does.** PostgreSQL restarts once, with the preStop fast shutdown, so no crash
  recovery. Every app on it blips for about a minute.

## 2026-11-06 — LAN names: <app>.lan.gemberkoekje.nl for the internal UIs

To understand this, read `infrastructure/lan-proxy/Caddyfile` (the names), then `caddy.yaml`.

Asked: easier names than IP:port for every internal UI, Grafana included.

- **DNS** (the user's zone at the registrar):
  - `*.lan.gemberkoekje.nl` and `lan.gemberkoekje.nl` are A records to **192.168.1.236**.
  - The more specific wildcard wins over `*.gemberkoekje.nl`, which points at the public IP.
  - A private address can't be reached from the internet, so the names work only at home and over
    Tailscale (the subnet router routes `192.168.1.224/28`).
- **The switchboard:**
  - Caddy 2.11.9, 2 replicas, namespace `lan-proxy`, LoadBalancer `192.168.1.236:80`, which the
    router doesn't forward.
  - It routes by host name to each app's ClusterIP Service. Plain HTTP, like the IP:port addresses
    it replaces.
  - The config is a kustomize `configMapGenerator`, so a change rolls the pods.
- **The names:**

  | Name | Goes to |
  |---|---|
  | `lan.gemberkoekje.nl` | Start page with links |
  | `seerr.`, `jellyfin.`, `sonarr.`, `radarr.`, `prowlarr.`, `qbittorrent.`, `cleanuparr.`, `maintainerr.` | The Zeef apps (`maintainerr.` added the same day) |
  | `grafana.` | Grafana; `/` redirects to `/grafana/` |

  Each is `<name>.lan.gemberkoekje.nl`. Unknown names get a 404.
- **Grafana's `domain` is now `grafana.lan.gemberkoekje.nl`,** so alert-email links use the name.
  `http://192.168.1.230/grafana` (grafana-internal on ingress-nginx) keeps working until
  ingress-nginx is removed. Then the name is the only route, and `grafana-internal-ingress.yaml`
  can go.
- **Jellyfin's `JELLYFIN_PublishedServerUrl`** is `http://jellyfin.lan.gemberkoekje.nl`.
- **Tested:** `caddy validate` with the pinned image, and a local run. Start page 200, Grafana
  302 to `/grafana/`, unknown host 404, `/healthz` 200.
- **Live test (2026-11-06, after PR #124):** all nine names answer through 192.168.1.236. Each app
  lands on its login page, Grafana on `/grafana/login`, and the start page gives 200.
- **Gotcha: the old wildcard answer stays cached.** `*.gemberkoekje.nl` (the public IP) had a
  24-hour TTL. Resolvers that looked a `.lan` name up before the new records existed keep the old
  answer until it expires; the router (192.168.1.1) and Google (8.8.8.8) had the new one at once.
  - On 2026-11-06, Cloudflare (1.1.1.1) still served the public IP, and that PC uses 1.1.1.1 first.
  - Cloudflare's cache can be purged per name at https://one.one.one.one/purge-cache/.
  - A device's own cache needs `ipconfig /flushdns`, or airplane mode on a phone.
- **Gotcha to watch:** some home routers block public DNS answers that contain private addresses
  ("DNS rebind protection"). If the names fail at home but work over Tailscale on mobile data,
  allow `lan.gemberkoekje.nl` in the router's rebind exception list.

## 2026-11-06 — LAN names: port 443 answers, so browsers fall back to http

The `.lan` names timed out in the user's Chrome/Edge while they worked in a plain http client.
"HTTPS Upgrades" make those browsers try https first for any http:// address, and port 443 on
192.168.1.236 gave no answer at all (the Service only had port 80), so the attempt hung.

- Caddy now also listens on 8443 (Service port 443) with a certificate from its own internal CA
  (`tls internal`, `skip_install_trust`). It only redirects to the same address on http
  (`redir http://{host}{uri}`). An untrusted certificate makes the browser fall back to http at
  once. Someone who types `https://` gets a warning, then the redirect.
- `auto_https disable_redirects` instead of `off`: certificates for the https block, and no
  http→https redirects.
- Real certificates need DNS-01, and the domain's DNS (Vimexx, `ns.zxcs.*`) has no API that
  lego/libdns/cert-manager support. Moving DNS to Cloudflare was considered and dropped: Vimexx has
  DNSSEC on and no self-service way to turn it off. If the lock icon is ever wanted, the
  low-hassle route is cert-manager's acme-dns solver plus one CNAME `_acme-challenge.lan` at
  Vimexx (DNSSEC can stay on).
- Tested locally with the pinned image as UID 1000:
  - http: start page 200, Grafana 302, `/healthz` 200;
  - https: 302 to `http://<same host><same path>`, and a strict TLS client gets "untrusted root".

## 2026-11-06 — LAN names on https with a Let's Encrypt certificate

To understand this, read `configuration/certissuer-lan.yaml`, then
`infrastructure/lan-proxy/{certificate,restart}.yaml` and the Caddyfile.

- **Why.** The http fallback (PR #126) wasn't enough. The apex `gemberkoekje.nl` (`/plotboek`,
  `/grafana`, `/fileserver` through Traefik) sends `Strict-Transport-Security: max-age=15724800;
  includeSubDomains` (`configuration/traefik-hsts.yaml`, inherited from ingress-nginx's default).
  Chrome stores that for the whole domain and then refuses plain http, with no click-through, for
  every subdomain, `*.lan` included.
- **The certificate.** One Let's Encrypt certificate for `lan.gemberkoekje.nl` and
  `*.lan.gemberkoekje.nl`.
  - DNS-01 through cert-manager's built-in acme-dns solver: Vimexx, the DNS host, has no API that
    lego/libdns/cert-manager support.
  - At Vimexx, `_acme-challenge.lan.gemberkoekje.nl` is a CNAME to
    `1ee25716-1338-4406-8711-63284c80bb70.auth.acme-dns.io`.
  - The account is in 1Password `acme-dns-lan` (field `acmedns.json`, synced into the
    `cert-manager` namespace).
  - DNSSEC stays on.
  - The first issue (PR #127) took about 2.5 minutes, valid until 2027-02-04; renewal is due
    2027-01-05.
- **Caddy:**
  - All names are on https with that certificate, and http redirects to https (308).
  - The secret is a directory mount, so renewals update the files.
  - Caddy doesn't reload certificate files, so CronJob `caddy-restart` (Mondays 04:15) does a
    rolling restart. Its ServiceAccount may only get/patch the `caddy` Deployment.
- **Links that moved to https:** the start page, Grafana's `root_url`
  (`https://grafana.lan.gemberkoekje.nl/grafana/`) and Jellyfin's published URL.
- **Tested locally** with a stand-in self-signed certificate: http → https 308 with path and query
  kept, start page 200 with https links, Grafana → `/grafana/`, unknown `.lan` name 404,
  `/healthz` 200. Server-side strict dry-runs and `flux build` pass.
- **Dependency:** the public acme-dns service at auth.acme-dns.io. If it ever disappears,
  renewals fail, and the certificate shows "not Ready" a month before it expires. Then self-host
  acme-dns, or move the challenge CNAME to another provider.

## 2026-11-06 — Zeef: Bazarr for English subtitles

To understand this, read `apps/zeef/bazarr.yaml`, then the Bazarr rows in `apps/zeef/README.md`.

Asked: "make sure non-English series get English subtitles, even downloaded separately". Anime
releases had arrived without English subtitles: ToonsHub Amazon rips with no subtitle tracks,
RawsPlease raws, and French-only (VOSTFR, Tsundere-Raws) releases.

- **Bazarr** (`lscr.io/linuxserver/bazarr:v1.6.2-ls371`, the newest stable tag on 2026-11-06):
  - It reads the library through Sonarr and Radarr and fetches missing English subtitles as
    `.en.srt` next to the video.
  - It mounts the library at `/data`, the same path as Sonarr and Radarr, so no path mapping is
    needed. It runs as PUID 1000 / PGID 100 with UMASK 002, and has no `fsGroup`, like the others.
- **Database:** the shared PostgreSQL, database `bazarr`, via `POSTGRES_ENABLED` / `POSTGRES_*`
  (Bazarr's wiki: these take precedence over `config.yaml`). Bazarr creates its tables but not the
  database, so README step 2 must run before the merge. Password in `zeef-stack` field
  `BAZARR__POSTGRES__PASSWORD`.
- **`JELLYFIN__APIKEY` (optional)** is passed in for a post-processing command. It tells Jellyfin
  about a new subtitle at once; otherwise Jellyfin only sees it at its 12-hourly scan.
- **Reachable at** `192.168.1.234:6767` and `https://bazarr.lan.gemberkoekje.nl`, with a link on
  the start page.
- **Setup after the deploy** is in Gemberkoekje/projects `Zeef/DEPLOY.md`: login, Sonarr/Radarr,
  the English language profile, providers, and the post-processing command.

## 2026-11-07 — Zeef: a TRaSH anime profile in Recyclarr

To understand this, read the `sonarr:` section of `apps/zeef/recyclarr.yaml`.

Asked: fix the cause instead of searching by hand. 80 missing anime episodes were in no download
queue. Read-only release searches showed why:
- **Clannad and Strawberry Marshmallow** (2005–2007) exist only as Blu-ray or DVD releases: 0 of
  300+ releases acceptable.
  - The series profile WEB-1080p allows only WEBDL/WEBRip-1080p.
  - The series size table wants 50.4 MB/min for Bluray-1080p, so an 11 GB HEVC season is "too
    small".
  - Golden Rule HD scores x265 at -10000.
- **Dr. STONE:** SubsPlease names no source, so Sonarr parses its releases as HDTV-1080p, which
  WEB-1080p doesn't allow either.

The fix:
- **Profile `[Anime] Remux-1080p`** (TRaSH, trash_id 20e0fc959f1f1704bed501f23bdae76f).
  - It allows Blu-ray, WEB/HDTV, 720p/480p and DVD, and ranks the anime BD/Web group tiers.
  - Raws, LQ groups, VOSTFR, dub-only and AV1 score -10000.
  - Changed from the guide: `min_format_score: 0` instead of 100, so untiered fansub groups are
    allowed (Bazarr adds English subtitles where needed), and upgrades are off, as with Cleanuparr's
    proactive upgrade searches.
- **The size table stays `series`.** Recyclarr's per-quality `qualities:` overrides set Bluray-720p,
  Bluray-1080p and Bluray-1080p Remux to the anime minimum of 5 MB/min. WEB-1080p allows none of
  these, so live-action series are unaffected.
- **`assign_scores_to: WEB-1080p` on every explicitly added CF group.** Without it Recyclarr scores
  a group into every guide-backed profile, and Golden Rule HD's x265 (HD) -10000 would land in the
  anime profile.
- **Checked:** `recyclarr sync sonarr --preview` (8.8.1, run locally against the live Sonarr). It
  creates the anime profile and 37 custom formats, changes the three size minimums, and leaves
  WEB-1080p unchanged (41 CFs unchanged).
- **After the merge:**
  - run the Recyclarr job once;
  - move the anime-type series to the new profile, and set Seerr's anime profile to it, so new anime
    requests use it;
  - Cleanuparr's Seeker: "Proactive search" on, with "Use cutoff" and "Use custom format score" off.
    That searches only for missing items, one at a time, at most once a week per item. Those
    are the automatic retries that were missing.

## 2026-11-09 — Zeef: audiobooks with Audiobookshelf, AudioBookRequest and Chaptarr

To understand this, read `apps/zeef/chaptarr.yaml`, `apps/zeef/audiobookrequest.yaml` and
`apps/zeef/audiobookshelf.yaml`, then the audiobook rows in `apps/zeef/README.md`.

Asked: a stack like Sonarr, Seerr and Jellyfin for audiobooks, on the existing storage. Then: a
malware check for the audiobook downloads, like the one films and series get.

- **The chain.** AudioBookRequest (requests, like Seerr) → Chaptarr (search, grab, import, like
  Sonarr) → qBittorrent → `/data/Audiobooks` → Audiobookshelf (playback, like Jellyfin).
  - Prowlarr syncs its indexers into Chaptarr. Prowlarr has no Chaptarr app type, so Chaptarr is
    added as a "Readarr" app, the way AudioBookRequest's own test setup does it.
  - Cleanuparr checks Chaptarr's queue with the Malware Blocker and Queue Cleaner, as it does for
    Sonarr. Chaptarr support is new in Cleanuparr 2.11.0 (2026-11-08), hence the bump from 2.10.12.
    The other changes in 2.11.0 are Seeker features and fixes for other download clients.
  - **Chaptarr gets its own Malware Blocker list.** The shared blacklist that Sonarr and Radarr use
    (`cleanuparr.pages.dev/static/blacklist`, 850 patterns) is built for video. It blocks `*.mp3`,
    `*.m4a`, `*.flac`, `*.jpg`, `*.png`, `*.cue`, `*.nfo` and `*.txt`, so it would throw away most
    audiobook releases. Instead, `cleanuparr.yaml` ships a whitelist as ConfigMap
    `cleanuparr-blocklists`, mounted at `/blocklists/audiobooks.txt`: audio, cover, cue and
    companion-file extensions. Any other file (`.exe`, `.lnk`, `.scr`, `.msi`, archives, scripts)
    is skipped, and a release with nothing on the list is removed and searched again.
- **Why Chaptarr.**
  - Readarr is retired: its repo is archived and its metadata servers are gone.
  - The first design had no import step: AudioBookRequest grabbed through Prowlarr straight into
    the library folder. That left audiobooks outside Cleanuparr, which only reads the queues of
    the *arr apps (checked in its source). qBittorrent has no virus-scanner integration of its own.
  - Chaptarr is beta. Its README reports no data loss in the last 6 months across 11,000 users.
- **Chaptarr** (`chaptarr/chaptarr:0.9.965`, the newest release and identical to `latest` on
  2026-11-09):
  - Three databases in the shared PostgreSQL (`chaptarr-main`, `-log`, `-cache`), through
    `CHAPTARR__POSTGRES__*`. Chaptarr doesn't create them, so README step 2 must run first.
  - `/config` on local-path (`chaptarr-config`, Flux pruning disabled). Even with PostgreSQL,
    Chaptarr keeps a SQLite cache in `/config/staging.db` (WAL mode), which must not be on NFS.
  - Runs like the Servarr images: it starts as root, sets the owner of `/config` and drops to
    PUID 1000 / PGID 100 (UMASK 002). It mounts the library at `/data`, like Sonarr, so imports
    are hardlinks with no path mapping.
  - Its defaults leave hardlinked files alone: "Tag Audio Files with Metadata" is off, and "Use
    Hardlinks instead of Copy" is on. Ebooks are not used. (If they ever are: "Write Book Tags"
    defaults to new files, which would also change the copy that is seeding.)
- **AudioBookRequest** (`markbeep/audiobookrequest:1.11.0`): download backend Chaptarr, set in its
  UI. Database `audiobookrequest` in PostgreSQL. No volume; `/config` is an emptyDir, because the
  migration step creates that directory even with PostgreSQL. Runs as 1000:1000.
- **Audiobookshelf** (`ghcr.io/advplyr/audiobookshelf:2.37.2`):
  - SQLite on local-path (`audiobookshelf-config`); `/metadata` (covers, logs, its own backups) on
    qnap-nfs. Runs as 1000:100 on port 13378. The library is mounted read-only at `/media`.
  - **The watcher must stay on** ("Automatically watch libraries for changes", the default).
    Chaptarr reports imports through Audiobookshelf's watcher API. With the watcher off,
    Audiobookshelf answers 200, logs "Invalid library id from watcher" and adds nothing.
    Tested both ways.
- **Reachable at** `.234:13378` / `audiobookshelf.lan…`, `.234:8000` / `audiobookrequest.lan…`,
  `.234:8789` / `chaptarr.lan…`, with links on the start page.
- **Tested locally (Docker, 2026-11-08/09)**, with the pinned images, the manifests' users and
  ports, and one shared `/data` directory, on `postgres:17-alpine` with the databases made exactly
  as in README step 2:
  - Chaptarr: migrations on all three databases; `/ping` 200 after 8 s. `system/status` reports
    postgreSQL 17, and the API key comes from the env var. Root folder `/data/Audiobooks`
    accessible. A test file written as 1000:100 got mode 664, and a hardlink from
    `@Downloads/complete` worked.
  - Chaptarr → qBittorrent (`5.3.0_v2.1.2-ls486`): the download client test passed, with category
    `chaptarr`.
  - Prowlarr (`2.7.0.5723-ls167`) → Chaptarr as a Readarr app: the test passed. A stand-in
    Torznab indexer synced into Chaptarr as "(Prowlarr)", with categories 3030, 7000 and 7020.
  - Chaptarr → Audiobookshelf: the connection test passed. Audiobookshelf as 1000:100 with a
    read-only library scanned a test book; the watcher API added a book with the watcher on, and
    ignored it with the watcher off.
  - AudioBookRequest → Chaptarr: "connected". AudioBookRequest → Audiobookshelf: library listed,
    scan started.
  - Cleanuparr: 2.10.12 then 2.11.0 on the same PostgreSQL database, healthy after the upgrade.
    "Connection to Chaptarr instance successful"; a wrong key fails with 401. With the list
    mounted at `/blocklists`, Malware Blocker → Chaptarr (Whitelist, `/blocklists/audiobooks.txt`)
    saved, and the job logged "Successfully loaded 1 blocklists". Cleanuparr's matching rule,
    replayed on sample names, keeps `Part 01.mp3`, `Book.m4b`, `cover.jpg` and `Book.pdf`, and
    skips `Book.mp3.exe`, `Book.m4b.lnk`, `setup.scr`, `Book.zip` and `run.bat`.
  - Caddy 2.11.9 `validate`; `scripts/validate.py` and `scripts/check_images.py`.
- **Not tested:** a real request from end to end. The sandbox can't reach Chaptarr's metadata
  server (`api2.chaptarr.com`), so no book could be looked up, grabbed or imported, and the
  Malware Blocker never saw a real Chaptarr download. The cluster itself (local-path and NFS
  ownership) and the phone app weren't tested either.
- **After the merge:** Gemberkoekje/projects `Zeef/DEPLOY.md`, part D.

## 2026-11-09 — Chaptarr on SQLite, after a PostgreSQL outage

To understand this, read the header of `apps/zeef/chaptarr.yaml` and the `chaptarr-config` claim in
`infrastructure/pvcs/zeef.yaml`.

- **What failed.** After #143 merged, Chaptarr stopped on its first start with
  `XX000: could not compute MD5 hash: unsupported`, then "Non-recoverable failure, waiting for user
  intervention". The pod stays Running 0/1 until its 20-minute startup probe restarts it, then fails
  again. One of its PostgreSQL migrations names CHECK constraints with
  `substr(md5(schema || '.' || table || '.' || column), 1, 16)`.
- **Why.** The Bitnami chart runs the shared PostgreSQL in FIPS mode (`global.defaultFips:
  restricted`, so `OPENSSL_FIPS=yes`). OpenSSL's FIPS provider has no MD5, so SQL `md5()` fails. No
  other app on the server calls it. #143's local test passed because it ran on
  `postgres:17-alpine`, which has no FIPS mode.
- **The first fix took every database app down (#144, reverted in #145).** `primary.fips.openssl:
  "off"` renders `OPENSSL_FIPS=no`, and with that this image refused every connection with
  `FATAL: could not generate random cancel key`. From 08:18 to 08:26Z, Sonarr, Radarr, Prowlarr,
  AudioBookRequest, SpaceTraders, Curatool and ArmaBot had no database; ArmaBot and Curatool went
  into a crash loop and came back by themselves at 08:30Z. Sonarr's RSS sync has a gap for that
  window.
  - **Leave `fips` alone on the shared PostgreSQL.** `relaxed` renders `OPENSSL_FIPS=no` as well.
  - Try image-level settings in a throwaway pod before changing the shared database.
- **Fix: Chaptarr keeps its databases in SQLite**, in `/config` on local-path (`chaptarr.db`,
  `logs.db`, `cache.db`, `staging.db`), and its manifest no longer mentions PostgreSQL (no
  `CHAPTARR__POSTGRES__*`, no wait-for-postgres init container). Its migrations on SQLite contain
  no `md5()`.
  - **Tested** in a throwaway Job in `zeef` (the pinned image, the same user and env, an emptyDir
    `/config`): `/ping` 200 about 10 s after start; `system/status` reports `databaseType`
    `sqLite` 3.50.4; no errors or warnings in the log besides ASP.NET's two start-up notes.
  - **Cost:** the shared PostgreSQL's nightly backup no longer covers Chaptarr. Losing the
    local-path volume (a dead node disk) loses Chaptarr's settings and its list of books; the
    audiobook files stay on the QNAP and can be imported again. Audiobookshelf has the same trade.
- **After the merge:**
  - The Deployment rolls; the new pod creates its SQLite files in `/config` on first start.
  - The `chaptarr` role and its three databases on the shared PostgreSQL are unused. In DBeaver:
    `DROP DATABASE "chaptarr-main"; DROP DATABASE "chaptarr-log"; DROP DATABASE "chaptarr-cache";
    DROP ROLE chaptarr;`
  - The `CHAPTARR__POSTGRES__PASSWORD` field in the 1Password item `zeef-stack` can go.
  - Then Gemberkoekje/projects `Zeef/DEPLOY.md`, part D3 onwards (its D1 still lists the Chaptarr
    databases, to be updated there).

## 2026-11-09 — Maintainerr behind a login

To understand this, read the maintainerr block in `infrastructure/lan-proxy/Caddyfile`, then
`infrastructure/lan-proxy/maintainerr-login.yaml`.

- **What was open.** Maintainerr 3.32 has no login at all. Asked from another pod without
  credentials, `/api/rules` and `/api/settings` answered 200, and the settings carry the filled
  `jellyfin_api_key` and `seerr_api_key`: admin access to Jellyfin and Seerr. Anyone on the home
  network or the tailnet could read those keys, or change the rules so that the library is deleted.
  Every other Zeef UI refuses without a login (Sonarr, Radarr, Prowlarr, qBittorrent, Cleanuparr,
  Bazarr with form login, Jellyfin, Seerr, Audiobookshelf, AudioBookRequest, Chaptarr).
- **Fix.**
  - Caddy asks for a user name and password on `maintainerr.lan.gemberkoekje.nl` (`basic_auth`).
    The user name and a bcrypt hash of the password come from the 1Password item `lan-proxy` as
    environment variables. The repository is public, so even the hash stays out of Git.
  - Maintainerr's Service is now ClusterIP, so `192.168.1.234:6246` is closed and Caddy is the only
    way in. Nothing else calls Maintainerr; it only calls Jellyfin, Sonarr, Radarr and Seerr.
  - Caddy reads `{$MAINTAINERR_USER}` and `{$MAINTAINERR_PASSWORD_HASH}` once, when it starts.
    After changing the item, restart Caddy (`kubectl -n lan-proxy rollout restart deploy/caddy`).
- **Tested** before the PR: `caddy validate` of the new Caddyfile in a running Caddy pod
  (caddy 2.11.9) with a throwaway user and hash; a second Caddy in that pod on a spare port with the
  same block answered 401 without credentials, 401 with a wrong password and 200 with Maintainerr's
  page with the right one; `kubectl apply --server-side --dry-run=server` accepted the Service
  change from LoadBalancer to ClusterIP.
- **Before the merge:** create the item, or the new Caddy pods wait in
  `CreateContainerConfigError`. The old pods keep serving, so the names stay up, but a kured reboot
  could then take them away.
  - Hash: `kubectl -n lan-proxy exec -it deploy/caddy -- caddy hash-password` (asks for the
    password twice, prints the hash).
  - 1Password, vault Gembercluster: item **`lan-proxy`**, with the fields `MAINTAINERR_USER` and
    `MAINTAINERR_PASSWORD_HASH`.
- **After the merge:** the browser asks for the login once on `maintainerr.lan.gemberkoekje.nl`.
  Projects `Zeef/DEPLOY.md` still mentions Maintainerr's port 6246, to be updated there.

## 2026-11-11 — qBittorrent back to 5.2.4 for MyAnonamouse

To understand this, read the image line in `apps/zeef/qbittorrent.yaml`, then this entry.

- **Why.** MyAnonamouse does not allow qBittorrent 5.3.0 yet. The image goes from
  `5.3.0_v2.1.2-ls486` to `5.2.4_v2.0.15-ls481`, the newest 5.2 build, which also takes libtorrent
  from 2.1.2 back to 2.0.15. 5.2.4 (2026-09-28) ends the 5.2 line: its branch has nothing after the
  tag, so no more fixes will come, and Zeef should move up once MAM allows 5.3.x.
- **What 5.2.4 lacks.** Nothing Zeef relies on. 5.3.0 added conveniences: share limits that must
  all be met before they act (5.2.4 acts on whichever limit comes first), downloading finished
  files and free disk space in the WebUI, IP range bans, filtering by infohash, a .torrent backup
  folder, and libtorrent 2.1's pread disk I/O. Its security fixes do not reach this setup. The
  X-Forwarded-For login bypass (#24889) needs reverse-proxy support switched on in qBittorrent,
  behind a proxy that passes a client's own X-Forwarded-For along; Caddy replaces that header (no
  `trusted_proxies` in the Caddyfile). The rest is CSRF hardening and mail and dynamic-DNS fixes.
- **Checked in the source** (qBittorrent release-5.2.4 against release-5.3.0, libtorrent v2.0.15
  against v2.1.2):
  - The torrents load. libtorrent 2.1 writes resume files with `file-version` 2, and 2.0.15 reads
    versions 1 and 2. 5.3.0 still writes every `qBt-*` key that 5.2.4 reads and only adds
    `qBt-shareLimitsMode`; `categories.json` only gains `share_limits_mode`.
  - The config loads. 5.3.0 left `Meta\MigrationVersion` at 12; 5.2.4 knows up to 8, so it runs no
    migration and writes 8 back.
  - **The WebUI settings do not carry over.** 5.3.0 moved them from `WebUI\*` under `[Preferences]`
    to their own `[WebUI]` section (its migration 11), and 5.2.4 reads only the old place. On 5.2.4
    the login is `admin` with a temporary password printed in the pod log, and the WebUI tab
    (subnet whitelist, reverse proxy, API key, ban settings) is back to defaults. The `[WebUI]`
    section stays in the file, unused.
  - Disk I/O. "Default" is pread in libtorrent 2.1 but memory-mapped files in 2.0.15, the mode
    known for high memory use and trouble on network storage. The downloads are on the QNAP NFS
    share, and the pod has a 1 GiB memory limit.
- **After the merge** (the new pod starts on 5.2.4):
  1. `kubectl -n zeef logs deploy/qbittorrent | grep -i "temporary password"`, then sign in on
     `qbittorrent.lan.gemberkoekje.nl` as `admin` with that password.
  2. Options → WebUI: set the user name and password the apps were given (the password is
     `QBITTORRENT__PASSWORD` in the 1Password item `zeef-stack`), and whatever else was changed on
     that tab.
  3. Options → Advanced → Disk IO type: "Simple pread/pwrite" (libtorrent's mmap backend made to
     always use pread/pwrite, the closest to what 2.1 did). Save.
  4. `kubectl -n zeef rollout restart deploy/qbittorrent`. It applies the disk I/O type and lifts
     the bans: after 5 failed logins qBittorrent bans an address for an hour, and Sonarr, Radarr,
     Chaptarr and Cleanuparr kept trying the old login until step 2.
  5. MAM's tracker shows "Working" on its torrents, and the apps' download client tests pass.
- **Moving back to 5.3.x:** check MAM's client list first. 5.3.x then runs its migrations 9 to 12
  again and moves the WebUI settings from step 2 into `[WebUI]`, over the stale ones, so nothing
  needs redoing. Set Disk IO type back to "Default" (pread with libtorrent 2.1) and restart.

## 2026-11-11 (evening) — After the downgrade: API keys, MAM in Chaptarr, seeding

To understand this, read the entry above, then projects `Zeef/DEPLOY.md` B3, B7 and D3 to D5,
updated the same evening.

- **The apps log in with qBittorrent's API key, not the password.** Sonarr, Radarr, Chaptarr
  (Settings → Download Clients → qBittorrent) and Cleanuparr (Download Clients) send it as
  `Authorization: Bearer`. Step 2 above was incomplete: 5.2.4 couldn't see 5.3.0's key either (it
  sat in the `[WebUI]` section), so a new key was made and put into all four.
  - API-key requests are never banned. 5.2.4 bans an address only after 5 failed
    username/password logins (an hour, in memory, gone after a restart). A missing or wrong key
    gets a plain 403 with the body `Forbidden`.
  - Chaptarr's qBittorrent client refuses a user name or password next to an API key.
- **Restarting qBittorrent.** Flux undoes `kubectl rollout restart`: about 18 seconds later it
  removes the `restartedAt` annotation, so the pod restarts a second time (harmless with
  Recreate; step 4 above did exactly that). For a single restart:
  `kubectl -n zeef scale deploy/qbittorrent --replicas=0`, wait until the pod is gone, then
  `--replicas=1`.
- **Seeding limits.** Global: ratio 2.0 (was 1.0) or 7 days, then Stop. Category `chaptarr`:
  `"ratio_limit": -1` in `/config/qBittorrent/categories.json` (the old file is
  `categories.json.bak-2026-11-11`), because MAM wants 72 hours of seeding per torrent and a ratio
  stop can come sooner.
  - qBittorrent takes the torrent's own limit, then its category's (and the parents'), then the
    global one. Chaptarr leaves the ratio at "default" (-2), so the category's applies.
  - 5.2.4's WebUI and API can't edit a category's share limits (5.3.x's can), hence the file.
    qBittorrent writes it only when a category is added, changed or removed, so an edit made while
    it runs survives a restart.
- **MAM goes through Chaptarr's own indexer, not Prowlarr's.** Chaptarr 0.9.965 has a native
  MyAnonaMouse indexer. It rejects VIP-only torrents unless the account is VIP, pauses MAM grabs
  before the limit on unsatisfied torrents ("Protect Unsatisfied Slots", reserve 5), and sends its
  Seed Time (default 72 hours, minimum 72) to qBittorrent as the torrent's seeding limit.
  - Through Prowlarr, Chaptarr tried two VIP-only releases. MAM answered 406, "Download blocked:
    VIP torrent and you are not VIP or higher", and Prowlarr then disabled the indexer for a few
    minutes, so the next grab got a 429.
  - Chaptarr ranks releases by title match, native category, format, profile preference,
    protocol, indexer priority, size and then seeders. With every indexer on priority 25, *The Way
    of Kings* came from Knaben (public); MAM on priority 10 wins otherwise equal releases.
- **Queued torrents earn no seeding time on MAM**, since they don't announce. Chaptarr's
  qBittorrent client has Initial State "Force Start", and qBittorrent 5.2.4 skips share limits for
  forced torrents (`processTorrentShareLimits` returns early): they seed until stopped by hand, and
  Chaptarr never removes them. Indexers can be pinned to a download client, so a second client,
  "qbittorrent MAM" (category `chaptarr mam`, Force Start), takes the MAM indexer's grabs (DEPLOY
  D3). A torrent added to qBittorrent by hand gets no Force Start; force-start it there.
- **Cleanuparr 2.11.0 and private torrents.** The Malware Blocker has Ignore Private (on), queue
  rules have a Privacy Type (Public, Private or Both), and Failed Import has Ignore Private. A
  skipped file would leave a MAM torrent seeding only in part. Cleanuparr did skip a file in *The
  Way of Kings*, a 4 KB checksum file named `.sv`, but that torrent is public (private flag 0).
- **Chaptarr doesn't search missing books on a schedule.** 0.9.965's tasks are RSS sync, download
  monitoring, refreshes, the MAM account status, Hardcover sync, housekeeping and backups. RSS only
  sees new uploads, so after adding an indexer: Wanted → Missing → Search All.
- **Checked that evening:**
  - *The Way of Kings* (Knaben, 38 MP3s, 1.9 GB) was downloading in category `chaptarr`, with the
    category's no-ratio limit.
  - *Project Hail Mary* is in `/data/Audiobooks/Andy Weir/Project Hail Mary - Ray Porter/` as a
    hardlink (2 links). Its torrent (public) stopped after 29 minutes of seeding, and its data
    still sits under `@Downloads/incomplete`. qBittorrent's log no longer reaches back far enough
    to say why.
- **Set up the same evening:** the client "qbittorrent MAM" (category `chaptarr mam`, Initial
  State Force Start) and the MyAnonaMouse indexer (priority 10, pinned to that client, Seed Time
  256 hours, Protect Unsatisfied Slots on; MAM reported 1 of 20 unsatisfied). *Elantris*, added to
  qBittorrent by hand in that category, was imported by Chaptarr as a hardlink.
- **Still open:** projects `Zeef/DEPLOY.md` D1 and D9 still describe Chaptarr on PostgreSQL (from
  2026-11-09).

## 2026-11-11 (night) — Tailscale subnet router: room for video streams

To understand this, read the `resources` block and its comment in
`infrastructure/tailscale/subnet-router.yaml`, then this entry.

- **Symptom.** Jellyfin "hiccups": playback on the phone (Findroid) and in the browser stopped and
  restarted. Jellyfin itself was fine. In 5 days it had no restarts, was never unready and peaked at
  0.5 CPU and 1.2 GiB (limit 2 GiB), with at most 1.2% CPU throttling. NFS had no retransmissions
  on any node.
- **Cause: the subnet router ran out of memory.** Every Findroid and Jellyfin Web session of the
  past 4 days went through it, with the phone on the home Wi-Fi and Tailscale on. Its direct
  endpoint was 192.168.1.120, so it was on the LAN. Kodi on the PC connects directly: the router
  relayed nothing during its sessions.
  - One stream is 3-9 Mbit/s and costs the router 100-200 MiB (userspace networking ends each
    connection in the pod and buffers both sides). With two streams at 22:20 it reached 255 MiB; at
    23:40 it hit 256 MiB and was OOMKilled at 23:40:19. The new container went straight back to
    255 MiB.
  - At the limit, the kernel kept evicting tailscaled's code and reading it back: 1,500-2,700 major
    page faults/s, 140-300 MB/s of reads from node-02's disk, and node-02 iowait at 29-51%. Jellyfin's
    config (local-path) sits on that disk, so those minutes were slow for every client.
  - The Jellyfin log matches: Findroid playback stopped and restarted at 23:34:57, at 23:42:41 (after
    the OOM kill) and at 23:43:29.
- **Fix.** The memory limit goes from 256Mi to 1Gi, the request from 64Mi to 128Mi, and
  `GOMEMLIMIT=768MiB` makes Go collect garbage before the limit. Go doesn't read the cgroup limit,
  and by default it lets the heap reach about twice the live data.
- **Not chosen: kernel networking** (`TS_USERSPACE=false`). The kernel would route the packets
  instead of the pod proxying each connection, which uses far less memory. But it needs root,
  `NET_ADMIN`, `/dev/net/tun` and `net.ipv4.ip_forward` (not a safe sysctl), exactly the privileges
  this pod avoids. Revisit if 1 GiB isn't enough.
- **Devices at home use the router too** when Tailscale is on. The routes (/29 and /28) are
  narrower than the home /24, so they win there as well as on foreign networks. With enough memory
  that costs nothing. Turning Tailscale off at home gives the direct path.
- **To check after the merge,** while something is streaming over Tailscale:
  `container_memory_working_set_bytes{namespace="tailscale"}` stays well under 1 GiB,
  `rate(container_fs_reads_bytes_total{namespace="tailscale"}[5m])` stays near 0, and
  `kubectl -n tailscale get pod` shows no new restarts.
- **Seen in passing** (not Jellyfin): spacetraders-api restarted 119 times in the past week (Error,
  one OOMKilled), but not since the 19:00 deploy. armabotcs and curatool both exited with code 139
  (segfault) at 08:25 UTC on 2026-11-09, on different nodes. The eno1 counters show receive drops
  only, no errors. The metallb-speaker restarts line up with kured reboots.

## 2026-11-12 — graphify out, MAP.md in, vortexplotboek's old files archived

To understand this, read [MAP.md](MAP.md), then [CLAUDE.md](CLAUDE.md).

- **Why.** The graphify knowledge graph went stale with every manifest change. In this YAML repo
  all its nodes came from semantic extraction, which only a full re-extract refreshed. A short map,
  kept up to date in the same commit as each change, replaces it.
- **Removed:**
  - `graphify-out/` (graph, cache and Obsidian vault: 378 generated files).
  - `.claude/settings.json`, whose only content was two `graphify hook-guard` hooks (on Bash/Grep
    and Read/Glob).
  - The graphify section of `CLAUDE.md`.
  - The `graphify-out/` exclusions in `scripts/validate.py`.
- **Added:**
  - `MAP.md`: the folders in Flux's order, the IP addresses, the three ways in (internet, LAN
    names, Tailscale), the shared services, the apps and their dependencies, the infrastructure and
    the checks.
  - `CLAUDE.md` now points at MAP.md and NOTES.md and says when MAP.md must change.
- **Checked while writing the map:** every app's `ConnectionStrings__*` host is
  `postgresql.flux-system.svc.cluster.local` (11 apps; only the host and database name were read
  from the live Secrets).
- **vortexplotboek's old app files are archived; its redirect stays.** The app has run on the-vortex
  cluster since 2026-10-23. Commit 0910ef7 (2026-11-02) removed everything here except the redirect.
  - `archive/vortexplotboek/` now holds those removed files, in the repository's own layout (see
    `archive/README.md`): the Deployment at `replicas: 0`, the sync CronJob, the 1Password item
    references and the `kustomization.yaml`. It also holds the Ingress from before the redirect.
  - Unchanged and still live: the Ingress that sends `vortexplotboek.gemberkoekje.nl` and
    `gemberkoekje.nl/vortexplotboek` to `https://plotboek.the-vortex.nl/vortexplotboek`, the
    pod-less Service it names as its backend, and the Namespace.
  - `scripts/check_images.py` skips `archive/`, since those images aren't deployed. A missing image
    (the old one on GitLab) would otherwise hold a pull request for 20 minutes and then fail it.
    `scripts/validate.py` doesn't treat archived files as manifests.
- **The Traefik header comment is fixed.** It still said the router sent public traffic to
  ingress-nginx on .230. The router has pointed at Traefik (.231) since 2026-09-26.

## 2026-11-12 — Traefik phase 4, step 1: keep the IngressClass

To understand this, read phase 4 and the last progress-log entry in
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md), then
`infrastructure/traefik/ingressclass.yaml`.

- **Why.** ingress-nginx gets no security fixes and has served nothing since the cutover, so it can
  go. Uninstalling it would make Helm delete IngressClass `nginx-public`, which every Ingress names
  and which Traefik's Ingress NGINX provider serves. Step 1 makes the class survive the uninstall.
- **Change:**
  - The keep annotation in `infrastructure/nginx/nginx-release.yaml`.
  - The IngressClass in `infrastructure/traefik/ingressclass.yaml`, listed in its
    `kustomization.yaml`.
  - A line in MAP.md saying where the class is defined.
- **Checked:**
  - Chart 4.15.1 renders the annotation, and nothing else in the render changes.
  - A server-side dry run as kustomize-controller accepted the IngressClass.
  - `flux build` of `infrastructure` passes.
  - The checks for removal (certificates, traffic, Grafana) are in the plan's log.
- **The next PR (step 2) waits** until the live IngressClass shows the keep annotation.

## 2026-11-12 — Traefik phase 4, steps 2–4: ingress-nginx removed

To understand this, read the last progress-log entry in
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md), then
`infrastructure/traefik/traefik-release.yaml` and `infrastructure/traefik/ingressclass.yaml`.

- **Step 1 was live first.** Helm release v16 is `deployed` and stores the IngressClass with
  `helm.sh/resource-policy: keep`. The live object has the annotation and Flux's labels.
- **Removed:** `infrastructure/nginx/` (the HelmRelease: the controller, its LoadBalancer on .230
  and its admission webhook) and `repos/nginx-repo.yaml`.
- **Traefik's `publishService` is on.** The Ingresses' status shows .231 instead of ingress-nginx's
  stale .230. In the chart render this adds one argument,
  `--providers.kubernetesingressnginx.publishservice=traefik/traefik`; the ClusterRole already
  allows updating `ingresses/status`.
- **.230 is free.** Grafana by IP is now `http://192.168.1.231/grafana`; the main address stays
  `https://grafana.lan.gemberkoekje.nl`.
- **Text updated** wherever it still pointed at .230 or ingress-nginx: MAP.md, the plan, and the
  comments in the Traefik release, the IngressClass, the Grafana release, the HSTS middleware, the
  spacetraders Ingress and README, and the print-manager-test Service.
- **Checked:**
  - The Traefik render differs only by the `publishService` argument.
  - A server-side dry run of the HelmRelease was accepted.
  - `kubectl kustomize` builds infrastructure, repos, configuration, ingress and apps, and
    `flux build` builds infrastructure and repos with no nginx objects left.
- **Left behind by the uninstall:** `kube-system/nginx-ingress-public-ingress-nginx-admission`, the
  webhook's certificate secret. A hook job created it, so Helm doesn't track it. Three more such
  secrets survive from ingress-nginx releases removed over a year ago
  (`nginx-ingress-ingress-nginx-admission`, `nginx-ingress-internal-…`, `nginx-ingress-private-…`).
  None is used, and none is in Git; delete them by hand.
- **After the merge (2026-11-12):**
  - The uninstall hung on the `.230` Service, whose old ServiceLB finalizer nothing removes any
    more. Removing it by hand finished the uninstall.
  - `flux-system/postgresql` carries the same finalizer.
  - The four admission Secrets are deleted.
  - Details and checks are in the plan's progress log.

## 2026-11-12 — Gateway API for public routes, kluskat first

To understand this, read the "Public routes" section of [CLAUDE.md](CLAUDE.md), then
`infrastructure/traefik/gateway.yaml` and `ingress/kluskat-route.yaml`; the reasoning is phase 5 of
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md).

- **Why Gateway API.** The Ingresses spoke ingress-nginx's annotation dialect, so retiring that
  controller meant migrating every route. Gateway API routes don't depend on the controller, and
  Traefik supports them. Its CRDs (v1.6.3, standard channel) were already installed by the Traefik
  chart.
- **The pieces:**
  - **Traefik:** `providers.kubernetesGateway` on; the chart's GatewayClass `traefik`; the chart's
    default Gateway off.
  - **The Gateway** `traefik/public` in Git: an `http` listener (port 80, routes from every
    namespace) and an `https-kluskat` listener (kluskat's hostname, Secret `kluskat-tls` in
    `traefik`, routes only from namespace `kluskat`). Listener ports are Traefik's in-pod
    entrypoint ports, 8000 and 8443.
  - **cert-manager:** `config.gatewayAPI.enabled`. Its gateway-shim reads the Gateway's
    `cert-manager.io/cluster-issuer: letsencrypt-gateway` annotation and issues a certificate per
    HTTPS listener.
  - **A new ClusterIssuer,** `letsencrypt-gateway`. It answers HTTP-01 with a temporary HTTPRoute
    (exact path) on the `http` listener. `letsencrypt-prod` stays for the Ingresses.
  - **kluskat's Ingress is replaced** by two HTTPRoutes: a 301 to HTTPS on `http`, and the app on
    `https-kluskat`.
- **The rule:** new public routes (and reworked ones) use this layout; no new Ingress objects or
  nginx annotations. CLAUDE.md has the steps; MAP.md shows both kinds of route.
- **Expect a short TLS gap on kluskat at the merge.** The Ingress and its certificate leave, and the
  Gateway's certificate takes a minute or so to be issued. cert-manager's self-check only asks Let's
  Encrypt to validate once the challenge URL answers, so a failed attempt costs no backoff.
- **Checked before the merge:** chart renders (only the intended changes), server-side dry runs,
  and `kubectl kustomize`/`flux build` (details in the plan's log).
- **To check after the merge:**
  - `kubectl -n traefik get gateway public` is Programmed, and the Certificate `traefik/kluskat-tls`
    is Ready.
  - `https://kluskat.gemberkoekje.nl` answers with a valid certificate and an HSTS header, and
    `http://` gives a 301 to `https://` without a port.
  - Then delete the old Secret `kluskat/kluskat-tls`.

## 2026-11-12 — kluskat's Gateway route checked; redirect without a port

To understand this, read `ingress/kluskat-route.yaml`, then the last progress-log entry in
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md).

- **Everything from the list above checked out** except one thing. kluskat's certificate came from
  the Gateway in about 40 seconds, and HTTPS, HSTS and the public IP all work. The old
  `kluskat/kluskat-tls` Secret is deleted.
- **The exception:** the HTTP redirect's Location carried `:443`, because the redirect filter set
  `port: 443`. Without `port`, Traefik leaves the port out (tested with a throwaway HTTPRoute,
  deleted again), so the filter now only sets `scheme: https` and `statusCode: 301`.
  `kluskat-route.yaml` is the model that CLAUDE.md tells new routes to copy.

## 2026-11-12 — Alerts for containers running out of memory

To understand this, read the two rules after "Container crash-looping or failing to start" in
`infrastructure/monitoring/grafana-alerting-provisioning.yaml`, with their comments.

- **Why.** On 2026-11-11 the Tailscale subnet router hit its 256Mi limit, thrashed node-02's disk
  and was OOM-killed. Nobody was alerted; it surfaced as stuttering Jellyfin streams. The existing
  "crash-looping" rule only fires after 15 minutes in CrashLoopBackOff, so a single kill passes
  unnoticed.
- **Container killed for running out of memory** (`container-oom-killed`): the last exit was
  OOMKilled and the container restarted in the last 10 minutes. It sends one alert per kill and
  fires at once (`for: 0s`).
  - `max_over_time` over the reason is needed. In a crash loop the next exit overwrites OOMKilled
    within a scrape or two: spacetraders-api's kill on 2026-11-11 at 08:21 was only visible that
    way.
- **Container thrashing at its memory limit** (`container-memory-thrashing`): over 90% of the
  limit and more than 50 major page faults per second, for 1 minute. This is the warning before the
  kill.
  - Either condition alone is noisy. promtail (2026-11-03 to 05), qBittorrent (now) and briefly
    sonarr and spacetraders-api sat above 90% without trouble. Major faults were the clean signal.
  - A 2-minute `for` would have missed the router's shortest episode (22:17–22:18).
- **Backtested on 14 days of Prometheus data** (query_range through the API-server proxy):
  - The kill rule finds only the two real kills, spacetraders-api 08:21 and the router 23:43.
  - The thrash rule finds only the router's three episodes on 2026-11-11 (22:17, 23:38–23:43,
    23:47–23:49).
- **Checked:** both queries run on the live Prometheus as written in the file (neither fires now).
  `validate.py`'s Grafana provisioning check passed on a `flux build` of infrastructure, and a
  server-side dry run accepted the ConfigMap.
- **After the merge:** Grafana reads alert provisioning only at startup, so run
  `kubectl -n monitoring rollout restart deployment grafana`. Its log should show no provisioning
  errors, and the Alerts folder should list 14 rules.
- **Also recorded in MAP.md** (the user's information): the NAS keeps a local backup and syncs
  offsite nightly with Hybrid Backup Sync. The `local-path` SQLite volumes are outside that. Moving
  them to NFS was considered and rejected: SQLite over NFS risks corruption and is slow. The way to
  cover them is to point their backups at the NAS.
- **After the merge (2026-11-12):** Grafana was restarted at 01:11Z and provisioned alerting without
  errors. Its own metrics show 14 rules (8 in `cluster-health`), and all 38 alert instances are
  Normal.
  - Unrelated errors in its log: `grafana-piechart-panel` is an Angular plugin, which this Grafana
    refuses to load.

## 2026-11-12 — Nightly backups of the SQLite databases on local-path

To understand this, read `apps/zeef/sqlite-backup.yaml` (header comment and script), then
"Restoring a SQLite database" in `apps/zeef/README.md`.

- **Why.** Four apps keep SQLite on `local-path`, outside the NAS and therefore outside its local
  backup and offsite sync: Jellyfin (`jellyfin.db` 20 MiB, two Kodi Sync Queue databases), Chaptarr
  (`chaptarr.db` 12 MiB, plus `staging`, `cache` and `logs`), Audiobookshelf (`absdatabase.sqlite`)
  and Maintainerr (`maintainerr.sqlite`). Only Jellyfin had a backup (weekly, through its API).
- **Not on local-path, so left alone:**
  - `monitoring/grafana-qnap` holds `grafana.db` (10.7 MiB), which is on the NAS already. Its
    dashboards and alerts come from Git anyway.
  - `zeef/bazarr-config` holds an empty `bazarr.db`; Bazarr uses PostgreSQL.
- **How:**
  - **One CronJob per app**, since a `local-path` volume only mounts on its own node. All run at
    03:30 Amsterdam time, after the PostgreSQL dump.
  - **The official `python:3.15.2-alpine3.24`** runs one shared script from ConfigMap
    `sqlite-backup`. It uses SQLite's online backup API (consistent while the app writes), checks
    the copy with `PRAGMA quick_check`, gzips it to `sqlite-backups/<app>/<db>-<UTC time>.db.gz`,
    and keeps the newest 14.
  - **Each job runs as the files' owner** (1000:100; Maintainerr 1000:1000), so it can't leave
    root-owned `-wal`/`-shm` files. A root init container hands it its folder on the NAS.
  - **The app's volume is mounted read-write,** because SQLite needs `-shm` even to read a WAL
    database.
  - **The NAS volume** is `zeef/sqlite-backups` (`qnap-nfs`, `ReadWriteMany`, 2Gi; about 10 MB a
    night).
- **New alert, "Backup is stale"** (`backup-stale`): the PostgreSQL dump or a SQLite backup hasn't
  succeeded for 26 hours, or Jellyfin's weekly one for 170. It reads
  `kube_cronjob_status_last_successful_time`.
  - A CronJob that never succeeded has no such time and stays silent, so a new one is checked by
    hand once.
  - Backtested on 14 days: never fired. The backup jobs had no alert at all before this.
- **Tested before the merge:**
  - **The script, from the ConfigMap, in the same image as user 1000:100,** against three WAL
    databases while a writer kept inserting 50-row transactions:
    - every copy passed `integrity_check` and held whole transactions only (rows a multiple of 50);
    - with `KEEP=3` exactly three copies per database remained, and `kodisyncqueue`'s pruning left
      `kodisyncqueue-log` alone;
    - no temporary files were left, and a pattern matching nothing failed the job.
  - The test also caught a missing `os.makedirs` for the app's folder, now fixed.
  - Server-side dry runs, `flux build` of apps and infrastructure, and `validate.py`'s Grafana check
    (15 rules) all passed.
- **After the merge:**
  1. Run each job once by hand rather than wait for 03:30:
     `kubectl -n zeef create job --from=cronjob/sqlite-backup-<app> sqlite-backup-<app>-first`.
  2. Check that the logs list every database and that the files are on the NAS.
  3. Restart Grafana for the new rule.

## 2026-11-12 — The PostgreSQL backups were empty; fixed

To understand this, read the comments in `infrastructure/postgresql-backup/backup-cronjob.yaml`.

- **What was wrong.** The nightly job ran `pg_dumpall` 17 (`postgres:17-alpine`) against a
  PostgreSQL 18 server (18.4; it has been 18.x since at least 2026-09-26). `pg_dumpall` aborts on a
  newer server ("aborting because of server version mismatch").
  - The script piped it into `gzip` without `pipefail`, so `set -e` only saw gzip succeed. The job
    reported "Backup complete" with a 20-byte empty file every night.
  - Its rotation (keep 7) then deleted the oldest real dump each time. On 2026-11-12 all seven files
    on `postgresql-backup-pvc-qnap` were empty, so no logical backup existed. Whatever survives is in
    the NAS's own older backups or snapshots.
  - The CronJob counted as successful throughout, so even the new "Backup is stale" alert wouldn't
    have noticed.
- **Fix:**
  - The image is `postgres:18-alpine`. The client's major version must be at least the server's,
    and a newer client can dump an older server.
  - The script runs with `set -eu -o pipefail`. The dump goes to a `.part` file that becomes
    `postgres-<day>.sql.gz` only once it ends with pg_dumpall's "PostgreSQL database cluster dump
    complete" line. A failed run fails the job and leaves the earlier dumps alone, so rotation only
    ever counts complete dumps.
  - Files under 1 KiB (the old empty ones) are deleted.
  - Also new: `backoffLimit: 2`, `activeDeadlineSeconds: 1800`, and the `RuntimeDefault` seccomp
    profile.
- **Tested against the live server** (the script from this file, in throwaway pods on scratch
  space):
  - With `postgres:18-alpine`: a complete 22.5 MB dump, the seeded empty files deleted, exit 0.
  - With `postgres:17-alpine`: exit 1, no file written, and the existing files untouched.
- **A real backup was taken at once,** without waiting for the merge. The new script ran in a
  one-off pod against `postgresql-backup-pvc-qnap` at 01:24Z on 2026-11-12. The result,
  `postgres-2026-11-12.sql.gz` (22.5 MB), holds 30 databases and 13 roles and ends with the footer;
  the seven empty files are gone.
- **Unused databases in the dump,** worth dropping some day: `VortexPlotboek`,
  `VortexPlotboekLocal`, `VortexLnv`, `VortexLnvLocal`, `LanderijenVolken` and `werkplaats`. The
  `chaptarr-*` databases are left over from Chaptarr's PostgreSQL attempt (2026-11-09).

## 2026-11-12 — Dependabot

To understand this, read `.github/dependabot.yml` (header comment), then the Checks section of
MAP.md.

- **What it does.** Every Monday at 06:00 Amsterdam time it opens pull requests:
  - **Container images:** newer image tags in the manifests under `apps/*` and `infrastructure/*`
    (Dependabot's `docker` ecosystem reads Kubernetes manifests). One pull request per image,
    covering every folder that uses it (`group-by: dependency-name`, February 2026), so busybox,
    postgres and curl don't arrive as one PR per folder. At most 10 open at once.
  - **GitHub Actions:** newer actions in the workflow, all in one PR.
  - CI checks each PR like any other, and `check_images.py` confirms the new tag exists. A merged one
    deploys through Flux straight away, so the release notes matter (Servarr database migrations).
- **Left out on purpose:**
  - `ghcr.io/gemberkoekje/*` and `ghcr.io/eosfrontier/*`: built and deployed by the apps' own
    repositories; the tags are commit SHAs or build numbers.
  - `lscr.io/linuxserver/qbittorrent`: held at 5.2.4 for MyAnonamouse.
  - `archive/`: not scanned.
- **Out of Dependabot's reach:**
  - **The Helm charts.** It can't read Flux HelmReleases; its Helm support covers `Chart.yaml`
    dependencies only. The HelmReleases' `x` ranges let Flux take new chart versions within the
    range by itself, unreviewed. Renovate's Flux manager could turn those into pull requests too.
  - **The k3s Plans:** their image has no tag; k3s comes from the stable channel.
  - **Bitnami PostgreSQL:** a digest inside the HelmRelease values.
- **Checked:** the file validates against SchemaStore's `dependabot-2.0` schema, which knows
  `directories` and `group-by`. GitHub validates it again when it reaches `main`; problems show
  under Insights → Dependency graph → Dependabot.
- **Expect a burst on the first Monday:** up to 10 image PRs plus one for the Actions. Some
  images are far behind: `rancher/system-upgrade-controller:v0.20.2`, the demo reset's
  `curlimages/curl:8.5.0`, and the `postgres:17-alpine` init containers, where 18 matches the
  server.

## 2026-11-12 — The first backup runs; Jellyfin's backup takes only jellyfin.db

To understand this, read the Jellyfin CronJob in `apps/zeef/sqlite-backup.yaml`.

- **First runs, by hand, after the merges** of #171 to #173 (01:36Z):
  - **Chaptarr:** all four databases (`chaptarr.db` 2.2 MB gzipped).
  - **Audiobookshelf:** 34 KB. **Maintainerr:** 10 KB.
  - **PostgreSQL:** the fixed CronJob wrote a complete 22.5 MB dump.
  - All are on the NAS. kube-state-metrics records their successes, so "Backup is stale" covers
    them.
  - Grafana was restarted and loaded 15 rules (9 in `cluster-health`).
- **Jellyfin's job failed.** `jellyfin.db` was copied fine (5.4 MB gzipped, on both attempts), but
  `kodisyncqueue.db` and `kodisyncqueue-log.db` gave "file is not a database". Their header says
  `** This is a LiteDB file **`: the Kodi Sync Queue plugin uses LiteDB, not SQLite. The inventory
  had counted them by their `.db` extension.
  - **Fix:** the Jellyfin job names `jellyfin.db` instead of `*.db`.
  - The Kodi Sync Queue only holds changes for Kodi clients to fetch, so losing it means one fuller
    sync. A live LiteDB file can't be copied safely anyway.
- **After the merge,** run it once
  (`kubectl -n zeef create job --from=cronjob/sqlite-backup-jellyfin sqlite-backup-jellyfin-fixed`),
  so its success counts and the stale-backup alert covers Jellyfin too.
## 2026-11-12 — Dependabot's first run, and its ignore rules fixed

To understand this, read the `ignore:` block of `.github/dependabot.yml`.

- **The first run** started as soon as the config reached `main` and opened #174 to #181. CI was
  green on all eight, but two were wrong:
  - **#178** offered Sonarr `v4-4.0.0.124-ls2` for the running `4.0.20.3014-ls2`. That's
    linuxserver's old tag scheme for an older Sonarr; merging it would have downgraded Sonarr over a
    migrated database.
  - **#179** offered Python `3.16.0a1`, an alpha, for the backup jobs.
  - Both are closed, with a comment saying why; Dependabot then skips those versions.
- **The ignore rules matched nothing.** Dependabot names images without their registry host
  (`linuxserver/sonarr`, `tailscale/tailscale`), and the rules had `ghcr.io/...` and `lscr.io/...`.
  They are now `gemberkoekje/*`, `eosfrontier/*` and `linuxserver/*`, which leave out the 17 own app
  images and the 5 linuxserver ones.
  - `linuxserver/*` replaces the qBittorrent-only rule. Dependabot misreads their tags, the Servarr
    apps migrate their databases on start, and qBittorrent is pinned for MyAnonamouse. All five are
    bumped by hand.
- **Python gets patch updates only,** because a new minor version first appears as alpha tags.
- **The other six PRs:**
  - Fine: dockhand, busybox (all four files at once, so the cross-folder grouping works), curl and
    Tailscale.
  - #176 moves caddy from `2.10.2-alpine` to the floating `2.11-alpine`. That works, but the exact
    pin is lost (lan-proxy pins `2.11.9-alpine`).
  - #180 (system-upgrade-controller v0.21.0): its release notes need reading first, because our
    manifest bundles the controller's own setup next to the image.
- **Checked:** the file validates against SchemaStore's `dependabot-2.0` schema, and the rules
  exclude exactly the 22 images meant.

## 2026-11-12 — Every route on the Gateway API

To understand this, read "Public routes" in [CLAUDE.md](CLAUDE.md), then
`infrastructure/traefik/gateway.yaml`, `ingress/adventureengine-route.yaml` (a subdomain plus a path
on the bare domain) and `ingress/spacetraders-route.yaml` (LAN-only). Details and tests are in the
last progress-log entry of [docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md).

- **What changed:** the 16 remaining Ingresses are now HTTPRoutes.
  - The Gateway has a listener per subdomain (16 with kluskat), plus `https-gemberkoekje-nl` for
    the bare domain, which ten apps share by path.
  - Port 80 redirects with 308 everywhere.
  - Rewrites, redirects and LAN-only allowlists use Gateway API filters and a Traefik Middleware.
  - vortexplotboek's pod-less Service went to `archive/`.
- **CLAUDE.md** now says there are no Ingresses, and explains paths on the bare domain and LAN-only
  paths, including Traefik's ranking of path length above hostname.
- **Expect a short certificate gap per host at the merge.** The Gateway's 15 new listeners get
  their certificates from `letsencrypt-gateway` while the Ingresses still serve, and the Ingresses
  (and their certificates) only go when the `ingress` Kustomization applies. Hosts whose new
  certificate isn't ready by then show Traefik's default certificate until it is (about 40 s for
  kluskat).
- **After the merge:**
  - Compare the 74-URL baseline with a fresh run. Expected differences: ebi-frontend's subdomain
    now serves every path; port-80 redirects on the bare domain's `/plotboek` and `/vortexplotboek`
    go straight to the target; `http://gemberkoekje.nl/` redirects (to a 404) instead of a 404.
  - Delete the old certificate Secrets in the app namespaces.
  - Then the clean-up: the `nginx-public` IngressClass, Traefik's Ingress NGINX provider, and
    `letsencrypt-prod`.
- **After the merge (2026-11-12):**
  - At most 5 hosts showed the default certificate, for 11–17 seconds.
  - All 17 listeners and 43 routes are healthy.
  - 66 of the 74 URLs behave as before, and the other 8 differ only in the expected ways.
  - The 15 old certificate Secrets are deleted.
  - Details are in the plan's log.

## 2026-11-12 — The nginx leftovers removed; the healthcheck's caddy pinned

To understand this, read the `providers:` block of `infrastructure/traefik/traefik-release.yaml`,
then the last progress-log entry of
[docs/ingress-nginx-migration-plan.md](docs/ingress-nginx-migration-plan.md).

- **The end of the Traefik migration.** With no Ingress left:
  - The `nginx-public` IngressClass (`infrastructure/traefik/ingressclass.yaml`), Traefik's Ingress
    NGINX provider and the `letsencrypt-prod` issuer (`configuration/certissuer.yaml`) are gone.
  - The chart render loses only the provider's arguments and its Ingress permissions; the Gateway
    provider keeps its own.
  - Traefik's two pods restart one at a time (PodDisruptionBudget `maxUnavailable: 1`).
- **By hand, after the merge,** with the user's OK: the old issuer's ACME account key,
  `cert-manager/letsencrypt-prod`.
- **The healthcheck's caddy** goes from `2.10.2-alpine` to `2.11.9-alpine`, the version lan-proxy
  runs. Dependabot's #176 had offered the floating `2.11-alpine` tag, and is closed in favour of
  this. `caddy validate` of the healthcheck's Caddyfile with 2.11.9 passes.
- **Advice on Dependabot's #180** (system-upgrade-controller v0.20.2 → v0.21.0): merge it.
  - Upstream's install manifest differs between the two versions only by the image tag, and its
    Plan CRD only by two descriptions. Ours is upstream v0.20.2 verbatim.
  - The controller keeps the live Plan CRD up to date itself.
  - v0.21.0 is dependency and security updates (cel-go, golang.org/x, OpenTelemetry, Go 1.26.10).
  - Both k3s Plans are idle at v1.37.2+k3s1.
  - Each later bump still needs upstream's manifest compared with ours, since Dependabot only
    changes the image.
- **Checked:**
  - Chart renders, before and after.
  - Server-side dry runs of the HelmRelease, the healthcheck and the remaining issuer.
  - `flux build` of infrastructure, configuration and apps: no IngressClass or `letsencrypt-prod`
    left.
- **After the merge (2026-11-12, 02:27Z):** checked, then the key was deleted.
  - Traefik rolled one pod at a time, with no errors, and the IngressClass and the old issuer were
    pruned.
  - The healthcheck runs caddy 2.11.9.
  - All 74 URLs behave as after the migration.
  - The ACME account key `cert-manager/letsencrypt-prod` is deleted (with the user's OK).
  - Dependabot closed #176. #180 (system-upgrade-controller v0.21.0) was merged: the controller runs
    cleanly, refreshed its Plan CRD, and both Plans are idle.

## 2026-11-12 — Error-log alerts after the migration: scanners, not breakage

- **What fired:** "Error logs detected" for cov-website (02:21Z) and ebi-cs-api (02:26Z).
- **cov-website:** bots probing `wp-config.php`, `phpinfo.php`, `.htpasswd` and `server-status`,
  which Apache logs as errors. This is routine: 1–15 such lines on most days of the past week.
- **ebi-cs-api:** new since the migration. ebi-frontend's subdomain now passes every path to its
  nginx; the old regex only let `/` through, so Traefik used to answer scanners with a 404 itself.
  nginx logs each missing `env.dev.js` or `favicon.ico` as an error.
  - The sources were scanners from cloud hosts and the URL checks that day.
  - The app itself works on `gemberkoekje.nl/ebi-frontend/`, including its script.
  - On the subdomain its `/ebi-frontend/assets/...` paths 404, as they did before the migration.
- **Open options:** make the subdomain work (strip `/ebi-frontend` there too), and/or have the
  error-log alert ignore "No such file or directory", "not found or unable to stat" and "client
  denied" lines, which are 404s from bots.

## 2026-11-12 — cert-manager: `crds.enabled` instead of `installCRDs`

To understand this, read the `values:` of `infrastructure/certmanager/certmanager-helmrelease.yaml`.

- **The change:** `installCRDs: true` is deprecated, and the chart documents it as equivalent to
  `crds.enabled: true` plus `crds.keep: true`. The values now say that.
- **Checked:** chart v1.21.3 (the running version) rendered with the old and the new values gives
  byte-identical output (6 CRDs, all with `helm.sh/resource-policy: keep`), and a server-side dry
  run accepted the HelmRelease. Nothing changes in the cluster.
- **The first of the version updates planned on 2026-09-26** (Follow-ups, "Version updates").
  system-upgrade-controller is done too (#180). Next: MetalLB, the Prometheus and Grafana charts,
  Promtail → Alloy, Flux, then CloudNativePG.

## 2026-11-12 — MetalLB 0.14.9 → 0.16.2, native L2 mode

To understand this, read `infrastructure/metallb/metallb-release.yaml`; its comments carry the
reasoning.

- **Version:** chart range `0.14.x` → `0.16.x`. Release notes and upgrade docs need no step via
  0.15. Our `metallb.io/*` annotations, `allow-shared-ip`, the one `spec.loadBalancerIP`
  (postgresql) and `configuration/ipaddresspool.yaml` all work unchanged.
- **FRR off, both kinds:**
  - Chart 0.16 turns **frr-k8s** on by default. A plain bump would have installed a second
    DaemonSet (5 containers), a status-cleaner Deployment, 4 more CRDs and a second webhook, all for
    BGP. `frrk8s.enabled: false`.
  - The 0.14 chart ran FRR sidecars (`frr`, `reloader`, `frr-metrics`) in every speaker.
    `speaker.frr.enabled: false` leaves only the `speaker` container. L2 never used FRR.
- **All speakers restart at once** (`maxUnavailable: 100%`). 0.16.2 derives the memberlist key with
  SHA-256 (metallb PR #3143). In a one-by-one roll, old and new speakers can't gossip and would both
  announce the same IPs, with duplicate ARP replies for 1–3 minutes. Restarting all at once leaves a
  few seconds without an announcer, which existing ARP caches cover.
- **Also:** `upgrade.remediation.retries: 3` (there was only an install remediation).
- **Other changes in 0.16:**
  - Metrics moved to HTTPS on 9120/9121, without kube-rbac-proxy. Nothing scrapes MetalLB here.
  - Two status CRDs were added (`configurationstates`, `servicebgpstatuses`). The CRDs come from
    chart templates, so Helm upgrades them.
  - `IPAddressPool` and `L2Advertisement` stay at `v1beta1`.
- **Checked:**
  - Renders: 0.14.9 now; 0.16.2 plain (frr-k8s added); 0.16.2 with these values (speaker only, 25
    objects, 9 CRDs, 1 webhook).
  - A server-side dry run accepted the HelmRelease, and `flux build` of infrastructure passes.
- **Before the upgrade**, L2 announcements (`servicel2statuses`): the Zeef services and Caddy on
  gembernode-03, Traefik and print-manager-test on 02, postgresql on 01.
- **After the merge:**
  - `metallb-speaker` has only the `speaker` container, and no frr-k8s pods exist.
  - Every LoadBalancer keeps its IP, and `servicel2statuses` shows one node per service.
  - The speaker logs show a memberlist join with the other two.
  - The public sites (the 74-URL check) and LAN IPs answer.

## 2026-11-12 — Flux 2.5.1 → 2.7.5 (step 1 of 3 to 2.10)

To understand this, read the "Path to 2.10" list below, then
`clusters/home/flux-system/gotk-components.yaml` (generated, don't edit) and
`.github/workflows/validate.yaml`.

- **Path to 2.10:** Flux can't jump straight there. Each release removes beta APIs: v1beta1/v2beta1
  in 2.7, v1beta2/v2beta2 in 2.8, the notification v1beta2 in 2.9. The API server refuses a CRD
  update that drops a version still listed in `storedVersions`. And `flux migrate` can only move
  objects to a version the installed CRD stores. OCIRepository (`repos/postgresql-repo.yaml`) is on
  v1beta2, the only version Flux 2.5 has, so it can only move to v1 once 2.7's CRD is in.
  1. **This change:** the components → v2.7.5 (source 1.7.4, kustomize 1.7.3, helm 1.4.5,
     notification 1.7.5), and CI's `HELM_VERSION` → v3.19.2 (helm-controller 1.4.5's go.mod).
  2. **Next:** `repos/postgresql-repo.yaml` → `source.toolkit.fluxcd.io/v1`, **and** the
     OCIRepository GVK in kube-state-metrics' custom resource config
     (`infrastructure/monitoring/prometheus-release.yaml`) → v1. Then run `flux migrate` and
     confirm the OCIRepository CRD's `storedVersions` is `[v1]`. `flux migrate` also rewrites the 4
     HelmRepository managedFields entries that still say v1beta2.
  3. **Then:** the components → v2.10.0 and `HELM_VERSION` → v4.3.1 (helm-controller 1.7.1 uses
     Helm 4). Watch for these: health checks move to kstatus for every HelmRelease (keep an eye on
     postgres with its 15m timeout), HelmReleases get a `Drifted` condition, and new releases install
     with server-side apply.
- **Generated with the 2.7.5 CLI.** `flux install --export --version=v2.7.5` from a newer CLI
  (2.9.5) refuses ("not compatible with your current version"). The 2.7.5 CLI came from the
  fluxcd/flux2 release, checked against its checksums file. Same four components as before.
- **What changes:**
  - The CRDs drop v1beta1/v2beta1, gain the ExternalArtifact CRD, and OCIRepository gains v1 as
    its storage version.
  - The controllers lose the `GOMAXPROCS` env (Go reads the CPU limit itself) and gain
    `app.kubernetes.io/*` labels on their pods.
  - A little more RBAC: `source.extensions.fluxcd.io` and `serviceaccounts/token`.
  - Deployment selectors are unchanged.
- **Checked:**
  - The cluster's `storedVersions` hold none of the dropped versions. Every managedFields entry on
    Flux objects is v1/v2, except the v1beta2 ones above, which 2.7.5 still serves.
  - No manifest in the repo uses a dropped version.
  - A server-side dry run of the new components file against the cluster accepted everything,
    the CRDs included.
- **After the merge:** `flux check`; all Kustomizations and HelmReleases Ready on the new
  revision; `gotk_resource_info` still reports every kind (the Flux dashboard).

## 2026-11-12 — Prometheus chart 25.30.2 → 29.47.2 (Prometheus 2.55.1 → 3.16.0)

To understand this, read `infrastructure/monitoring/prometheus-release.yaml`.

- **The change:** only the chart range, `25.x` → `29.x`. Every value we set still exists, and no
  chart major needs a step in between.
- **Per major:**
  - 26 moves to Prometheus 3.
  - 27 verifies the apiserver certificate. It's signed by the k3s server CA, the same one as
    `kube-root-ca.crt`, and its SANs include the node IPs.
  - 28 renames the job `kubernetes-apiservers` → `kubernetes-api-servers`. Nothing here uses it.
  - 29 moves service discovery from Endpoints to EndpointSlices. The `namespace`/`service`/`node`
    labels stay the same.
- **Subcharts:** kube-state-metrics 2.14 → 2.20, node-exporter 1.8.2 → 1.12.1. Selectors are the
  same, so no objects need deleting. node-exporter gains restrictive security-context defaults;
  the host mounts are unchanged.
- **Prometheus 3:**
  - 2.55 is the bridge release, so 3.16 reads the existing TSDB. Rolling back works to 2.55
    (chart 25.30.x) but nothing older.
  - Scrapes now fail without a valid Content-Type. Our targets all send one; SpaceTraders sends
    `text/plain; version=0.0.4`.
  - PromQL changes checked against the 18 alert rules and the dashboards:
    - Regex `.` now matches newlines. None of our label values contain one.
    - Range selectors are left-open, which costs at most one edge sample.
    - Nothing uses `holt_winters` or `le`/`quantile` matchers.
- **Checked:** chart 25.30.2 and 29.47.2 rendered with our values give the same 15 objects. The
  server flags, the `Recreate` strategy and the selector are unchanged.
- **Expect** a slow first start while the 400 MB WAL replays from NFS, and a memory peak. There's
  no limit, and the last 7 days peaked at 2.9 GB.
- **Noticed:** the TSDB is about 15 GB on a claim that says 2Gi. NFS doesn't enforce the size, so
  nothing breaks, but the number means nothing.
- **After the merge:**
  - Every target is up on `/api/v1/targets`, `kubernetes-api-servers` included.
  - `gotk_resource_info` still has its labels, and `node_*` metrics still carry `node`.
  - The alerts evaluate without "no data", and the dashboards render.

## 2026-11-12 — Grafana: the community chart, 8.15.0 → 11.6.1 (Grafana 11.6.1 → 12.4.3)

To understand this, read `infrastructure/monitoring/grafana-release.yaml` and
`repos/grafana-community-repo.yaml`.

- **The chart moved.** grafana/helm-charts stopped maintaining the Grafana chart (support ended
  2026-01-30). Its last release, 10.5.15, is marked deprecated. It continues as `grafana` in
  grafana-community/helm-charts, with the version history kept: community 8.15.0 renders exactly like
  the old 8.15.0. The new HelmRepository is `grafana-community` in `repos/`. The old `grafana` one
  stays, because Loki and Promtail install from it. The community repo has no Promtail, and Loki
  can move later.
- **Grafana 12 first, 13 later.** Grafana's upgrade guide says to go to 13 from the latest patch of
  your current version, with plugins checked first. Chart 13 and later (Grafana 13) also switches
  to a distroless image with a read-only root filesystem (no `kubectl exec … sh` any more). And
  Grafana 13 moves dashboards and folders into unified storage on its first start, which
  `grafana.db` on NFS has to go through once. That's the next PR, once 12 runs cleanly.
- **Infinity 3.11.1 → 4.1.6.** 4.x needs Grafana 12.2.5 or later on 12 (grafana.com's
  `grafanaDependency`), and supports Grafana 13's React 19.
- **What changes in the render** (chart 8.15.0 vs 11.6.1, with our values):
  - The image.
  - A `search` emptyDir for the unified-storage search index, which keeps it off NFS.
  - The probes use the named port, and `privileged: false` is now explicit.
  - The helm test pod is gone.
- **Grafana 12 checks:**
  - Angular support is gone. All 8 dashboards use core panels only.
  - The data source UIDs (`prometheus`, `grafana-loki`, `spacetraders-api`) fit 12's stricter
    format.
  - The alert provisioning format is unchanged.
- **Leftovers on the volume:** `grafana-piechart-panel` (Angular; 12 only logs that it won't load),
  plus `grafana-lokiexplore-app` and `grafana-pyroscope-app` from 2025. Grafana's own preinstall
  should refresh the last two. Delete the first one once 12 runs.
- **Also:** the comment about the LAN path now names `grafana-internal-route.yaml` (the Ingress is
  gone).
- **Checked:** both charts rendered with our values (the diff above), and a server-side dry run
  accepted the HelmRepository and HelmRelease.
- **After the merge:**
  - The log has no migration or "database is locked" errors.
  - Infinity reports 4.1.6 under Administration → Plugins.
  - The 14 alert rules are Normal.
  - The 8 dashboards load at `https://grafana.lan.gemberkoekje.nl/grafana/` and
    `http://192.168.1.231/grafana`, the SpaceTraders snapshots one (Infinity) included.

## 2026-11-12 — Grafana Alloy next to Promtail (Promtail → Alloy, step 1 of 2)

To understand this, read `infrastructure/monitoring/alloy-release.yaml`; its comments carry the
reasoning.

- **Why:** Promtail reached end of life on 2026-03-02 and gets no more fixes. Grafana Alloy is
  its successor.
- **Same labels, exactly.** The streams carry `app, component, container, filename, instance, job,
  namespace, node_name, pod, stream`. Loki adds `service_name` and `detected_level` itself. The
  alerts and dashboards use `namespace` and `app`. But every label has to match, because any
  difference would create parallel streams and double the error-alert counts and the SpaceTraders
  volume budget during the overlap.
  - The config rebuilds the promtail chart's default `kubernetes-pods` job, rule for rule.
  - `alloy convert --source-format=promtail` on Promtail's live config (Secret
    `monitoring/promtail`) gives the same pipeline: the same node field selector, the 11 relabel
    rules in the same order, `file_match`, `stage.cri` and the same push URL.
  - `loki.source.file`, not `loki.source.kubernetes`: only the file source sets `filename` the
    way Promtail does and can take over Promtail's positions.
- **Overlap first, removal second.** A broken pipeline would fail silently: the Loki alerts have
  `noDataState: OK` and would just go quiet. So Alloy runs next to Promtail first.
  - Alloy starts each file where Promtail got to (`legacy_positions_file`, read once).
  - It sends the overlap again, and so does Promtail. `stage.cri` takes the timestamp from the CRI
    line, so both copies are identical, and Loki keeps one.
  - Step 2 removes Promtail, the legacy positions file and its mount.
- **Positions on disk** (`/var/lib/alloy` hostPath). Promtail kept them on tmpfs (`/run/promtail`),
  so after every kured reboot it re-read every retained log file.
- **Less access than the chart's default:** the ClusterRole lists pods, plus the chart's node
  rules. The default also grants cluster-wide read on Secrets and ConfigMaps. The PodLogs CRD is
  off, because only `loki.source.podlogs` uses it.
- **Merge outside the kured window (02:00–05:00).** A reboot wipes Promtail's tmpfs positions, and
  Alloy would then start every file from the beginning.
- **Checked:**
  - Chart 1.15.0 (Alloy v1.21.3) rendered with these values.
  - `alloy fmt` and `alloy validate` pass on the rendered config, in a throwaway pod with the same
    image. `validate` exits 1 on a broken file, so the pass means something.
  - A server-side dry run accepted the HelmRelease.
- **Baseline before the merge** (02:59Z):
  - Loki labels: `app, component, container, filename, instance, job, namespace, node_name, pod,
    service_name, stream`.
  - Lines per 5 minutes: monitoring 391, curatool 720, flux-system 360, ebi-cs-api 90.
- **After the merge:**
  - `ds/alloy` 3/3, and each node's log says it converted the legacy positions file.
  - `loki_write_dropped_entries_total` is 0.
  - The label list is unchanged, and the series and line counts per namespace don't double.
  - If the counts do double, the labels differ: remove Alloy before going on.

## 2026-11-12 — Flux step 2 of 3: OCIRepository to v1

To understand this, read the "Path to 2.10" list in the Flux 2.7.5 entry above.

- **The change:** `repos/postgresql-repo.yaml` moves to `source.toolkit.fluxcd.io/v1`, and so does
  the OCIRepository GVK in kube-state-metrics' custom resource config
  (`infrastructure/monitoring/prometheus-release.yaml`). The comment there no longer names a
  version: the versions must be ones the installed Flux serves.
- **Why now:** Flux 2.8 serves OCIRepository only as v1. Flux 2.7.5 (running since step 1) is the
  first version here that serves both.
- **After the merge:** run `flux migrate`. It rewrites the stored objects to their storage
  versions, so the OCIRepository CRD's `storedVersions` becomes `[v1]` and step 3's CRD update can
  drop v1beta2. It also rewrites the four HelmRepository managedFields entries that still said
  v1beta2. Then check that `gotk_resource_info` still reports the OCIRepository.
- **Checked:** server-side dry runs of both files, and `flux migrate -f .` finds nothing else in
  the repo to migrate.

## 2026-11-12 — Flux step 3 of 3: 2.7.5 → 2.10.0, Helm 4

To understand this, read the "Path to 2.10" list in the Flux 2.7.5 entry above, then
`clusters/home/flux-system/gotk-components.yaml` (generated, don't edit) and
`.github/workflows/validate.yaml`.

- **The change:** the components → v2.10.0 (source 1.10.1, kustomize 1.10.1, helm 1.7.1,
  notification 1.10.0), generated with the 2.10.0 CLI (from the fluxcd/flux2 release, checked
  against its checksums file). CI's `HELM_VERSION` → v4.3.1, helm-controller 1.7.1's go.mod (Helm
  4).
- **CRDs:** every remaining v1beta2/v2beta2 is dropped. That is why step 2 had to move the
  OCIRepository to v1 and run `flux migrate` first. Alert and Provider move their storage version
  from v1beta3 to v1 (we have neither), and v1beta3 stays served.
- **Other differences:**
  - The controllers' Services get an `https` port 443 next to `http`.
  - The `allow-webhooks` NetworkPolicy opens only the receiver's port 9292. We have no Receivers.
  - The controllers' readiness probes move to `/readyz` on the healthz port.
  - RBAC: `serviceaccounts/token` → `subjectaccessreviews`. That only matters for object-level
    workload identity, which isn't used here.
- **Behaviour to watch:**
  - Health checks move to kstatus (`waitStrategy: poller`) for every HelmRelease. Watch postgres,
    with its 15m timeout.
  - HelmReleases get a `Drifted` condition.
  - New releases install with server-side apply. Existing ones keep client-side apply, which
    `upgrade.serverSideApply: auto` reads from Helm's storage.
  - kustomize-controller turns `StrictPostBuildSubstitutions` on. No `postBuild` is used here.
- **After the merge:** `flux check`; all Kustomizations and HelmReleases Ready on the new
  revision; `flux migrate` again (Alert/Provider storage → v1); `gotk_resource_info` still
  reports every kind.

## 2026-11-12 — Promtail removed (Promtail → Alloy, step 2 of 2)

To understand this, read the Alloy step 1 entry above and
`infrastructure/monitoring/alloy-release.yaml`.

- **The overlap checked out** (Alloy started 03:20Z):
  - Each node converted Promtail's positions file.
  - `loki_write_dropped_entries_total` is 0.
  - Loki's label list is unchanged.
  - Streams per app namespace are unchanged, with no pod/container/stream showing up twice with
    different labels, and line counts didn't double.
- **The change:**
  - `promtail-release.yaml` is gone, along with its kustomization line. Flux prunes the
    HelmRelease, and Helm removes the DaemonSet, RBAC and config Secret.
  - Alloy drops `legacy_positions_file` and the read-only `/run/promtail` mount. Each node already
    keeps its own positions in `/var/lib/alloy/data/loki.source.file.pods/positions.yml`. The pods
    restart once and carry on from there.
  - Comments that named Promtail now name Alloy (`loki-release.yaml`, the alert rules,
    `repos/grafana-community-repo.yaml`), and so does MAP.md.
- **Kept:** the `grafana` HelmRepository. Loki and Alloy still install from it.
- **Left behind:** `/run/promtail` on the nodes. It's tmpfs, so the next reboot clears it.
- **Checked:** the new Alloy config passes `alloy validate` inside a running Alloy pod (same
  image), and the monitoring kustomization builds.
- **After the merge:** Promtail's pods are gone, `ds/alloy` is 3/3 after its restart, Loki keeps
  receiving every namespace, and there's no volume spike from re-reading files.

## 2026-11-12 — CloudNativePG: the plan

To understand this, read `docs/cloudnativepg-migration-plan.md`.

- **Decided:** one CNPG instance on the NAS (`qnap-nfs`), the same shape as today.
- **Found while planning:**
  - Every app in the cluster reaches PostgreSQL by `postgresql.flux-system.svc.cluster.local`;
    only psql/DBeaver on the LAN use 192.168.1.232. So an `ExternalName` Service under the old
    name lets the switch-over happen without touching any app.
  - Eight apps connect as the `postgres` superuser (their databases are owned by it), as does the
    backup. CNPG turns superuser access off by default, so it must stay on, with the same
    password.
  - 31 databases (about 1.2 GB). Six look unused and are already on the clean-up list.
  - No extensions in use. Bitnami's preloaded `pgaudit` is unused.
- **Not applied.** The plan lists the decisions it waits on: the downtime window, a 1Password item
  for the superuser, the six unused databases, and the namespace.

## 2026-11-12 — Grafana 12.4.3 → 13.3.1 (chart 11.6.1 → 14.x), and Recreate

To understand this, read `infrastructure/monitoring/grafana-release.yaml`.

- **Why 12's first start crashed:** the chart's `RollingUpdate` started the new pod while the old
  one still ran, so for a while two Grafanas wrote the same SQLite `grafana.db` on NFS. The new
  pod hit "database is locked" while provisioning alerting and exited; its restart was fine. Now
  `deploymentStrategy: Recreate`: the old pod stops first. The strategy in the same update governs
  the rollout, so this upgrade already uses it.
- **Grafana 13's first start** moves dashboards and folders into unified storage. On SQLite that
  is one transaction, together with its success row, so a crash leaves nothing behind and the
  next start runs it again. It retries busy/locked errors up to 10 times and falls back to a
  Parquet buffer by itself, so `migration_parquet_buffer` isn't set. Our dashboards are
  re-provisioned from Git on every start anyway.
- **Chart 14:**
  - The distroless `13.3.1-distroless` image, with a read-only root filesystem, a `/tmp`
    emptyDir, and no shell (`kubectl exec … sh` no longer works).
  - The empty Role/RoleBinding are dropped, and the helm test pod is back (Flux doesn't run it).
  - The chart sets `preinstall_auto_update = false`. Set back to `true`, so Grafana's own
    preinstalled apps (Drilldown, Pyroscope; the copies on the volume date from 2025) stay
    matched to Grafana 13's frontend. The pinned Infinity 4.1.6, which supports Grafana 13, isn't
    auto-updated.
- **Backups on the volume:** `grafana.db.pre-grafana12` and `grafana.db.pre-grafana13` (integrity
  checked; 10 dashboards, 15 alert rules, 1 user). Delete them once 13 has run for a while.
- **Not in this change:** `[database] wal` stays off (SQLite's WAL doesn't work over NFS). For
  good, `grafana.db` could move to PostgreSQL once CloudNativePG runs.
- **Checked:** chart 14.4.1 rendered with these values (Recreate, the distroless image, the
  plugin settings), and a server-side dry run accepted the HelmRelease.
- **After the merge:**
  - One pod, with no restarts.
  - The log shows the unified storage migration completing, with no "locked" errors.
  - Infinity 4.1.6 and the Drilldown apps load.
  - Alerts provision, and both URLs answer.

## 2026-11-12 — CloudNativePG: the decisions

To understand this, read the "Decided" and "Before building" sections of
`docs/cloudnativepg-migration-plan.md`.

- **Decided:**
  - One instance on the NAS.
  - The 15–30 minute downtime is accepted, the moment to be agreed.
  - You create the superuser 1Password item before the plan is carried out.
  - Namespace `postgresql`.
  - Of the six unused databases, only VortexPlotboek is kept.
- **The import list is now explicit:** 11 app databases, 10 Zeef ones and VortexPlotboek.
- **Found:** Chaptarr's three PostgreSQL databases (chaptarr-main, -log, -cache) are unused too.
  Chaptarr runs on SQLite, and `apps/zeef/chaptarr.yaml` explains why: the Bitnami server runs in
  FIPS mode, where `md5()` fails. Whether to import them is left open in the plan.
- **Nothing built.** The plan stays a plan until the 1Password item exists and the moment is
  agreed.

## 2026-11-12 — The flux-system Namespace: one owner (step 1 of 2)

To understand this, read `namespaces/flux-system-namespace.yaml` and
`clusters/home/flux-system/kustomization.yaml`.

- **The problem:** two Kustomizations apply `Namespace/flux-system`: `namespaces` (every minute,
  from `namespaces/flux-system-namespace.yaml`) and `flux-system` (about every 10 minutes, from the
  generated `gotk-components.yaml`). Each stamps its own `kustomize.toolkit.fluxcd.io/name` owner
  label. So after every `flux-system` run, `namespaces` "configured" the Namespace back. While it
  did, it wasn't Ready, and `repos` → `infrastructure` → configuration, apps, ingress and
  system-upgrade-plans waited a 30-second retry with "DependencyNotReady". The events show it
  about every 16 minutes, at least since before 2026-11-12.
- **The fix, in two steps:** only `flux-system` should own it, because that's where Flux's
  bootstrap puts it. But `namespaces` has `prune: true`, so just deleting the file could make it
  delete the Namespace Flux runs in. Whether it would depends on whose owner labels the Namespace
  happens to carry at that moment.
  1. **This change:** `kustomize.toolkit.fluxcd.io/prune: disabled` on the Namespace, from both
     sources. The `namespaces` file gets the annotation, and a kustomize patch adds it to the gotk
     copy (that file is generated). Both are needed: the two Kustomizations write with the same
     field manager, so an apply without it would remove it again.
  2. **Next,** once the annotation is live and stays through both Kustomizations' runs: remove
     `namespaces/flux-system-namespace.yaml`. The annotation keeps the clean-up away from it, and
     `flux-system` becomes the only owner.
- **Checked:** both builds carry the annotation, and server-side dry runs accept them.
- **After the merge:** the live Namespace carries the annotation, and still does after a
  `flux-system` reconcile and a `namespaces` reconcile.

## 2026-11-12 — The flux-system Namespace: one owner (step 2 of 2)

To understand this, read the step 1 entry above and `clusters/home/flux-system/kustomization.yaml`.

- **The change:** `namespaces/flux-system-namespace.yaml` is gone, along with its kustomization
  line. The `flux-system` Kustomization (gotk-components plus the prune-disabled patch) is now the
  Namespace's only owner. Its comment carries the explanation the removed file had.
- **Why it's safe:** step 1 made the annotation live and stable through both Kustomizations'
  reconciles (checked after the merge: `prune=disabled` stayed while the owner label flipped
  between `namespaces` and `flux-system`). The Namespace is still in `namespaces`' inventory, and
  its clean-up skips objects carrying that annotation.
- **After the merge:**
  - The Namespace still exists, with owner label `flux-system`.
  - `namespaces`' inventory no longer lists it.
  - A `namespaces` reconcile no longer "configures" it.
  - No more DependencyNotReady waves.

## 2026-11-12 — The front page on gemberkoekje.nl

To understand this, read `apps/frontpage/rbac.yaml` and `ingress/frontpage-route.yaml`, then the
app's own design in Gemberkoekje/projects `FrontPage/DESIGN.md`.

- **What:** `gemberkoekje.nl/` served a 404. It now serves the front page (`frontpage`, image
  `ghcr.io/gemberkoekje/frontpage`, built by the projects repo): who I am, the public and private
  tools, and a live summary of this cluster.
- **The route:** one HTTPRoute on the shared `https-gemberkoekje-nl` listener with `PathPrefix: /`,
  and `frontpage` added to that listener's `allowedRoutes`. Every longer path keeps its app:
  `/adventureengine`, `/dnd`, `/plotboek`, `/healthcheck` and the rest win on length. Port 80
  already redirects through `gemberkoekje-nl-route.yaml` (its comment no longer says "/" is a 404).
- **The live view and its access:** the browser asks the app's `/api/cluster`, which answers from
  memory; each pod reads the cluster every 30 seconds as ServiceAccount `frontpage`. Its
  ClusterRole can only `get`/`list` nodes, pods, Deployments, StatefulSets and node metrics, and
  `get` the GitRepository named `flux-system`. No edit or admin (the Flux escalation in the Security
  quirk of the cluster notes). What leaves the app: node names, Ready, CPU and memory %, the kubelet
  version, pod and app counts, the gembernodes commit, and up/down for the tools on the page.
- **Hardened because it's the front door:** namespace on Pod Security `restricted`; non-root,
  read-only root filesystem (an `emptyDir` for `/tmp`), no capabilities, `RuntimeDefault` seccomp;
  two replicas spread over the nodes with a PodDisruptionBudget of one, so kured never drains both.
- **Checked:** `flux build kustomization` for namespaces, apps, ingress and infrastructure; a
  server-side dry run of the Namespace, ClusterRole and ClusterRoleBinding; the image run locally
  with a read-only root filesystem and no capabilities, reading the live cluster through a
  kubeconfig (about 77 MiB, limit 192 Mi). `scripts/validate.py` stops at kubeconform on this PC;
  the pull request's CI runs it.
- **After the merge:**
  - `https://gemberkoekje.nl/` shows the page; `/adventureengine`, `/dnd` and `/plotboek` still
    reach their apps.
  - `https://gemberkoekje.nl/api/cluster` says `"available": true` with three nodes.
  - `kubectl auth can-i --as=system:serviceaccount:frontpage:frontpage list pods -A` says yes,
    and `create deployments -n frontpage` says no.

## 2026-11-12 — CloudNativePG: the operator (PR A)

To understand this, read [docs/cloudnativepg-migration-plan.md](docs/cloudnativepg-migration-plan.md)
first; this is its step 2.

- **The change:** the `cloudnative-pg` HelmRepository, the operator's HelmRelease (chart `0.29.x`,
  CNPG 1.30) in a new `cnpg-system` namespace, the new `postgresql` namespace, and the
  `OnePasswordItem` `postgresql-superuser` there.
- **The superuser secret:** no new 1Password item. The existing `postgresql-admin-secret` item got
  `username` (`postgres`) and `password` (the same value as `postgresPassword`), the field names
  CNPG reads. The Bitnami server and the backup keep reading `postgresPassword`.
- **Nothing changes for the apps:** the Bitnami server keeps running until PR C.
- **After the merge:** the operator pod and its webhook are Ready, the `postgresql.cnpg.io` CRDs
  exist, and the Secret `postgresql/postgresql-superuser` has `username` and `password`.

## 2026-11-12 — CloudNativePG: the Cluster and the import (PR B)

To understand this, read [configuration/postgresql-cluster.yaml](configuration/postgresql-cluster.yaml)
and [docs/cloudnativepg-migration-plan.md](docs/cloudnativepg-migration-plan.md).

- **The change:** the CNPG Cluster `postgres` in namespace `postgresql`, one instance on `qnap-nfs`,
  bootstrapped with a `monolith` import from the Bitnami server: 22 databases and 11 roles (the
  plan's list; Chaptarr's three databases and its role left out, as decided).
- **Image:** `ghcr.io/cloudnative-pg/postgresql:18.6-<build>-standard-trixie`, not the plan's
  `system` flavour. `system` is deprecated (it only adds the in-tree Barman Cloud), and
  `standard` has every locale; `minimal` only has `C.UTF-8`, and all 31 databases are
  `en_US.UTF-8`.
- **How the import works (read in CNPG 1.30.1's source, `pkg/management/postgres/logicalimport`):**
  - Roles are recreated with `CREATE ROLE ... PASSWORD '<the source's SCRAM hash>'`, so the app
    passwords carry over unchanged. Per-role settings (`ALTER ROLE ... SET`) are not copied: the
    one we have, `spacetraders_ro`'s `default_transaction_read_only = on`, is set again by hand
    after the import.
  - Each database is dumped with `pg_dump -Fd` and restored with `pg_restore --create`, so it keeps
    its owner, locale and database-level rights (most databases have no `CONNECT` for `PUBLIC`).
    The initdb locale only matters for databases created later; it's `en_US.UTF-8` too.
- **The rehearsal** (a throwaway Cluster `rehearsal` in namespace `pg-rehearsal`, applied by
  hand, same spec): initdb on NFS took about 2 minutes, the roles and dumps about 1, the restore
  about 11 (about 20 s per database, 2 minutes for spacetraders). No errors.
- **TLS:** CNPG always offers TLS with its own certificate; Bitnami had it off. The apps use
  Npgsql's default `SslMode=Prefer`, which accepts any certificate (checked in Npgsql 7.0 and 8.0's
  `NpgsqlConnector`), and libpq's `prefer` doesn't check one either.
- **Metrics left out:** annotating the pods via `inheritedMetadata` also annotates the Services,
  and the Prometheus chart's `kubernetes-service-endpoints` job would scrape the same metrics two
  or three times over. A scrape job on the `cnpg.io/cluster` label is the clean way; not done yet.
- **Shutdown:** `smartShutdownTimeout: 15` (default 180 s): the apps' pooled connections keep a
  smart shutdown waiting, the same problem the Bitnami release solved with its `preStop` hook.

## 2026-11-12 — CloudNativePG: the switch-over (PRs #204, C1, C2)

To understand this, read [configuration/postgresql-cluster.yaml](configuration/postgresql-cluster.yaml),
[infrastructure/postgresql/](infrastructure/postgresql/) and the plan's "Changed while building" and
"Left to do" ([docs/cloudnativepg-migration-plan.md](docs/cloudnativepg-migration-plan.md)).

PostgreSQL now runs on CloudNativePG. The 18 apps that use it were down from 09:45 to 10:23 UTC (38
minutes; the plan said 15–30).

- **The order:**
  1. 09:45 Suspended the `apps` Kustomization and scaled the 18 apps to 0; no client connections were
     left. A fresh `pg_dumpall` followed.
  2. 09:50 PR B: the Cluster and its import. The rehearsal was still running alongside, with no
     errors through 16 of its 22 databases.
  3. 10:03 #204: `fsGroupChangePolicy: OnRootMismatch`, merged while the import ran.
  4. 10:17 The Cluster was healthy. I set `spacetraders_ro`'s `default_transaction_read_only = on`
     again and compared the two servers.
  5. 10:19 C1: Bitnami removed.
  6. 10:21 C2: the ExternalName and .232.
  7. 10:22 Resumed `apps`.
- **The comparison (old server vs new, fingerprint script):** per database, the owner, locale and
  rights; per role, the attributes and SCRAM password hash; per table, owner, rights and an exact
  `count(*)`; sequences' `last_value`; constraints, functions and triggers. Everything matched,
  except:
  - the eight left-out databases and the `chaptarr` role;
  - CNPG's own `cnpg_metrics_exporter` role;
  - `spacetraders.public.stored_credentials`, whose rights are written differently (an explicit
    owner-only ACL vs the default) but are identical in effect (`has_table_privilege`:
    `spacetraders_ro` can't read it on either).
- **Gotcha: fsGroup on NFS, again.** The rehearsal's first pod start spent 10+ minutes in volume
  setup: with CNPG's default `fsGroupChangePolicy` (`Always`) the kubelet re-applies group 26 to
  every file over NFS, the same problem the Bitnami server had (2026-09-26). Fixed with
  `spec.podSecurityContext` (CNPG's defaults plus `OnRootMismatch`); the real Cluster's first start
  then took seconds. A pod stuck in volume setup also can't be deleted until the kubelet finishes it.
- **Gotcha: Helm's uninstall and the stale finalizer.** The old `postgresql` Service kept
  `service.kubernetes.io/load-balancer-cleanup` (left by the disabled ServiceLB), which also held up
  the HelmRelease's deletion. Removed by hand, as planned; the Service and HelmRelease went within
  seconds and MetalLB gave `postgres-lan` .232 straight away.
- **Gotcha: the backup file name is the date.** A test run of the backup after the switch would have
  overwritten the morning's final Bitnami dump (`postgres-2026-11-12.sql.gz`). It was copied first to
  `bitnami-final-2026-11-12.sql.gz`, which the rotation doesn't match.
- **Checked after the switch:**
  - Logins as `postgres` with the old password, through `postgresql.flux-system` and through .232,
    over TLS. .232:5432 also answers from the LAN.
  - All 18 apps Ready within a minute, every client connection on TLS, and no database errors in
    their logs. adventureengine's health check timed out once on its first connection (TLS
    handshake on a cold start) and has been healthy since.
  - Every Kustomization and HelmRelease Ready; the 74 public routes answer as before.
  - A manual backup run against the new server: complete, 22.9 MB.
  - No Grafana alert firing.
- **Left behind on purpose:** the old data claim `postgresql-data-qnap` and the final Bitnami dump
  (both for a rollback), and the `postgresql-admin-secret` OnePasswordItem in `flux-system` (the
  backup reads it). The rehearsal namespace is deleted.

## 2026-11-12 — Alloy: blank out passwords before Loki

To understand this, read the `stage.replace` block in
[infrastructure/monitoring/alloy-release.yaml](infrastructure/monitoring/alloy-release.yaml).

- **What was wrong:** Sonarr prints its database connection string, password included, to the
  console at every start (`MigrationController: *** Migrating Database=sonarr-main;...;Password=...`).
  Alloy shipped it to Loki, which keeps logs 31 days: 13 lines over the last 30.
- **Why only Sonarr:** all the Servarr apps have the same cleansing rules (`CleanseLogMessage`), but
  Sonarr v4 doesn't apply them to the console: its console target uses the plain layout, while its
  log file and log database are cleansed. Radarr and Prowlarr use `CleansingConsoleLogLayout`.
  Sonarr fixed it in February 2025 (commit 609e964, "Cleanse console log messages"), but only on
  `develop`, which is v5 (pre-release only); every v4 release up to 4.0.20 still has the old
  console. Grafana also logs `GF_SECURITY_ADMIN_PASSWORD=`, but masked with asterisks.
- **The change:** a `stage.replace` in Alloy's `loki.process` replaces the value of any
  `password=`/`pwd=` (case-insensitive) with `(removed)`, for every pod. It's a safety net, not
  only for Sonarr.
- **Not changed:** the Sonarr password wasn't rotated (the user's call: it's only reachable inside
  the cluster). The 13 old lines stay in Loki until retention drops them; the container's own log
  files on the node rotate on their own.
- **Checked:** `alloy fmt` on the rendered config (in the running Alloy pod). After the merge, a
  Sonarr restart's migration line arrives in Loki as `Password=(removed)`.

## 2026-11-12 — 1Password Connect chart 2.4.1 → 2.4.x (2.4.3)

- **What:** Connect 1.8.2 → 1.8.4 and the 1Password operator 1.12.0 → 1.12.1. Both chart releases
  are security-only (CVEs in the images); the chart diff is otherwise just image names gaining a
  `docker.io/` prefix. No values changed.
- **The range:** the chart was pinned to exactly `2.4.1`, with no reason recorded; every other
  chart follows an `x` range. `2.4.x` lets Flux take the next security patch by itself.
- **After the merge:** the `connect` HelmRelease Ready on 2.4.3, the Connect and operator pods
  running the new images, and a OnePasswordItem still syncing (e.g. `postgresql-superuser`).

## 2026-11-12 — Traefik chart 41.x → 42.x (Traefik 3.7.14 → 3.7.17)

To understand this, read the v42.0.0 release notes of traefik/traefik-helm-chart.

- **Breaking changes in 42.0.0, none of which apply:** Kubernetes 1.30+ required (we run 1.37);
  Traefik Hub's Secret write rights scoped to its namespace; Hub transparency-log witness defaults.
  We don't use Hub.
- **Checked by rendering 41.7.1 and 42.3.2 with our values** (`helm template`, kube 1.37.2):
  the only differences are the image (3.7.14 → 3.7.17) and a new `app.kubernetes.io/version`
  label on object metadata and the pod template. It isn't in the Deployment's selector, which
  can't change on an existing Deployment.
- **CRDs** (`install/upgrade.crds: CreateReplace`): 42.3.2's `traefik.io` CRDs only add fields
  (for Traefik 3.8); the only removed lines are descriptions and documentation links.
- **After the merge:** both Traefik pods roll one at a time (maxUnavailable 0, PDB 1), the
  HelmRelease is Ready on 42.3.2, and the 74 public routes answer as before.

## 2026-11-12 — kured chart 5.x → 6.x (kured 1.22.1 → 1.23.0)

- **The breaking change in 6.0.0** (chart README, "From 5.x to 6.x"): `serviceAccount.extraAnnotations`
  now go into the ServiceAccount's annotations instead of its labels. We don't set it.
- **kured 1.23.0:** dependency updates only (Kubernetes client 0.36, Alpine 3.24, goreleaser). It's
  "untested" on Kubernetes 1.37, one minor above its client, as 1.22.1 was too.
- **Rendered 5.12.1 against 6.1.0 with our values:** only the image and an empty `annotations:` on the
  ServiceAccount differ. The arguments (02:00–05:00 UTC window, 5m period, 15m lock-release delay,
  the PreferNoSchedule taint, 30m drain timeout) are unchanged.
- **After the merge:** the DaemonSet rolls one pod per node; all three Ready on 1.23.0. kured only
  reboots inside its window, so nothing reboots now.

## 2026-11-12 — Loki: to the community chart (6.55.0 → 21.x, Loki 3.6.7 → 3.7.9)

To understand this, read [infrastructure/monitoring/loki-release.yaml](infrastructure/monitoring/loki-release.yaml)
and the "Upgrading" section of the community chart's README (grafana-community/helm-charts,
`charts/loki`).

- **Why not grafana/loki 7.x:** since 2026-03-16 the chart in grafana/helm-charts is maintained
  for Grafana Enterprise Logs only. The open-source chart was forked at 6.55.0, the version we ran,
  into grafana-community/helm-charts (where the Grafana chart already comes from), and bumps its
  major for every breaking change: 7 to 21 since March.
- **The breaking changes from 6.x to 21.x, checked one by one** (README "Upgrading", and Loki's own
  guide `upgrade-helm-to-community.md`): PSP and old APIs removed (7); Enterprise removed (8);
  self-monitoring removed (9); index-gateway, read-target, ephemeral-volume, registry, Cilium,
  canary, MinIO, monitoring-mixin, headless-annotation and rollout-operator changes (10–21). None
  touch our values. Two did need a look:
  - `SingleBinary` was renamed `Monolithic` (12); the old name still works, but the values now say
    `Monolithic`. The settings stay under `singleBinary`.
  - The values schema rejects unknown top-level keys (20): ours all render.
- **Rendered 6.55.0 against 21.2.1 with our values** (`helm template`, kube 1.37.2):
  - The StatefulSet's fixed fields are unchanged: selector, `serviceName` (`grafana-loki-headless`),
    `podManagementPolicy` and the volume template (10Gi `qnap-nfs`). No recreate needed.
  - The old chart set `persistentVolumeClaimRetentionPolicy: Delete/Delete`, which would have
    deleted Loki's data volume along with the StatefulSet; the new one leaves the default (Retain).
  - The headless Service is now named `grafana-loki-headless`, matching the StatefulSet's
    `serviceName` (the old chart named it `loki-headless`), and the runtime ConfigMap
    `grafana-loki-runtime`. Nothing else refers to either.
  - Pod: Loki 3.7.9, a liveness probe on `/loki/api/v1/status/buildinfo` (10 failures × 30 s),
    seccomp `RuntimeDefault`, `GOGC=80`, and the rules sidecar 2.5.0 → 2.14.3.
  - Config: the write-ahead log flushes on shutdown, plus timeout, gRPC and memberlist defaults.
- **`abort_if_cluster_join_fails: false`:** the new chart sets it to `true`. dskit runs the join
  after the memberlist service is up, so the pod can become Ready and find itself, but with one
  instance there is no cluster to join and no reason to risk a crash loop on it.
- **`upgrade.force` removed:** added on 2026-04-24 for the switch to a claim, never removed. A forced
  upgrade replaces whole objects, which is an avoidable risk with two renamed objects.
- **Loki 3.7's breaking changes** (the new query engine's scheduling; parsed labels no longer
  override structured metadata) don't affect us: Alloy sends no structured metadata.
- **Not touched:** `grafana-loki-gateway` (Deployment, Service, ConfigMap) from the first install
  on 2026-06-18. Neither of Helm's release records lists it, so no chart version will remove it;
  nothing uses it (Grafana and Alloy use `grafana-loki:3100`). It needs deleting by hand.
- **After the merge:** the HelmRelease Ready on 21.x, `grafana-loki-0` running 3.7.9, new log lines
  arriving (Alloy retries while Loki restarts), and the old 31 days still queryable.

## 2026-11-12 — The orphaned Loki gateway, deleted by hand

- **What:** the Deployment, Service and ConfigMap `grafana-loki-gateway` in `monitoring`, from
  Loki's first install on 2026-06-18 (see the Loki entry above). Neither Helm release record listed
  them, so no chart upgrade would ever remove them.
- **Checked first:** nothing referred to it (no HTTPRoute, no ExternalName; Grafana and Alloy use
  `grafana-loki:3100`), and its nginx access log for the last 4 days held only health probes.
- **Deleted** with `kubectl delete` (the ReplicaSet, pod and EndpointSlice went with them). A
  `grafana-loki` HelmRelease reconcile afterwards didn't bring them back; Loki kept ingesting and
  Alloy logged no push errors.

## 2026-11-12 — Pruned unused container images on the nodes

- **Why:** root disks were at 80% (gembernode-01) and 81% (-03); the kubelet only garbage-collects
  images above 85%, and every deploy with a new tag leaves the old image behind (as in September).
- **How, without SSH:** a `kubectl debug node/<node> --profile=sysadmin --image=busybox:1.37` pod per
  node, running `chroot /host /usr/local/bin/k3s crictl --timeout 120s rmi --prune` (as root, so
  no sudo or password). One node at a time, checking its pods after each; the debug pods (in
  `default`) were deleted afterwards. `--prune` only removes images no running container uses;
  anything removed is pulled again when next needed (CronJobs, a pod moving node).
- **Gotcha:** from Git Bash, set `MSYS_NO_PATHCONV=1`, or `/host` becomes `C:/Program Files/Git/host`
  and the chroot fails (nothing runs on the node; the first attempt did exactly that).
- **Result:**

  | Node | Before | After | Images |
  |---|---|---|---|
  | gembernode-01 | 80% (44 GB) | 45% (25 GB) | 224 → 37 |
  | gembernode-02 | 58% (31 GB) | 31% (17 GB) | 125 → 30 |
  | gembernode-03 | 81% (44 GB) | 47% (25 GB) | 157 → 43 |

  About 52 GB freed in total. Every pod stayed up.

## 2026-11-12 — Home Assistant, phase 1 (apps/home-assistant)

- **Why:** local control of the Calex (Tuya) lamps and standby monitoring of the Itho boiler. The
  plan is [docs/home-assistant-plan.md](docs/home-assistant-plan.md) (phases 0–6, decisions D1–D4).
  To understand this change, read that plan's "Decided" and "Changed while building", then
  `apps/home-assistant/deployment.yaml` and its README.
- **Decided (the user):** LAN and Tailscale only, at `https://homeassistant.lan.gemberkoekje.nl`
  through Caddy; gembernode-01, which kept the most free memory over the past week (never below
  ~2.3 GiB, against ~2.1 and ~1.5 GiB) and had the least CPU load; the recorder on the shared
  PostgreSQL. The lamps have DHCP reservations on 192.168.1.50–.59.
- **What:** namespace `home-automation` (pod security `privileged`: hostNetwork, for discovery),
  the Deployment with two init containers (`wait-for-postgres`; `prepare-config`, which creates
  the files `configuration.yaml` includes and installs HACS, pinned by version and sha256), a
  ClusterIP Service, `configuration.yaml` as a read-only ConfigMap mount, PVCs
  `homeassistant-config` (local-path) and `homeassistant-backups` (NFS, at `/config/backups`), a
  Caddy block and a link on the LAN start page.
- **Gotchas:**
  - Caddy reaches the pod through the Service, whose endpoint is the node's address. From a Caddy
    pod on another node the request arrives from that node's address (flannel masquerades pod
    traffic to non-pod addresses), so `trusted_proxies` lists the three nodes as well as
    `10.42.0.0/16`. A missing one shows as 400 on every page and "untrusted proxy <ip>" in the log.
  - HA Container writes its backups to `/config/backups`, whatever the plan said; that's where the
    NFS volume is mounted.
  - HA only creates `automations.yaml`, `scripts.yaml` and `scenes.yaml` when it writes
    `configuration.yaml` itself. With ours from Git they would be missing, and the includes would
    fail.
  - HACS 2 appears in the sidebar only after it is added as an integration (GitHub login).
  - `scripts/validate.py` read every `.yaml` file with a loader that rejects unknown tags, so
    `configuration.yaml`'s `!include` failed CI. Files a `configMapGenerator` reads are now parsed
    like YAML inside ConfigMaps: app tags allowed, syntax and duplicate keys still checked.
- **Tested** locally in Docker, not yet on the cluster: HA 2026.11.1 with this
  `configuration.yaml` read-only and a PostgreSQL 18 recorder (the database made by
  `create-database.sql`) started in 6 s, with the 13 recorder tables created and nothing logged at
  warning or above. `/manifest.json` answered 200 before onboarding, and `/` a 302 to onboarding.
  `prepare-config.py` skipped a zip with the wrong checksum, installed HACS 2.0.5, then left it
  alone. An `X-Forwarded-For` header from an untrusted address got 400.
- **Not checked:** host ports 8123 and 5353 on gembernode-01 itself (only that no pod uses them).
  A clash would show as HA failing to start.
- **Before merging:** the database and the 1Password item `homeassistant-secrets` (README).
- **Deployed** (#214, merged 14:15Z; the user made the database and the item first). The pod was
  1/1 on gembernode-01 about 80 seconds after it was created, with both PVCs Bound. The 1Password
  field arrived with the right key, `RECORDER_DB_URL`. `prepare-config` created the three files
  and installed HACS 2.0.5. Checks:
  - Six requests through Caddy, whose pods ran on gembernode-01 and -03, all got 302 to onboarding
    (and 200 on `/manifest.json`), and HA logged no "untrusted proxy". So `trusted_proxies` covers
    both paths.
  - `http://192.168.1.201:8123` answers too, and the LAN start page has the link.
  - The recorder's 13 tables are in the `homeassistant` database, with rows coming in.
  - The only error logged is habluetooth's "Missing required permissions for Bluetooth management".
    It's harmless: nothing in the plan uses Bluetooth. NET_ADMIN would silence it if a Bluetooth
    device is ever added.
  - Ports 8123 and 5353 caused no trouble after all.
  - Onboarding (phase 2) is left to the user.
- **HACS is built in now; the install was dropped.** After onboarding, the user couldn't find
  "HACS" under Add integration. Since 2026.11.0 HACS ships with Home Assistant as the
  **Marketplace** (Dutch UI: Marktplaats, under Settings), and its config entry set itself up on the
  first start. The loader blocks the custom `hacs` integration (`BLOCKED_CUSTOM_INTEGRATIONS`,
  `replaced_by="marketplace"`). That is logged only at info level, so the log showed nothing. The
  Marketplace also deletes `custom_components/hacs` itself once it has its own repositories file.
  So `prepare-config.py` now only creates the included files: left in, its HACS step would have
  reinstalled the folder after every such delete. The 2.0.5 install from phase 1 is left for the
  Marketplace to delete. Browsing and installing need no GitHub account; custom repositories (the
  Itho integration, phase 4) need the GitHub connection (Marktplaats → Reconfigure).

## 2026-11-12 — Home Assistant, phases 2 and 3 done (docs only)

- **What:** the user finished onboarding and the lamps; [docs/home-assistant-plan.md](docs/home-assistant-plan.md)
  now marks phases 1–3 done, with a table of the ten lamps (address, Tuya protocol, Tuya Local
  device type). It also records the phase 4 pick: `mjhagen/Itho-Daalderop-GES-HA`, 14 commits ahead
  of Rien-R's original, with the device-mode fix phase 5 needs. Its README's install URL redirects to
  the original, so the plan names the fork's own URL.
- **Checked** in HA's storage: URLs set, daily encrypted backups keeping 3 (the first on the NAS),
  the Companion app registered, ten `tuya_local` entries on .50–.59, all in areas. LocalTuya is gone,
  and so is `custom_components/hacs`: the Marketplace deleted it, as expected. The Itho integration
  (mjhagen, 1.5.0) is installed but not added yet.
- **#215 rolled out** at ~15:00Z. The new pod's `prepare-config` printed nothing (all three files
  existed), HA started cleanly, and Caddy answers.
- **Phase 4 logged in** (the first try failed with "Invalid flow specified": #215's restart at 15:00Z
  dropped the setup dialog, which lives in memory only). The values match the app and the display.
  Three gaps in the integration, recorded in the plan's phase 4:
  - boiler content % is always 0, in Itho's own app too;
  - the schedule sensors drop the API's seconds-after-midnight keys and say "No schedule";
  - the `water_heater` platform (the measured temperature) is never loaded.
- **D5:** the boiler normally runs Klokprogramma, at 65 °C for 10:00–10:30 and 21:00–21:30. Phase 5
  recovers to that mode, and its content-% heuristic is dropped.

## 2026-11-14 — SpaceTraders API: memory limit 2Gi → 3Gi

To understand this, read the `resources` block of the `spacetraders-api` container in
[apps/spacetraders/deployment-api.yaml](apps/spacetraders/deployment-api.yaml).

- **What went wrong:** the deploy of `36157c42` (#221) started at 13:22:36Z, and the container was
  OOM-killed at its 2Gi limit twice while it started: at about 13:24:57Z and at 13:29:27Z (exit 137,
  `OOMKilled` in the container's `lastState`). The third start, at 13:29:40Z, held. The bot did no
  useful work until about 13:38Z.
- **Why now:** the fleet grew from about 200 to 460 ships overnight. In normal running the pod uses
  0.85–1.7 GiB (1,681 MiB at 12:42Z, before the deploy), and the .NET heap swings from about 130 MB
  to 1.27 GB within a minute: allocation bursts, not a leak (gen2 stayed at 70–150 MiB overnight).
  The 2026-11-13 restart, at about 200 ships, peaked near 1.5 GiB. The 2026-10-06 note's "about
  0.8 GiB and flat" no longer holds.
- **The change:** the memory limit goes to 3Gi, so a start has room. The request stays 512Mi.
  .NET's default heap limit in a container is 75% of the limit, so the heap may now reach about
  2.25 GiB.
- **Not changed:** the bursts themselves; finding them is the SpaceTraders repo's job (to be logged there as B91).
  gembernode-02, where the pod runs, was at 81% memory (6.4 of 7.7 GiB): a 3 GiB start there
  leaves the node tight.
- **To check after the merge:** the pod restarts once (Recreate) and starts without an OOM kill
  (restarts 0); the limit reads 3Gi.

## 2026-11-15 — Home Assistant: our own Tuya Local definition for the Joula dishwasher

To understand this, read [apps/home-assistant/tuya-local/joula_diamond_dishwasher.yaml](apps/home-assistant/tuya-local/joula_diamond_dishwasher.yaml)
and the `install_tuya_local_definitions` step in
[apps/home-assistant/prepare-config.py](apps/home-assistant/prepare-config.py).

- **Why:** the user's Joula "Diamond" mini dishwasher (Tuya, Smart Life app; product id
  `ge7uqcphecrspln7`, 192.168.1.60, protocol 3.5) has no Tuya Local definition. The nearest one,
  BlitzHome BH-CDW1, matched 23%: power and start/pause worked, the program select couldn't read
  Joula's names, and status and remaining time were missing.
- **How it was mapped** (2026-11-15, debug logging on Tuya Local, the user at the machine):
  - every program button in turn;
  - a Fruit run with a pause halfway;
  - Self-clean followed by a forced stop;
  - Lock held for 30 s, and Delay.

  | Value | Meaning | What showed it |
  |---|---|---|
  | 1 | power | |
  | 2 | running (on) / paused (off) | your pause; the machine's own pause at the water check, with 18 = 1 |
  | 6 | program | `biaozhunxi69` Normal, `jienengxi68` ECO, `kuaishuxi29` Quick, `qianglixi89` Strong, `bolixi50` Glass, `guoshuxi19` Fruit, `zhiqingjie79` Self-clean |
  | 7 | status | `standby`, `cleaning`, `paishui` (draining, after a forced stop), `done` |
  | 9 | minutes | the program's length when idle, the remaining time when running; matches the manual |
  | 10 | stage | `yuxi` pre-wash → `zhuxi` main wash → `piaoxi` rinse |
  | 11 | water temperature, °C | |
  | 18 | problem bitfield | 1 = no water at the start check |
  | 19 | child lock | the Casdon definition uses the same value |

  Not reported, or not understood, and left out:
  - Delay (no value changed);
  - Dry (no value changed);
  - 13, 14, 16 and 17, which appeared at the end of a run (3, 1, 3, 1): counters or usage, unclear;
  - 15 (always `D4`) and 20 (always off).
- **Gotchas:**
  - `done` lasts about 10 seconds: then the machine switches itself off and the status returns
    to `standby`. It's pushed at once, so a state trigger on `done` still catches it.
  - Tuya Local offers a sensor's mapped strings to HA as enum options. A sensor with a string
    mapping but no `class: enum` fails to load ("providing enum options, but is missing the enum
    device class"). An enum sensor would also fail on a value outside its list. So status and stage
    are enums with a catch-all mapping entry (`value: other`, no `dps_val`), plus a second dps entry
    `raw_value` that keeps the device's own word as an attribute. A drying phase in a full program
    may show up there.
  - Tuya Local can't change an existing device's type: the device was removed and added again.
  - It only reads definitions from its own `devices` folder, which a Marketplace update replaces.
    So the file lives in Git (`tuya-local/`, ConfigMap `homeassistant-tuya-local-devices`), and
    `prepare-config` copies it in on every start. An update needs a restart, so it's back before
    Tuya Local loads.
- **Tested:**
  - Tuya Local's own loader in the pod accepted the file: 11 entities, match 101 with the product
    id, 60 without (BlitzHome: 20).
  - After the re-add, every entity read right (status standby, stage pre-wash, program eco,
    68 min, 27 °C, unlocked, no problem).
  - `prepare-config.py` ran locally against a pretend volume: it skipped while Tuya Local was
    missing, installed the file, then left it alone. It replaced a stale copy, and ignored a
    ConfigMap's hidden folder and Tuya Local's own files.
  - Client-side `--validate=strict` and validate.py's syntax step passed.
- **Already live by hand:** the same definition (without the header comment) was copied into the
  pod on 2026-11-15. The first start after this merge replaces it with the Git copy.

## 2026-11-17 — PostgreSQL: no PodDisruptionBudget, so kured can drain its node

To understand this, read the `enablePDB` line in
[configuration/postgresql-cluster.yaml](configuration/postgresql-cluster.yaml).

- **What went wrong:** the night of 2026-11-17 sent eight "Pod stuck Pending" emails and rebooted no
  node. All three nodes have `/var/run/reboot-required`. kured took the lock for gembernode-01 at
  02:01Z and drained it, but `postgresql/postgres-1` couldn't be evicted: CNPG's PDB
  `postgres-primary` (minAvailable 1) allows no disruption with one instance. The drain hit its 30m
  timeout, kured waited out the 15m lock release delay, uncordoned, and started again: at 02:01,
  02:46, 03:31 and 04:16Z, until the window closed. gembernode-01 was uncordoned at 05:01Z.
- **The Pending pods:** every drain evicted Home Assistant (`nodeSelector` gembernode-01) and
  Maintainerr (its `local-path` volume is on gembernode-01). Their new pods could only go back to the
  cordoned node, so each sat Pending for 44 minutes: four pods of each, and both apps were down
  02:02–05:01Z. The 02:30Z `sqlite-backup-maintainerr` job was Pending 14 minutes, just under the
  alert.
- **Why now:** the first kured run since the switch to CloudNativePG (2026-11-12). The Bitnami
  StatefulSet had no PDB, so its pod was simply evicted.
- **The change:** `enablePDB: false`, as CNPG advises for a cluster that isn't highly available.
  The operator deletes `postgres-primary`. With the data on `qnap-nfs` the volume has no node
  affinity, so an evicted instance starts again on another node with the same volume. PostgreSQL is
  down for that move, as it was with Bitnami (the 2026-09-26 table: about 7 minutes then).
- **Not changed:** Home Assistant and Maintainerr still stop while gembernode-01 reboots; a plain
  reboot keeps them Pending a few minutes, well under the alert's 15.
- **Checked:** a server-side dry run accepted the Cluster with `enablePDB: false` (the live CRD has
  the field).
- **To check after the merge:** `kubectl get pdb -n postgresql` lists nothing. The next night all
  three nodes reboot one by one (`node_boot_time_seconds` changes), `postgres-1` comes back on
  another node, and no "Pod stuck Pending" email arrives.

## 2026-11-17 — ltr-hud: the Limit Theory Redux HUD mocks on ltr-hud.gemberkoekje.nl

To understand this, read [apps/ltr-hud/deployment.yaml](apps/ltr-hud/deployment.yaml) (its header
and the Caddyfile), then [ingress/ltr-hud-route.yaml](ingress/ltr-hud-route.yaml).

- **Why:** two interactive HUD mocks for Limit Theory Redux (a ship hologram panel and the whole
  in-flight HUD), to show the other developers without a claude.ai share. Public, like the other
  apps: `ltr-hud.gemberkoekje.nl` and `gemberkoekje.nl/ltr-hud`.
- **How:** Caddy (the healthcheck's image) serves `/srv` from an NFS volume
  (`infrastructure/pvcs/ltr-hud.yaml`). The pages aren't in Git: they are 0.4 and 1.2 MB of
  self-contained HTML with inlined images and meshes (the larger one is over a ConfigMap's 1 MiB),
  and they change often. They're copied in with `kubectl cp` from the Limit Theory working folder,
  so a new mock needs no pull request here.
- **Decisions:** one replica with `Recreate` (ReadWriteOnce volume). `Cache-Control: no-cache` so
  an update shows on the next load (Caddy sends ETags). The bare-domain route passes `/ltr-hud` as
  is; the Caddyfile strips it (`handle_path`) and adds the slash to a bare `/ltr-hud`, so the index
  page's relative links work on both addresses.
- **New listener:** `https-ltr-hud` on the public Gateway, and `ltr-hud` in
  `https-gemberkoekje-nl`'s allowedRoutes. cert-manager issues `ltr-hud-tls` by itself.

## 2026-11-17 — Home Assistant: the `http:` block leaves configuration.yaml

To understand this, read "HTTP server settings" in
[apps/home-assistant/README.md](apps/home-assistant/README.md).

- **Why:** a repair warning in Home Assistant, "HTTP YAML configuration is ignored after migration",
  breaking in 2027.2.0. Since 2026.11 the `http` integration keeps its settings in `.storage/http`,
  set under Settings → System → Network.
- **How it works** (read in the 2026.11.1 source, `components/http/config.py`): the first start with
  an `http:` block imports it once and marks the import done. From then on the block is only read
  to raise this warning; removing it changes nothing at runtime, and the next start clears the
  warning. The import stores the YAML as a *pending* trial config, which an admin has to confirm
  within 5 minutes or Home Assistant restarts on the previous one (here: the defaults, which trust
  no proxy). Our import ran on the first start, 2026-11-12, before onboarding.
- **The change:** the block is gone from `configuration.yaml`; its values and the reasons for them
  (the three nodes plus the pod network as trusted proxies; IP bans after 5 failed logins) moved to
  the README, with how to set them on a fresh install (onboard at http://192.168.1.201:8123 first:
  through Caddy every page answers 400 until they are set).
- **Not checked:** what the live `.storage/http` holds; this session has no cluster access. Whether
  the trial was confirmed shows in one request: if https://homeassistant.lan.gemberkoekje.nl loads,
  the proxy settings are live; a 400 means the trial was reverted and the values need entering in
  the UI. The IP ban and login threshold show only on the Network page.

## 2026-11-18 — Home Assistant and monitoring: Prometheus reads it, Grafana's alerts reach it

To understand this, read "Monitoring" in [apps/home-assistant/README.md](apps/home-assistant/README.md),
then `prometheus:` and `automation git:` in
[apps/home-assistant/configuration.yaml](apps/home-assistant/configuration.yaml).

- **Why:** the user wants Home Assistant's devices (the router, through UPnP, so far) next to the
  cluster in Grafana, without knowing yet what to graph, and Grafana's alerts on the phone through
  Home Assistant.
- **What:**
  - Home Assistant's Prometheus integration, scraped by a new Prometheus job `homeassistant` through
    the Service, with the long-lived token of a non-admin Home Assistant user `prometheus`, mounted
    from the new 1Password item `homeassistant-monitoring`. A generic dashboard "Home Assistant":
    one graph per metric (a repeated panel over a metric picker), so new devices show up by
    themselves, plus scrape status and unavailable entities. An alert when Prometheus hasn't read
    Home Assistant for 15 minutes.
  - A webhook integration on the existing contact point Email, so every alert also goes to Home
    Assistant. The automation "Grafana alerts", in `configuration.yaml` under a labelled
    `automation git:` key (read-only in the UI, next to the UI's `automations.yaml`), makes a
    notification per alert, pushes it to every phone and clears or replaces both when it resolves.
    The webhook ID is the item's second field, `GRAFANA_WEBHOOK_ID`, read by both Grafana and Home
    Assistant (the item is in both namespaces).
  - Everything reads the item optionally (`optional: true` on the secret mount and the env vars,
    and a placeholder default in `!env_var`), so the change can merge before the item exists.
- **Gotchas:**
  - **Grafana 13 refuses to start when a rule has `__dashboardUid__` without `__panelId__`**
    ("both annotations ... must be specified", provisioning fails, and with it Grafana). Found in
    the local test; the new rule names panel 1.
  - **Grafana fills environment variables into contact point settings** (`$__env{...}`, `$VAR`;
    escape a literal `$` as `$$`), **not into rule annotations or queries**, which it provisions raw.
    So the existing rules' `$labels`/`${1}` are fine, and the webhook URL can carry the secret ID.
  - **`continue_on_error` doesn't cover a missing action:** `notify.mobile_app_<phone>` with a
    wrong phone name stopped the whole loop. `notify.notify` is the mobile app integration's own
    action (its notify platform is loaded without a name) and sends to every registered phone when
    given no target; it exists whenever the mobile app integration loads (`default_config`).
  - **Unavailable entities stay in the export with `homeassistant_entity_available` 0**; only
    their state metrics go. Some domains are "unknown" until first used (button, event, scene,
    conversation, notify, tts, stt), so the dashboard leaves them out of "Unavailable or unknown".
  - A wrong token is a failed login in Home Assistant (`ban.py` counts every 401), so five in a row
    ban Prometheus's address with the user's threshold of 5.
- **Tested** locally in Docker, not on the cluster: Home Assistant 2026.11.1 with this
  `configuration.yaml`, Prometheus v3.16.0 with the job exactly as `extraScrapeConfigs` renders it,
  and Grafana 13.3.1 (what chart 14.x resolves to now) provisioned with this repo's alerting
  ConfigMap, the new dashboard and a test-only rule on an `input_boolean`. The full loop ran: the
  toggle on → Prometheus → Grafana alert → webhook → a notification in Home Assistant with summary,
  description and a Grafana link; the toggle off → resolved → dismissed. Also: the non-admin user's
  long-lived token reads `/api/prometheus` (92 series); Grafana interpolated the webhook URL; real
  alerts from the existing rules (a Loki DatasourceError) arrived the same way; Grafana's contact
  point Test button (on the provisioned contact point) produced "TestAlert"; a failing email
  integration didn't stop the webhook; without `GRAFANA_WEBHOOK_ID` Home Assistant still starts and
  Grafana's post to the empty ID gets 404; the dashboard rendered with the picker, the repeated
  graphs and the unavailable table (screenshot). Not testable here: the push to a real phone, and the
  ban itself (the test Home Assistant had no login threshold; the 401s were logged as invalid
  authentication).
- **Before or after merging:** the user, the token, the webhook ID and the 1Password item (README,
  "Setting it up"), then restart Home Assistant and Grafana.

## 2026-11-18 — kasboek: a LAN-only budgeting app

To understand this, read [apps/kasboek/README.md](apps/kasboek/README.md), then the kasboek block in
[infrastructure/lan-proxy/Caddyfile](infrastructure/lan-proxy/Caddyfile).

- **Why:** Kasboek is the user's personal budgeting app (ASN bank account, ASN VISA card, PayPal).
  It holds bank data, so it is LAN and Tailscale only: `https://kasboek.lan.gemberkoekje.nl`
  through Caddy, like Zeef's UIs, and deliberately no Gateway listener or HTTPRoute.
- **How:** namespace `kasboek` (pod security baseline), one pod (`Recreate`) on the shared
  PostgreSQL with its own database and role, a ClusterIP Service that only Caddy uses, and the
  1Password item `kasboek-secrets` (connection string + sign-in password). The image comes from the
  private repo Gemberkoekje/Kasboek; `ghcr-login` (mirrored by Reflector) can pull it. The app has
  its own password sign-in on top of the LAN-only name, because every tailnet guest can reach
  `*.lan` names.
- **Backups:** nothing new: the nightly `pg_dumpall` covers the new database.
- **Images check:** the package is private to another repository, so `check_images.py` can only
  warn that it can't see it; the workflow's token has no access to it.
- **Before merging:** the user creates the role and database and the 1Password item (README,
  "Before the first deploy"). Without the item the pod waits in `CreateContainerConfigError`.

## 2026-11-20 — kasboek: the bank link through Enable Banking (optional fields)

To understand this, read the "The bank link" section of [apps/kasboek/README.md](apps/kasboek/README.md).

- **Why:** Kasboek's phase 5 (in the private Kasboek repo, PLAN.md and NOTES.md there) reads the
  ASN payment account through Enable Banking instead of only from downloaded CAMT.053 files. This
  first step is the consent and a trial pull that compares the bank's lines with the imported ones.
- **How:** two more `secretKeyRef`s from `kasboek-secrets`, `EnableBanking__ApplicationId` and
  `EnableBanking__PrivateKey`, both `optional: true`, so the pod starts without them.
- **Network:** outbound only, to `api.enablebanking.com` (no NetworkPolicy here limits egress). The
  redirect after the bank's consent goes to `https://kasboek.lan.gemberkoekje.nl/Bank/Terug`; the
  browser follows it on the LAN or Tailscale, so the app still has no Gateway listener or HTTPRoute.
- **Image:** not bumped here. The Kasboek change is on a branch; once it is on `main` and the
  workflow has pushed the image, bump the tag in `deployment.yaml` as usual.
- **Tested:** in the Kasboek repo (unit tests, and the app against a stand-in Enable Banking server).
  Here only the manifests changed; `scripts/validate.py` run locally.

## 2026-11-20 — kasboek: daily bank pull and the salary-month burndown (image bump)

- **Why:** Kasboek phase 5b (private Kasboek repo, NOTES.md there): the pod now pulls the ASN payment
  account through Enable Banking every day at 06:00 Amsterdam time, and the dashboard has a
  burndown from one salary to the next.
- **Cluster:** only the image tag; the outbound calls to `api.enablebanking.com` and the optional
  1Password fields were already in place (#252). No new route, volume or secret. The "bank link"
  section of the README says when the pod pulls.
- **After the rollout:** the first automatic pull runs about a minute after the new pod starts
  (`kubectl -n kasboek logs deploy/kasboek | grep "Bank opgehaald"`).

## 2026-11-20 — geneaducatie: a redesign mock on geneaducatie.gemberkoekje.nl

To understand this, read [apps/geneaducatie/deployment.yaml](apps/geneaducatie/deployment.yaml) (its
header), [apps/geneaducatie/kustomization.yaml](apps/geneaducatie/kustomization.yaml) and the
[Caddyfile](apps/geneaducatie/Caddyfile), then [ingress/geneaducatie-route.yaml](ingress/geneaducatie-route.yaml).

- **Why:** a clickable mock of a new geneaducatie.nl (larger text, text-size and read-aloud buttons, in
  the look of the NGV Academie pages), to show and discuss online. Public, like the other apps:
  `geneaducatie.gemberkoekje.nl` and `gemberkoekje.nl/geneaducatie`.
- **How:** set up like ltr-hud (Caddy, the same image and probes, the prefix stripped in the
  Caddyfile), but the page is in Git: one 42 KB HTML file, so a `configMapGenerator` makes it a
  ConfigMap together with the Caddyfile, as `infrastructure/lan-proxy` does. No NFS volume and no
  `kubectl cp`. The generated name carries a content hash, so a new version of the page rolls the
  pod by itself. Its source is `Geneaducatie/mock/` in Gemberkoekje/projects.
- **Decisions:** one replica (no volume, so the default rolling update keeps it up). The page and
  the Caddyfile are mounted separately from the one ConfigMap, so `/Caddyfile` isn't served.
  `noindex` both in the page and as an `X-Robots-Tag` header: a mock must not show up in search
  results next to the real geneaducatie.nl. `Cache-Control: no-cache`, as for ltr-hud.
- **New listener:** `https-geneaducatie` on the public Gateway, and `geneaducatie` in
  `https-gemberkoekje-nl`'s allowedRoutes. cert-manager issues `geneaducatie-tls` by itself. The
  name already resolves (the `*.gemberkoekje.nl` wildcard).
- **Checked:** `flux build kustomization --dry-run` of namespaces, infrastructure, apps and ingress,
  and the Deployment's two volumes point at the hashed ConfigMap name.
- **After the merge:** `https://geneaducatie.gemberkoekje.nl` and
  `https://gemberkoekje.nl/geneaducatie` show the mock (the certificate can take a minute or two),
  and `curl -I` shows `X-Robots-Tag: noindex, nofollow`.

## 2026-11-20 — geneaducatie: the mock in Verdana

- **Why:** the user asked for Verdana instead of Open Sans (NGV's font).
- **Change:** only `apps/geneaducatie/index.html`: Verdana (then Geneva, DejaVu Sans) and no more
  Google Fonts request; the header name is plain bold capitals, as Verdana has no narrow width. The
  ConfigMap's name changes with its content, so the pod rolls by itself.
- **After the merge:** the page shows in Verdana on Windows and Macs. Phones without Verdana use the
  fallback.

## 2026-11-20 — klaverjas: a design mock on klaverjas.gemberkoekje.nl

To understand this, read [apps/klaverjas/deployment.yaml](apps/klaverjas/deployment.yaml) (its header)
and the geneaducatie entry above: this is the same setup with another name.

- **Why:** a clickable mock of the Klaverjas app (entering a Monday evening's klaverjas scores,
  the standings, and the mail to the players), to show and discuss online. The plan is
  `Klaverjas/PLAN.md` in Gemberkoekje/projects. Public, at `klaverjas.gemberkoekje.nl` and
  `gemberkoekje.nl/klaverjas`.
- **How:** copied from geneaducatie. Caddy serves the page from a `configMapGenerator` ConfigMap
  (page plus Caddyfile, hashed name, so a new page rolls the pod). There's a `https-klaverjas`
  listener on the public Gateway, `klaverjas` is in `https-gemberkoekje-nl`'s allowedRoutes, and
  there's a `noindex` header plus meta tag.
- **Privacy:** the member names in the page are invented (the repositories are public). The numbers
  come from a real week's standings sheet, but nothing in them identifies anyone.
- **Later:** the real app will take over `klaverjas.gemberkoekje.nl`, and this Caddy app goes when it does.
- **After the merge:** both addresses show the mock (the certificate can take a minute or two), and
  `curl -I` shows `X-Robots-Tag: noindex, nofollow`.

## 2026-11-21 — klaverjas: mock version 2

- **Change:** only the page (`apps/klaverjas/index.html`) and a header line in `deployment.yaml`. The
  mock now follows the two workbooks the club uses today. It adds an "Avond voorbereiden" screen (who
  plays, sits out or is absent, the draw, the table plan, printing score cards), statuses on the
  entry screen (a slaper gets 1600 for the round sat out), substitutes kept in the member list, and
  evenings without play. The member names are still invented. The plan is `Klaverjas/PLAN.md` in
  Gemberkoekje/projects.
- **After the merge:** the ConfigMap's hashed name changes, so the pod rolls by itself.
  `https://klaverjas.gemberkoekje.nl` then shows "Avond voorbereiden" on the Avonden screen.

## 2026-11-21 — SpaceTraders: one alert per ship anomaly, and 3 cores

To understand this, read the `spacetraders-ship-anomalies` rule (and the comment above it) in
[infrastructure/monitoring/grafana-alerting-provisioning.yaml](infrastructure/monitoring/grafana-alerting-provisioning.yaml),
then the `resources` block of the `spacetraders-api` container in
[apps/spacetraders/deployment-api.yaml](apps/spacetraders/deployment-api.yaml).

- **The complaint:** Grafana sent 85 mails, and as many Home Assistant notifications, in 16 hours
  (`grafana_alerting_notifications_total` on `/grafana/metrics`, counted from Grafana's start at
  02:24Z). About half came from "SpaceTraders anomaly active", half from "SpaceTraders logged errors".
- **The cause of both:** the bot used 1.8 of its 2 cores and was CFS-throttled in about half of the
  scheduling periods. Its plan tick took ~14 minutes (about 11 seconds on 2026-11-16, early in the run):
  the probes wait a tick for their next market, so dozens of them raised `ShipLeftIdle` and cleared it
  in turn, and arrival handlers ran past Wolverine's 60-second default and were retried (each one an
  Error line). The work grows with the markets the explorers find: the trade list covers 6,841
  markets and takes 268 s a build. Cutting that work is the SpaceTraders repo's job (B94 there).
- **The alert:** "SpaceTraders anomaly active" was one alert per (rule, ship). Each ship that crossed
  15 minutes or cleared changed the group and sent a mail. `ShipLeftIdle` and `ShipStuck` now have a
  rule of their own: the number of ships per rule, `for: 15m`, `keepFiringFor: 1h`. A simulation on the
  72 hours before (Prometheus at 1-minute steps, `group_wait` 1m and `group_interval` 5m) gave about
  89 mails from `ShipLeftIdle` the old way, about 81 counting ships without `keepFiringFor`, and about
  5 with it. The other anomalies (`ApiThrottled`, `RepeatingError`, ...) stay one alert per subject.
  The key names come from Grafana's `AlertRuleV1` (`keepFiringFor`, `missing_series_evals_to_resolve`);
  the file-provisioning docs don't list them.
- **The CPU:** the limit goes from 2 to 3 cores. gembernode-03, where the pod ran, used 1.8 of its 4
  cores; gembernode-02 used 0.3. The request stays 100m.
- **The image:** the api and webui images go to `fc49fb2f`, the merge of projects#272: SpaceTraders
  slice 6.75, which measures the bot's loops (`spacetraders_plan_tick_seconds`,
  `spacetraders_plan_pass_seconds{plan}`, `spacetraders_step_round_seconds`,
  `spacetraders_trade_list_build_seconds`). The slow-tick alert that reads them comes in a later PR.
- **Not changed:** "SpaceTraders logged errors". Its mails should fall with the throttling.
- **After the merge:** the pod restarts once (Recreate, a few minutes at ~250 ships) on `fc49fb2f`,
  and the limit reads 3. The rule change needs a Grafana restart
  (`kubectl -n monitoring rollout restart deployment grafana`). Then Grafana's alert list shows
  "SpaceTraders ships with an anomaly", `spacetraders_plan_tick_seconds` has a value after the first
  tick, and the tick should be faster than the ~14 minutes before.

## 2026-11-22 — SpaceTraders: the error alert mails once a stretch, and the backup moves to 01:00

To understand this, read the comments above the `spacetraders-error-logs` and `spacetraders-anomaly`
rules in [infrastructure/monitoring/grafana-alerting-provisioning.yaml](infrastructure/monitoring/grafana-alerting-provisioning.yaml),
then the schedule in [infrastructure/postgresql-backup/backup-cronjob.yaml](infrastructure/postgresql-backup/backup-cronjob.yaml).

- **The complaint:** still a lot of mail in the night after the 2026-11-21 change. Grafana sent 24
  mails (and 24 Home Assistant pushes) from its restart at 00:22Z to 10:22Z, half the rate before.
- **Where they came from:** a replay of that night (Loki and Prometheus at 1-minute steps, the rules'
  `for`, `group_wait` 1m, `group_interval` 5m) gave 11-21 mails from "SpaceTraders logged errors", 5 from
  `RepeatingError` in "SpaceTraders anomaly active", 2 from "SpaceTraders ships with an anomaly" and 1 from
  "Backup is stale". The error alert ended in every 5-minute window without an error line and started again
  with the next one. The bot's errors that night: one ship failing the same sale every round all night,
  a market-price query running into its 30-second timeout since 02:02, arrival handlers timing out, and
  two minutes without a database at 02:02 (SpaceTraders B95 and B96, and B94).
- **The error alert:** `keepFiringFor: 30m`. A window without errors returns nothing, and with
  `noDataState: OK` Grafana 13 applies that to the alert already there as "condition false", so the
  keep-firing window holds it (`setNextStateForAll` in `pkg/services/ngalert/state/manager.go`; a
  `missing_series_evals_to_resolve` would not, since the series isn't treated as missing). It mails when
  errors start and once they have stopped for 30 minutes. Replayed on the night: 1 mail. While it fires,
  a new kind of error sends no mail of its own.
- **`RepeatingError`:** out of "SpaceTraders anomaly active". Its errors are the ones the error alert
  mails; repeated warnings go unmailed with it (the dashboard's "Active anomalies" table lists them).
- **The backup:** kured drained gembernode-01 for a reboot at 02:00:57Z (its window is 02:00-05:00 UTC),
  which evicted PostgreSQL in the middle of `postgresql-backup`, started at 02:00:00. All three tries
  failed ("the database system is shutting down"), as on 2026-11-18 (kured drained gembernode-01 at
  02:01:04Z). The last good dump is from
  2026-11-21 02:00, so "Backup is stale" fired at 04:12 and is right. The CronJob now runs at 01:00 UTC
  (`timeZone: Etc/UTC`); a dump takes about 5 minutes. The SQLite backups (03:30 Amsterdam, 02:30 UTC)
  and the Jellyfin one (Sundays 04:00 Amsterdam) also fall in kured's window; that night they ran after
  the reboot and succeeded.
- **Not changed:** the ship-anomaly rule (2 mails: `ShipLeftIdle` from 00:38, `ShipStuck` joined at
  01:03), the slow-tick alert planned on 2026-11-21 (held: at today's ~12-minute tick it would fire all
  day; it comes when SpaceTraders B94 has cut the tick).
- **After the merge:** Grafana needs a restart for the rules
  (`kubectl -n monitoring rollout restart deployment grafana`). Flux applies the CronJob schedule by
  itself; the next dump runs at 01:00 UTC. "Backup is stale" ends after a dump succeeds: tonight's, or a
  manual one (`kubectl -n flux-system create job --from=cronjob/postgresql-backup postgresql-backup-manual`).

## 2026-11-22 — SpaceTraders: deploy slices 6.78 and 6.79 (B95, B96)

To understand this, read the `image:` lines of
[apps/spacetraders/deployment-api.yaml](apps/spacetraders/deployment-api.yaml) and
[apps/spacetraders/deployment-webui.yaml](apps/spacetraders/deployment-webui.yaml), then SpaceTraders' PLAN.md (slices
6.78 and 6.79) in the projects repo.

- **The image:** api and webui go from `fc49fb2f` (slice 6.75) to `3d573406`, the merge of projects#274. It carries
  projects#273 too.
- **6.78 (B95):** when the API refuses a sale because the ship's cargo doesn't hold the units, the goal step reads the
  cargo from the API and goes on with what is aboard. On the night of 2026-11-22 SPECTER-1F4 sent the same refused sale
  every round for 11 hours (236 Error lines); that kept "SpaceTraders logged errors" on.
- **6.79 (B96):** `market_price_samples` gets a covering index on (`AgentId`, `WaypointSymbol`, `ObservedAt`) in place of
  the four-column one, so a market's price history is read from the index alone. Since PostgreSQL moved to
  gembernode-02 (kured, 02:02Z) that read took ~30 s from the cold NFS volume and timed out, and the arrival handlers
  waiting on it timed out too. The bot's first start builds the index and drops the old one in its schema transaction
  (2.3 s on a local disk for 1.5 million samples; slower on `qnap-nfs`, well inside the ten-minute start probe). The
  database grows by about 18 MB.
- **After the merge:** the pod restarts once (Recreate) on `3d573406`; the start takes longer than usual by the index
  build. Then `SELECT indexname FROM pg_indexes WHERE tablename = 'market_price_samples'` lists
  `IX_market_price_samples_AgentId_WaypointSymbol_ObservedAt` and not the `..._GoodSymbol_Obse~` one, the Error lines
  `@i=627a98df` (the 30-second timeout) stop, and no ship repeats a refused sale. No Grafana restart is needed for this
  one.

## 2026-11-24 — klaverjas: the app replaces the mock

To understand this, read [apps/klaverjas/README.md](apps/klaverjas/README.md), then
[apps/klaverjas/deployment.yaml](apps/klaverjas/deployment.yaml). The app's plan and per-slice notes are
`Klaverjas/PLAN.md` and `Klaverjas/NOTES.md` in the projects repo (slices 1–5, projects#276–#281).

- **What:** the Klaverjas app takes over `klaverjas.gemberkoekje.nl` from the Caddy mock: one pod
  on the image `06f5e0ff` (the merge of projects#281), its own database `klaverjas` on the shared PostgreSQL,
  and the item `klaverjas-secrets`. Set up like datumprikker. The Caddyfile and the page are gone; the Service
  keeps its name, so the routes still point at it.
- **Gotcha, the strategy:** datumprikker uses `Recreate`, but this Deployment already existed (the mock, with
  the default RollingUpdate). Switching it to `Recreate` fails under server-side apply: the API keeps the
  defaulted `rollingUpdate` block, and `rollingUpdate: null` doesn't survive kustomize, so Flux's apply would
  fail with "spec.strategy.rollingUpdate: Forbidden". It stays RollingUpdate with `maxSurge: 0` and
  `maxUnavailable: 1`, which for one replica also stops the old pod before the new one starts. Found with
  `kubectl apply --server-side --dry-run=server --field-manager=kustomize-controller -k apps/klaverjas`,
  which also showed the Caddy container and the page volumes dropping out as they should.
- **gemberkoekje.nl/klaverjas** now redirects (301) to the hostname, like plotboek's short link: the app has
  no path base. `klaverjas` stays in `https-gemberkoekje-nl`'s allowedRoutes for that redirect.
- **Mail (optional):** the standings mail goes through the shared Gmail account: a second `OnePasswordItem`
  for the existing `mail-secret` item (field `SMTP_PASSWORD`), as cov-website has. The account's address
  comes from `klaverjas-secrets` (`Mail__User`), so it isn't written in this public repository. Without
  either, the app runs and its screens say mailing is off.
- **Before the merge (README, steps 1–2):** the database and login (`create-database.sql`), and the item
  `klaverjas-secrets` with `ConnectionStrings__Postgres`, `Auth__Password` and, for mail, `Mail__User`.
- **After the merge:** the pod is 1/1 Running, `/healthz` says ok, and `curl -I https://gemberkoekje.nl/klaverjas`
  shows the redirect. Then the live check in the README: sign in at `/beheer`, set the players' password and
  Dad's reply address, put a week online, send the test mail.

## 2026-11-25 — klaverjas: under the club's name, samenspelers.gemberkoekje.nl, and Dad's first feedback

To understand this, read [ingress/klaverjas-route.yaml](ingress/klaverjas-route.yaml) (its header).

- **Why:** the club is "De Samenspelers"; the address now says so (the app's open question Q2). The project, namespace and
  image keep the name klaverjas.
- **How:** a listener `https-samenspelers` on the public Gateway (certificate `samenspelers-tls`, issued by cert-manager on
  the first sync; DNS is the wildcard). The app's route moves to it. `klaverjas.gemberkoekje.nl` keeps its listener and
  certificate only to redirect: on port 80 and 443 straight to `https://samenspelers.gemberkoekje.nl` with the path kept,
  308 so a form post stays a post. `gemberkoekje.nl/klaverjas` redirects there too (301, as before).
- **The image, in the same change:** `c74b8abc` → `32684dcf`, the merge of projects#285: Dad's first feedback (his own table
  plans from his workbook, the writer first on the score sheets, a print button for the players, substitutes only on
  evenings played and "Weghalen" for them, the mail without the place line and with a colour legend).
- **What players notice:** the sign-in cookie belongs to a hostname, so everyone who signed in at the old address types
  the club's password once more at the new one (Dad his own). The slips with the old address keep working through the
  redirect. The app takes the address for its links, slips and mails from the request, so nothing in the app changes.
- **After the merge:** `curl -s https://samenspelers.gemberkoekje.nl/healthz` says ok once the certificate is issued (a
  minute or two), and `curl -sI https://klaverjas.gemberkoekje.nl/beheer` shows `location:
  https://samenspelers.gemberkoekje.nl/beheer`.

## 2026-11-26 — klaverjas: Dad's second feedback (image bump)

- **The image:** `32684dcf` → `de0a3120`, the merge of projects#286. The slips keep the address on one line; the card
  list ("Wie krijgt een kaartje?") follows today's players (it showed 19 of 20 members after a member became a
  substitute), and lists the substitutes unticked, with the same card as a member when ticked.
- **After the merge:** the pod rolls (the old one stops first); `curl -s https://samenspelers.gemberkoekje.nl/healthz`
  says ok. Nothing else changes: no new settings, no schema step beyond Marten's own.

## 2026-11-26 — klaverjas: phone numbers in Dad's player list (image bump)

- **The image:** `de0a3120` → `48ab8d06`, the merge of projects#288. Dad's Spelers page (`/beheer/spelers`) shows each
  player's phone number next to the name, as a link that calls when tapped on a phone. Only Dad's pages show it.
- **After the merge:** the pod rolls; `curl -s https://samenspelers.gemberkoekje.nl/healthz` says ok. No new settings.

## 2026-11-27 — kris: a photography-site mock on kris.gemberkoekje.nl

To understand this, read [apps/kris/deployment.yaml](apps/kris/deployment.yaml) (its header),
[apps/kris/kustomization.yaml](apps/kris/kustomization.yaml) and the [Caddyfile](apps/kris/Caddyfile),
then [ingress/kris-route.yaml](ingress/kris-route.yaml).

- **Why:** a clickable mock of a portfolio site for Kristoffer Zegers' photographs, in the look of the
  Guggenheim's site plus what he liked in his own AI draft (matted print, gallery caption, filmstrip).
  Dutch. Public, like the other mocks: `kris.gemberkoekje.nl` and `gemberkoekje.nl/kris`. Its source is
  `Kris/mock/` in Gemberkoekje/projects; `apps/kris/index.html` and `apps/kris/img/` are copies.
- **No real photos:** every picture is a generated grey stand-in. Kristoffer's own photos stay out of Git
  (this repo is public) and off the site until he agrees. The titles, texts and exhibitions in the mock are
  invented examples, and its top bar says so; `noindex` in the page and as an `X-Robots-Tag` header, since
  the texts sit under a real person's name.
- **How:** set up like geneaducatie (Caddy, the same image and probes, the `/kris` prefix stripped in the
  Caddyfile), with one difference: the sixteen JPEGs are about 1.4 MB, and a ConfigMap holds at most 1 MiB.
  So `configMapGenerator` makes three: `kris-site` (page and Caddyfile, 56 KB), `kris-img-a` and
  `kris-img-b` (eight pictures each, about 685 KB, as `binaryData`). The pictures are one projected volume
  on `/img`, beside the page on `/srv` (a ConfigMap volume can't hold another volume's mount point), and the
  Caddyfile serves `/img/*` from there under both hostnames. Hashed names, so a change rolls the pod. If the
  site ever gets his full-size photos, they outgrow this: an image of its own, or an NFS volume as ltr-hud.
- **New listener:** `https-kris` on the public Gateway, and `kris` in `https-gemberkoekje-nl`'s
  allowedRoutes. cert-manager issues `kris-tls` by itself; the name already resolves (the wildcard).
- **Checked:** `scripts/validate.py` with the CI's flux, kubeconform and helm versions: 0 errors, 0
  warnings. The built ConfigMaps' sizes as above. Caddy 2.11.9 run locally on the built Caddyfile and
  ConfigMap contents: `/` and `/kris/` serve the page, `/kris` redirects (308) to `/kris/`,
  `/img/...` and `/kris/img/...` serve the JPEGs, `/Caddyfile` is a 404, and both headers are set; a
  headless browser on `/kris/` loaded every picture of the Index screen without a 404 or script error.
- **After the merge:** `https://kris.gemberkoekje.nl` and `https://gemberkoekje.nl/kris` show the mock (the
  certificate can take a minute or two), and `curl -I` shows `X-Robots-Tag: noindex, nofollow`.

## 2026-11-27 — monitoring: Kubernetes status in Grafana (pods, workloads, events), and why Flux isn't ready

To understand this, read [dashboards/kubernetes-status-dashboard.json](infrastructure/monitoring/dashboards/kubernetes-status-dashboard.json)
(each panel's description), the end of the Alloy config in
[alloy-release.yaml](infrastructure/monitoring/alloy-release.yaml), and the `kube-state-metrics` block of
[prometheus-release.yaml](infrastructure/monitoring/prometheus-release.yaml).

- **Why:** to check the cluster from a phone, away from home (Grafana over Tailscale at
  `http://192.168.1.231/grafana`), without Lens or kubectl. Prompted by the kris deploy (2026-11-27,
  above): the Gateway listener and its certificate came up, but the routes didn't, and nothing outside the
  cluster could say why.
- **New dashboard "Kubernetes status"** (`k8s-status`, folder Gembercluster): counters (pods not ready,
  containers stuck in CrashLoopBackOff/ImagePullBackOff/..., workloads short of pods, restarts and Warning
  events in the last hour, Flux objects not ready); a Workloads table (every Deployment, StatefulSet and
  DaemonSet, pods wanted against ready); a Pods table (phase, containers not ready, restarts, why a container
  waits, node, age; finished Job pods left out); the Kubernetes events; and the pod logs. A namespace picker
  for all of it, a pod picker and a search box for the logs. All from kube-state-metrics and Loki, which were
  already there; the dashboards tagged `kubernetes` link to each other.
- **Kubernetes events into Loki:** `loki.source.kubernetes_events` in Alloy, plus RBAC to list and watch
  core/v1 Events. Alloy is a DaemonSet, and every pod would collect every event, so Alloy now runs clustered
  (`alloy.clustering.enabled`, the chart's headless Service `alloy-cluster`) and the component's
  `clustering` block, with no namespace list, makes exactly one pod watch all namespaces (the hash of the
  single key "" picks it). Log tailing doesn't use clustering: each pod still reads its own node's files.
  When the watching pod changes, the new one may resend up to an hour of events (Kubernetes keeps them an
  hour), so a few can show twice.
- **Their labels:** `job="kubernetes-events"`, `instance` (the component ID, the same on every pod) and the
  involved object's namespace, **renamed to `object_namespace`** with `loki.relabel`: the "Error logs
  detected" and SpaceTraders alerts, and the log dashboards, select pod logs by `namespace`, and an event
  message containing "error" must not mail. Lines are logfmt, in this order (Alloy's `parseEvent`):
  name, kind, action, objectAPIversion, objectRV, eventRV, reportinginstance, reportingcontroller,
  sourcecomponent, sourcehost, reason, type, count, msg (quoted). Read them with `| logfmt`.
- **Flux's reason and message:** `gotk_resource_info` now also carries the Ready condition's `reason` and
  `message`, and the Flux dashboard's "not ready" table shows them: the apply error, or which dependency
  isn't ready. The "Flux resource not ready" alert groups by kind, namespace and name, so the new labels
  don't split it. A new message makes a new series (one per change), which is little.
- **Checked:** `scripts/validate.py` with the CI's tool versions: 0 errors, 0 warnings (10 dashboards).
  `alloy validate` (v1.22.0, the chart 1.16.0 app) on the new config at stability generally-available; the
  chart rendered with these values has `--cluster.enabled=true`, `--cluster.join-addresses=alloy-cluster` and
  `events` in its ClusterRole. Every PromQL query of the dashboard ran on Prometheus 3.5 against synthetic
  kube-state-metrics series (a pod in ImagePullBackOff, a healthy pod, a finished Job pod, the three workload
  kinds, a not-ready Kustomization): each counter and table gave the expected rows. The events panel's LogQL
  ran in logcli 3.5.3 (stdin mode) on lines in Alloy's format: logfmt reads the quoted msg, and the
  type filter, search and line format work. The "Warning events" counter (a metric query) only had a
  syntax read: logcli's stdin mode can't run metric queries.
- **After the merge:** no restarts needed. kube-state-metrics and the Alloy pods roll by themselves (their
  arguments change); dashboards reload. The Warning-events counter and the events panel fill from the
  merge on: events from before it aren't collected. Check: the "Kubernetes status" dashboard shows every
  namespace's pods, and its events panel shows lines within a few minutes (any rollout makes some).

## 2026-11-27 — kris: the pictures as WebP, because Flux leaves JPEGs out

- **The failure:** after #282 the Kustomization `apps` stayed `BuildFailed` (seen on the new Flux dashboard's
  reason column), so `ingress` stayed `DependencyNotReady` on the old revision: kris.gemberkoekje.nl had its
  listener and certificate (`infrastructure` applied) but no routes (404). Nothing else in `apps` changed
  meanwhile, but nothing else in `apps` was applied either, until this fix.
- **Root cause:** Flux's source-controller leaves files out of the artifact it builds from Git, by default:
  `.jpg`, `.jpeg`, `.gif`, `.png`, `.wmv`, `.flv`, `.tar.gz`, `.zip`, plus the Git and CI files (the
  GitRepository docs, "Default exclusions"). The sixteen `apps/kris/img/*.jpg` never reached
  kustomize-controller, and `configMapGenerator` stopped on the missing files. `flux build` on a checkout
  doesn't apply those exclusions, which is why `scripts/validate.py` and the check in #282 passed.
- **Fix:** the stand-ins are WebP now (`*.webp` isn't excluded), regenerated by `Kris/tools/stand_ins.py` in
  projects. WebP is also smaller: 0.62 MB for all sixteen instead of 1.37 MB, so one ConfigMap `kris-img`
  replaces `kris-img-a` and `kris-img-b`, mounted as a plain ConfigMap volume on `/img`. A `.sourceignore`
  with `!*.jpg` might also have worked (its patterns "may overrule default exclusions"), but the docs don't
  say a negation re-includes a default-excluded file, and WebP needs no such rule.
- **For next time:** binary files a `configMapGenerator` reads must not be JPEG, PNG, GIF or ZIP. To see the
  repo as Flux does, copy it (`git archive`), delete the default-excluded files and run `flux build` there.
  That is how this one was reproduced: on main the build fails with `loading KV pairs: file sources:
  [img/stand-in-01.jpg ...]`, on this branch it passes.
- **Checked:** that `flux build` on the copy without excluded files, for main (fails as in the cluster) and
  for this branch (passes: `kris-site` 56 KB, `kris-img` 16 keys, 621 KB). `scripts/validate.py`: 0 errors,
  0 warnings. Caddy 2.11.9 on the built Caddyfile and ConfigMaps serves `/kris/img/*.webp` and
  `/img/*.webp` as `image/webp`; a headless browser on `/kris/` loaded every picture without an error.
- **After the merge:** `apps` builds and applies (the kris pod, plus anything else queued behind it), then
  `ingress` applies the kris routes. `https://kris.gemberkoekje.nl` and `https://gemberkoekje.nl/kris` show
  the mock.

## 2026-11-27 — kris: a site for all his pictures, not a gallery

- **Why:** Kristoffer's own request, which the first mock hadn't seen: "een website met al mijn (AI en
  gewone) fotos". The prints, editions, exhibitions, wall labels and newsletter were too much.
- **What changes here:** only the copies from `Kris/mock/` in projects: `apps/kris/index.html` (the new mock:
  menu Alles · Foto's · AI · Albums · Over; every AI image labelled AI) and the sixteen stand-ins (the AI
  album's are coloured now, 0.46 MB in all). Same files, names and ConfigMaps as before; the hashes change,
  so the pod rolls.
- **Checked:** `flux build kustomization apps` on a copy of the branch without Flux's default-excluded files
  (as source-controller sees it): passes, `kris-img` 16 keys. `scripts/validate.py`: 0 errors, 0 warnings.
- **After the merge:** `https://kris.gemberkoekje.nl` shows the new mock (Caddy sends `no-cache`, so a reload
  is enough).

## 2026-11-28 — kris: elements of the Louvre's exhibition pages in the mock

- **What changes here:** only `apps/kris/index.html`, the copy of `Kris/mock/index.html` in projects (same
  ConfigMaps; the hash changes, so the pod rolls). Kristoffer sent the Louvre's exhibition page as another
  layout; the mock mixes in its serif capitals for the names of works (Marcellus, loaded with Archivo from
  Google Fonts, as in the rest of this preview), the AI label as a white pill, section headings with a
  hairline, and cards with the name under or over the picture. The real site (PHP, on his own hosting) has
  the same in `Kris/site/`.
- **Checked:** `flux build kustomization apps` on a copy without Flux's default-excluded files, and
  `scripts/validate.py`.

## 2026-11-28 — Chaptarr: memory limit 1Gi → 2Gi

To understand this, read the `resources` block of the `chaptarr` container in
[apps/zeef/chaptarr.yaml](apps/zeef/chaptarr.yaml).

- **What went wrong:** the container was OOM-killed at its 1Gi limit at 14:56:13Z (exit 137,
  `OOMKilled` in the container's `lastState`), after three days up, in the middle of an RSS sync (the
  last log line is "Processing 1052 releases"). It started again by itself.
- **Why:** since the bump to 0.9.1000 (43f7983, running since 2026-11-25 10:30Z) an RSS sync costs far
  more memory. Prometheus (`container_memory_working_set_bytes`, 15:08–16:13Z after the restart):
  between syncs the container sits at 220–300 MiB; every 15 minutes, while the sync processes about
  1,050 releases, it jumps to 890–975 MiB. On 0.9.965 the hourly peak was 300–400 MiB (one 950 MiB
  peak around midnight UTC on 11-24/25, then 450–540 MiB). The killed container's hourly peaks rose
  from about 820 MiB on its first day to 990 MiB on its last.
- **The change:** the limit goes to 2Gi, so a sync has room. The request stays 384Mi, as it idles
  around 250 MiB. .NET's default heap limit in a container is 75% of the limit, so about 1.5 GiB now.
  gembernode-03, where the pod runs, was at 71% memory (5.6 of 7.7 GiB); a peak lasts minutes.
- **Not changed:** the peaks themselves. Fewer releases per sync (fewer or narrower indexers in
  Chaptarr) would make them smaller.
- **Found while looking, not fixed here: qBittorrent lost its settings on 2026-11-22.** Its pod
  started at 02:01Z that night (and was killed twice more by 02:08Z, exit 137), and
  `/config/qBittorrent/qBittorrent.conf` was rewritten at 02:01Z as a fresh 117-byte file: random
  ports and nothing else. The torrents (`BT_backup`, 520 files) and `categories.json` survived.
  - No WebUI settings means no API key: since then Sonarr, Radarr and Chaptarr get a plain 403
    `Forbidden` on every call to qBittorrent (see 2026-11-11 evening), so none of them sees its
    queue. Chaptarr's log: "Failed polls for 272170s".
  - The default save path fell back to the image's `/config/Downloads`, and qBittorrent moved the
    torrents of each category there, from the multimedia share onto the `qbittorrent-config` volume
    (both NFS on the NAS, so a copy, not a rename; the hardlinks to the library are gone). Moved so
    far: `sonarr` 617 GB, `radarr` 73 GB, `chaptarr` 2.8 GB, `chaptarr mam` 1.2 GB.
- **To check after the merge:** the pod restarts once (Recreate), the limit reads 2Gi, and over the
  next days the restart count stays at 0.

## 2026-11-28 — qBittorrent: the config reset of 11-22 undone, and why it happened

To understand this, read the header of [apps/zeef/qbittorrent.yaml](apps/zeef/qbittorrent.yaml), then
[apps/zeef/qbittorrent-config-backup.yaml](apps/zeef/qbittorrent-config-backup.yaml) and "Restoring
qBittorrent's config" in [apps/zeef/README.md](apps/zeef/README.md). The entry above has what was found
first.

- **What the reset did,** besides the 403s and the moves described above:
  - The moves (692 GB, 259 torrents; `BT_backup` has two files per torrent) went onto the NAS volume
    that holds every PVC and PostgreSQL (1 TB, 72% full afterwards). The Multimedia share is a
    different volume (3.1 TB). The NAS's daily snapshots since 11-23 hold that data too.
  - With no queueing and no seeding limit, all 259 torrents seeded at once, on memory-mapped disk
    I/O over NFS: 4.75 TB read from the NAS in six days, 17 MB/s on 11-28 for 8 MB/s of upload, and
    the NAS was noticeably slow that day.
  - The startup probe (3 minutes) killed the new pod twice while it loaded the torrents and started
    the moves. Four torrents lost their data in the interrupted moves; the library has those episodes.
- **Why it happened** (Loki: kured's log and both pods' stdout):
  - 02:00:57Z: kured drained gembernode-01 for a reboot and evicted `qbittorrent-…-782cm`. The
    ReplicaSet started the replacement (`…-dmbsp`, on gembernode-03) at once: a Deployment's
    `Recreate` only holds during a rollout, not for an evicted pod.
  - 02:01:02: the old qBittorrent got SIGTERM and began saving resume data and its config. It saves
    the config by writing `qBittorrent_new.conf`, deleting `qBittorrent.conf`, then renaming.
  - 02:01:05: the new pod's init tripped over one of the old one's temporary resume files as it
    disappeared (`find: '…/BT_backup/a5fa…fastresume.ZeIeho': No such file or directory`). 02:01:11:
    the init found no `qBittorrent.conf`. 02:01:14: the new qBittorrent started without settings
    and wrote its defaults at 02:01:22.
- **Restored** from the QNAP's snapshot `GMT+01_2026-11-22_0100` (Storage & Snapshots, DataVol1,
  daily at 01:00) with File Station's Restore, which kept the owner. qBittorrent was stopped first
  (scaled to 0, with the Deployment annotated `kustomize.toolkit.fluxcd.io/reconcile=disabled` so
  Flux would leave it at 0; the annotation goes with the Deployment below). The file brought back the
  password, the API key the apps still had (nothing to paste), the save paths, queueing (30 active),
  the 7-day seeding limit and the speed limits. Started at 16:41Z: the apps' 403s stopped and
  Cleanuparr reported the client healthy. Start to WebUI took 11 seconds.
- **The restored file differs from the 2026-11-11 entries:**
  - No ratio limit (`GlobalMaxRatio=-1`), only `GlobalMaxSeedingMinutes=10080`.
  - No `Session\DiskIOType`, so it had run on mmap since the downgrade. Added
    `Session\DiskIOType=SimplePreadPwrite` to the file before starting (the enum's name, from 5.2.4's
    `session.h`; in the WebUI: Advanced → Disk IO type, "Simple pread/pwrite"). That avoided a restart
    in the middle of the moves. The file as restored is kept as
    `qBittorrent.conf.restored-from-snapshot-2026-11-22`.
  - `FileLogger\Path=logs`, a relative path, with which 5.2.4 writes no log file: the log stops at
    2026-11-11 20:38 (5.3.0's last exit) and only resumes while the reset config was in use. Set an
    absolute path (`/config/qBittorrent/logs`) in Options → Behavior.
- **The 692 GB go back:** with the default save path on `/data` again, qBittorrent moves every
  torrent to `/data/@Downloads/complete/<category>`, at about 30 MB/s, about 6 hours. They stay
  separate copies of the library files (no hardlinks), and Sonarr and Radarr remove most of them once
  they pass 7 days of seeding. DataVol1 gets the space back once the snapshots of 11-23 to 11-28
  expire.
- **Prevention, in this change:**
  - **qBittorrent is a StatefulSet.** Its controller creates the new pod only once the old one is
    gone, evictions included. The price: a pod on a node that dies (rather than being drained) stays
    there until the node returns or the pod is deleted with `--force`.
  - **`terminationGracePeriodSeconds: 120`.** Stopping it at 16:29Z on 11-28, with the NAS busy, the
    kubelet killed it after 30 seconds: the log ends at "termination initiated", with no "ready to
    exit". That time the config was untouched.
  - **The startup probe allows 10 minutes** instead of 3.
  - **A nightly copy** of `qBittorrent.conf` and `categories.json` (03:40, on the `sqlite-backups`
    volume in `qbittorrent/<UTC time>/`, newest 30). The job refuses a config without a WebUI
    password, an API key or a default save path on `/data`, and fails. "Backup is stale" then reports
    it within 26 hours, and the good copies stay.
  - An alert for the apps losing qBittorrent is a separate change (alerts for Zeef download
    failures).
- **Not changed:** the other Zeef apps with their config on NFS (Sonarr, Radarr, Prowlarr, Bazarr,
  Cleanuparr, Seerr, AudioBookRequest) are Deployments with `Recreate` too, so a drain can overlap them
  in the same way. Their databases are in PostgreSQL; the files at risk are things like `config.xml`.
- **Tested before the merge:**
  - The backup script, from the ConfigMap, in the same image as user 1000:100: the live config was
    copied (with `KEEP=2`, two of three copies stayed); the 117-byte reset config failed, missing all
    three; a copy of the live config with the save path under `/config` failed.
  - `flux build` of `apps` and `infrastructure`; a server-side dry run of the StatefulSet, the two
    Services, the ConfigMap and the CronJob; the alert rule parses from the generated ConfigMap.
    `validate.py` didn't run locally (no kubeconform); CI runs it.
- **The merge, only after the moves are done** (`/config/Downloads/*` empty): stopping qBittorrent
  in the middle of a move is what cost four torrents their data on 11-22.
  1. `kubectl -n zeef scale deploy/qbittorrent --replicas=0` (the annotation keeps Flux from scaling
     it back), and wait until its pod is gone. Without this, the StatefulSet's pod and the
     Deployment's would overlap, which is the race above.
  2. Merge. Flux creates the StatefulSet (pod `qbittorrent-0`) and prunes the Deployment. If the
     Deployment is still there, `kubectl -n zeef delete deploy/qbittorrent`.
  3. `kubectl -n zeef create job --from=cronjob/qbittorrent-config-backup qbittorrent-config-backup-first`:
     its log says what it copied, and the stale-backup alert covers it from then on.
  4. Restart Grafana, so it loads the changed alert rule.
  5. Later: remove the empty folders in `/config/Downloads` and the `.restored-from-snapshot` copy.
- **The moves back took longer:** about 23 MB/s on average (692 GB at 16:41Z, 75 GB left at
  00:02Z), so about 8 hours, not 6.
- **One torrent was never moved back:** `House.of.the.Dragon.S02E08…`, stopped since 11-21 when it
  reached its seeding goal. Its `.fastresume` was last written on 11-21 and still had
  `save_path /data/@Downloads/complete/sonarr`, so qBittorrent took the file to be there already,
  while it sat in `/config/Downloads/sonarr`. Why the move of 11-22 didn't update it is unclear.
  Moved by hand (`s6-setuidgid abc mv …`); the library has its own copy. To find one like it: once
  the folder sizes stop shrinking, `find /config/Downloads -type f`, then
  `grep -l '<file name>' /config/qBittorrent/BT_backup/*` for its torrent.
- **The QNAP's own 80% warning** (11-29, about 00:00Z) was about a storage pool, while the shares
  stood at 11% (gembernodes-pvcs) and 47% (Multimedia). Most likely the snapshots from 11-23 on,
  which still hold the torrents the moves deleted (not checked in Storage & Snapshots). Grafana's
  rule can't see this: it reads what the shares report, at 85%. Deleting the snapshots of 11-23 to
  11-29 gives the space back; the one of 11-22 01:00 is from before the reset and holds none of it.
- **After the merge (2026-11-29):**
  - 09:12Z: `qBittorrent.conf` and `categories.json` copied aside
    (`*.before-statefulset-2026-11-29`), then the Deployment scaled to 0. The pod exited in 8
    seconds; the config still passed the backup job's three checks (qBittorrent only added
    `Cookies=@Invalid()` on exit).
  - Merged at 09:13Z; `flux reconcile kustomization apps --with-source`. 09:15Z: `qbittorrent-0`
    ready 21 seconds after it started, on the same config. Flux left the Deployment (it still carried
    `reconcile=disabled`); deleted by hand.
  - The first backup job copied both files to `qbittorrent/20261129-091553`. Grafana, restarted
    with `rollout restart` at 09:16Z, provisioned its alerting without errors.
  - Chaptarr: "responded after 270.0s of failed polls", for both clients. No qBittorrent errors in
    Sonarr, Radarr or Cleanuparr since. The 3½ minutes down were too short for "Zeef app can't
    reach its download client" (30 minutes).
  - Still to do: the empty folders in `/config/Downloads`, the `.restored-from-snapshot` and
    `.before-statefulset` copies, the log path in the WebUI, and the snapshots on the QNAP.

## 2026-11-28 — Alerts for a Zeef app losing its download client, and for the NAS share filling

To understand this, read the `zeef` group at the end of
[infrastructure/monitoring/grafana-alerting-provisioning.yaml](infrastructure/monitoring/grafana-alerting-provisioning.yaml),
then the two rules after "Node disk filling up" in the same file, with their comments.

- **Why.** qBittorrent lost its settings in gembernode-01's reboot at 2026-11-22 02:02Z (see the
  entry above). For six days Sonarr, Radarr, Chaptarr and Cleanuparr got a 403 on every call to it,
  and it copied about 745 GB of torrents onto the `gembernodes-pvcs` share, where PostgreSQL and the
  backups live (`qbittorrent-config` 41 → 786 GB between 04:00 and 16:00Z). Nothing mailed:
  - its two kills after the reboot were `Error` (exit 137), not `OOMKilled`, and it never sat in
    CrashLoopBackOff, so the container rules stayed quiet (rightly: restarts after a reboot are normal);
  - the error-log rule doesn't watch `zeef`, and can't: the apps log "error" all day when healthy
    (lines a day: Prowlarr ~370, Radarr 30–100, Chaptarr 40–155, Sonarr 8–90);
  - no rule read `kubelet_volume_stats_*`; only the nodes' root disks were watched.
- **Zeef app can't reach its download client** (`zeef-download-client-unreachable`, a new group
  `zeef`, every 5 minutes, Loki). One alert per container.
  - **The lines are the failed polls:** Servarr's `DownloadMonitoringService: Unable to retrieve
    queue and history items from <client>`, whatever the cause (403, refused connection, timeout),
    and Cleanuparr's `Download client <id> (qBittorrent) is unhealthy`.
  - **A is how long it has been failing:** the time from the first failed poll in the last 3 hours
    to the last one, via `label_format ts={{ __timestamp__ | unixEpoch }} | unwrap ts`, max minus min.
    It fires above 30 minutes, with `for: 5m`. A count per window doesn't work: after a few failures
    Servarr backs off to one poll an hour (61 minutes apart; one gap of 92), and a restart of
    qBittorrent or a node makes a burst of a few minutes.
  - **B** counts the failed polls for the summary. **C** quotes the most frequent of them and of the
    lines that say why (qBittorrent's 403s, `DownloadClient*Exception`), with Cleanuparr's timestamp
    cut off. C matches every line A does, so it can't come back empty while A has a result (that
    makes the rule NoData, and NoData is OK here). On 11-22 it quoted
    `HttpClient: HTTP Error - Res: HTTP/1.1 [GET] http://qbittorrent.zeef.svc.cluster.local:8080/api/v2/app/webapiVersion: 403.Forbidden`.
  - `keepFiringFor: 30m` covers a failure that comes and goes. The alert ends about three hours
    after the last failed poll (2.5 hours for the window, then keepFiringFor).
- **NAS share filling up** (`nfs-share-filling`, over 85% for 30 minutes) and **NAS share growing
  fast** (`nfs-share-growing`: `gembernodes-pvcs` grew by more than 50 GB since its lowest point in
  the last 6 hours, for 10 minutes).
  - Every volume on an NFS share reports the whole share, so the rules take the fullest reading per
    share: every `qnap-nfs` volume (joined on `kube_persistentvolumeclaim_info{storageclass}`) is
    `gembernodes-pvcs`; the PVC `zeef/multimedia` is the Multimedia share. A share is measured
    while a pod mounts any of its volumes, so no single PVC has to be up.
  - The growth rule leaves out Multimedia, where downloads land: it grew by up to 350 GB in 6 hours
    on 2026-11-07. `gembernodes-pvcs` grew by 1.7 GB at most in 6 hours before 11-22, so 50 GB
    instead of the 100 GB first suggested: 100 GB would have mailed at 03:59, 50 GB at 03:09.
- **Backtests**, through the API-server proxy, with `for` and `keepFiringFor` replayed: Loki at
  5-minute steps from 11-06 (the start of its data) to 11-28 13:00, Prometheus at 1-minute steps
  from 10-29 (30 days).
  - **Download client:** fires on 11-22 at 02:45 (Cleanuparr), 03:05 (Sonarr, Chaptarr) and 03:10
    (Radarr), and stays on until the outage ended: qBittorrent was back at 16:41Z on 11-28, and the
    last failed polls were at 16:08 (Radarr) to 16:37Z (Cleanuparr). From those its condition holds
    until about 19:10Z, so it would resolve by about 19:40Z. The first mail would have gone at about
    02:46 on 11-22, 44 minutes after the reboot.
  - Before 11-22 the qBittorrent hiccups lasted 21 minutes at most (Chaptarr, 11-11 evening, while
    the API keys were being changed); the restarts on 11-14, 11-15 and 11-18 lasted 0 to 11 minutes.
    None fired.
  - **One more alert, on 11-08:** Sonarr from 03:50 to 09:55. Sonarr itself was out of memory (.NET
    `System.OutOfMemoryException` in its log, under its 768Mi limit, so no container rule saw it),
    and its polls failed on and off from 01:05 to 07:39. A real fault with the same effect (Sonarr
    blind to its queue), so it stays in. Without `keepFiringFor` it was three alerts.
  - **NAS share filling up:** never fired. `gembernodes-pvcs` peaked at 72% on 11-22; Multimedia at
    63% on 11-06, while the share was 532 GB, before it was resized to 3.4 TB.
  - **NAS share growing fast:** fires at 03:09 on 11-22, resolves at 19:25, never before.
  - **The move back** of the 692 GB to the Multimedia share, from 11-28 16:41Z, fires neither NAS
    rule: `gembernodes-pvcs` shrinks, and Multimedia ends at about 56%.
- **Gotchas:**
  - **`min by`, not `max by`, around `min_over_time`.** A restarted container logs to a new stream,
    and the max of the streams' first lines reset A (seen in the backtest at Sonarr's restart on
    11-22 09:03 and Chaptarr's new pod on 11-25 10:30).
  - `__timestamp__` works in `label_format` on this Loki (3.7), so `unwrap` can read a line's time.
  - `local-path` volumes report their node's root disk in `kubelet_volume_stats_*` (61 GB), which
    `node-disk-filling` covers.
  - Chaptarr 0.9.1000 adds "Failed polls for <n>s" to its line; Sonarr and Radarr don't.
  - Cleanuparr also logs a summary line, `Download client health check completed. 0 healthy, 1
    unhealthy`. The rule matches the line per client instead, which names the client and the reason.
  - Chaptarr has two download clients on the same qBittorrent (`qBittorrent`, `qbittorrent MAM`);
    they make one alert, per container.
- **Found while looking, not fixed here:** Sonarr's Torznab warnings carry Prowlarr's API key in the
  URL (`apikey=...`), so it sits in Loki. The rules here don't match those lines.
- **Checked:** the three queries run on the live Loki and the two on the live Prometheus as written
  in the file (parsed out of the ConfigMap); right now the Zeef alert's condition holds for all four
  apps, and the NAS rules read 72% and 36% and no growth. `validate.py` passed its syntax, Flux build,
  reference and Grafana provisioning checks (20 alert rules); kubeconform isn't installed here and
  the Helm render needs a Helm repo cache this machine lacks, so CI runs those. A server-side dry run
  accepted the ConfigMap. Not run in a local Grafana.
- **After the merge:** Grafana reads alert provisioning only at startup, so run
  `kubectl -n monitoring rollout restart deployment grafana`. Its log should show no provisioning
  errors, and the Alerts folder should list 20 rules. If Grafana restarts before about 19:10Z on
  11-28, "Zeef app can't reach its download client" still sees the outage that ended at 16:41Z: it
  mails once and resolves by about 19:40Z. After that it stays Normal.
- **Also fixed in MAP.md:** the PostgreSQL dump runs at 01:00 UTC since 2026-11-22, not 02:00.

## 2026-11-28 — mosquitto: an MQTT broker, for the SenseGuard presence sensor

To understand this, read [apps/mosquitto/README.md](apps/mosquitto/README.md), then
[apps/mosquitto/deployment.yaml](apps/mosquitto/deployment.yaml) and [mosquitto.conf](apps/mosquitto/mosquitto.conf).

- **Why:** a SONOFF SenseGuard Presence Core 24G (SNWF-06P24, Wi-Fi) on 192.168.1.71. It reaches Home Assistant through
  Matter or MQTT. Matter would give only presence and illuminance, and needs a Matter server next to Home Assistant with
  IPv6 on gembernode-01 (the matter.js server's docs call self-run containers unsupported). MQTT, by SONOFF's FAQ, gives
  more settings and entities, and the broker is an ordinary workload other devices can use too. The user chose MQTT.
- **How:** Mosquitto in its own namespace `mosquitto` (`restricted`): `home-automation` is privileged and kept for Home
  Assistant alone. `192.168.1.237:1883` for the LAN, `mosquitto.mosquitto.svc.cluster.local:1883` for Home Assistant.
  Plain MQTT with a login, no TLS (LAN and Tailscale only); anonymous clients are refused.
- **Users:** `homeassistant` and `devices`, passwords from the new 1Password item `mosquitto-secrets`. An init container
  hashes them with `mosquitto_passwd` into a password file on an in-memory emptyDir on every start, so Git holds no
  hashes and a new password needs only a restart.
- **Mosquitto 2.1** (`2.1.4-alpine`, the current release): it deprecates `password_file` in favour of the password-file
  plugin, so the config loads that (`global_plugin`, `plugin_opt_password_file`), as in the plugin's own test config.
  Mosquitto wants the file owned by its user and not world-readable (a warning now, refused in a later version): the pod
  runs as 1883:1883 throughout and the init container sets 0600. `mosquitto_passwd` writes a temporary file in `/tmp`,
  so the init container has an emptyDir there (read-only root filesystem).
- **Persistence on NFS** (`mosquitto-data`, 256Mi): Home Assistant reads the devices' retained discovery configs at each
  start, so a broker restart mustn't lose them. Not SQLite, so `qnap-nfs` is fine and the pod isn't tied to a node.
  `fsGroupChangePolicy: OnRootMismatch` (the PostgreSQL gotcha above).
- **Not tested here:** the broker wasn't run in this session (building or pulling it was not possible), so the config
  rests on Mosquitto 2.1.4's man page, image and plugin sources. The first start's log is the check.
- **Before the merge:** the item `mosquitto-secrets` with `HOMEASSISTANT_PASSWORD` and `DEVICES_PASSWORD`
  (`openssl rand -hex 32` each; the sensor takes at most 64 characters).
- **After the merge:** `kubectl -n mosquitto get pods,svc,pvc` shows 1/1 Running, `192.168.1.237` and the PVC Bound; the
  log has no errors or permission warnings. Then the MQTT integration in Home Assistant and the sensor's MQTT settings
  (README, "Home Assistant" and "The SenseGuard sensor"); the sensor's entities appear under the MQTT integration.

## 2026-11-29 — Grafana: its database moves from SQLite on NFS to PostgreSQL

To understand this, read the `database` block and the `wait-for-postgres` init container in
[infrastructure/monitoring/grafana-release.yaml](infrastructure/monitoring/grafana-release.yaml), then
the `managed.roles` entry in [configuration/postgresql-cluster.yaml](configuration/postgresql-cluster.yaml)
and [configuration/grafana-database.yaml](configuration/grafana-database.yaml).

- **Why:** `grafana.db` (SQLite) sat on the NFS volume `grafana-qnap`. SQLite takes one lock on the
  file for every write, and over NFS each write waits on the NAS, so when the NAS is busy the next
  writer gives up. Loki, `{namespace="monitoring", container="grafana"}`, "database is locked" and
  "Database locked, sleeping then retrying" per day: 10–20 from 11-19 to 11-21, 154 on 11-22, 9192 on
  11-23, 6255 on 11-24 (qBittorrent seeding 259 torrents from NFS, entry of 2026-11-28), 30–90 from
  11-25 to 11-27, 228 on 11-28, 2050 on 11-29 by 13:00Z. The cost:
  - alert rules that failed to evaluate (`failed to build query 'A': ... database is locked
    (SQLITE_BUSY)`), 8 rules at once at 00:01Z on 11-22, 11-23, 11-28 and 11-29;
  - "Failed to save alert rule state" (taking 1.5 minutes), "Failed to save history batch", and errors
    in the dashboard service's cleanup;
  - in the 24 hours up to 13:45Z on 11-29: 2305 lock lines, 4 failed evaluations (all of them locks),
    53 failed state or history saves.
- **PostgreSQL, not SQLite on `local-path`:**
  - Grafana can still move between nodes. Tied to one node by `local-path`, it couldn't report that
    node going down ("Node not ready"), and every kured reboot of that node would stop the alerting.
  - The repository's rule so far: apps that can use PostgreSQL do (Sonarr, Radarr, Prowlarr...);
    `local-path` is for those that can't (Jellyfin, Chaptarr).
  - The nightly `pg_dumpall` already covers it; `local-path` would need a backup job of its own.
  - CloudNativePG's image doesn't run in FIPS mode: `md5()` works there (checked), unlike on the old
    Bitnami server that kept Chaptarr off it.
  - The price: Grafana needs PostgreSQL to start, and PostgreSQL is on the NAS as well. With the NAS
    down the alerting is down, as it was with `grafana.db` on it. On a busy NAS PostgreSQL waits too,
    but its writers don't lock each other out: a slow write is slow, not an error.
- **How:**
  - The role `grafana` is declared in the Cluster (`managed.roles`, connection limit 20), with its
    password from the new 1Password item `grafana-postgres`, read into both `postgresql` (for
    CloudNativePG) and `monitoring` (for Grafana). The database is a CloudNativePG `Database` object
    (reclaim policy `retain`). The other apps' roles and databases were made by hand; this is the
    first one declared in Git. CloudNativePG leaves the roles it isn't given alone.
  - Grafana: `[database]` with `postgres-rw.postgresql.svc.cluster.local` (the new name, not the
    `postgresql.flux-system` ExternalName that the CloudNativePG plan retires), `ssl_mode = require`,
    at most 10 connections. The password comes in as `GF_DATABASE_PASSWORD`.
  - A `wait-for-postgres` init container that logs in as `grafana`, where `pg_isready` wouldn't. On the
    first rollout Flux applies the HelmRelease (`infrastructure`) a moment before the role and
    database (`configuration`); without it Grafana would crash-loop until they exist.
  - The NFS volume stays, for the plugins (430 MB, fetched once). The old `grafana.db` and its
    `.pre-grafana12`/`.pre-grafana13` copies stay on it, unused.
- **What was in `grafana.db`** (a copy of 13:18Z, 22 MB, `quick_check` ok):
  - Rebuilt from Git at the first start: the 10 dashboards, both folders, the 3 data sources, the 20
    alert rules, the 2 contact points and the policy.
  - Made again from `grafana-secret`: the one user, `admin`.
  - Copied by a one-off export ([docs/grafana-postgresql-history-export.yaml](docs/grafana-postgresql-history-export.yaml)):
    the alert history, 30,366 annotations (every state change since 2026-06-18) with their tags. The
    new database numbers the rules and dashboards afresh, so each row gets the id that its rule (by
    uid) and its dashboard have there. The SQL runs in one transaction and refuses to run twice.
  - Not carried over: the admin's session (log in again); each rule's current state (the rules start
    Normal and evaluate again, so an alert firing at the switch fires again after its `for` and mails
    again; none fired at 13:18Z); the notification log; 57 dashboard versions (the dashboards come
    from Git); `alert_instance` rows (stale since 11-12); cached plugin keys.
  - Nothing made in the UI: no API keys, service accounts, teams, playlists, library panels, stars,
    preferences, silences or hand-made annotations.
  - The "Alerts" folder gets a new uid. Nothing in the repository refers to it, but the alerts carry
    it as a label, so a Home Assistant notification open at the switch may not clear by itself.
- **Found:** `GF_<SECTION>_<KEY>__FILE` variables don't work on the distroless image: the regular
  image's entrypoint script reads them, and this one has none. A test admin password given that way
  stayed `admin`. Grafana reads plain `GF_*` variables itself, hence `GF_DATABASE_PASSWORD`.
- **Tested before the merge:**
  - Grafana 13.3.2 (this image) on PostgreSQL 18.6 (the Cluster's image), both in one throwaway pod,
    with this repository's dashboards, data sources and rules, and the notifications sent nowhere:
    728 migrations, everything provisioned, all 20 rules healthy and their state saved, no errors.
  - A rehearsal on a throwaway CloudNativePG Cluster (`local-path`), with this PR's role (from an
    Opaque Secret, as the 1Password operator makes them), `Database` object, `[database]` settings
    and init container. Grafana was started before the Cluster existed: the init container waited
    through "Host is unreachable" and `database "grafana" does not exist`, then Grafana started with
    no restart. Its connections use TLS 1.3.
  - The export pod from `docs/`, on the live volume, piped into the rehearsal Cluster's `psql`:
    30,368 rows in 3 seconds, each with its rule and dashboard; a second run refused. Through
    Grafana's API (first test): each rule's History shows its rows (Backup is stale 12, Node not
    ready 20, the Zeef rule 4), and the Error logs dashboard 804 annotations.
  - `flux build` of `configuration` and `infrastructure`; a server-side dry run (the CloudNativePG
    webhook included) of the Cluster, the `Database`, both `OnePasswordItem`s and the HelmRelease;
    `kubectl diff`: the Cluster only gains `managed.roles`, which CloudNativePG applies without a
    restart. Chart 14.6.1 rendered with these values. `validate.py` didn't run locally (no
    kubeconform); CI runs it. The test resources are deleted.
- **Before the merge:** the 1Password item `grafana-postgres` (vault Gembercluster), a Login with
  `username` = `grafana` and `password` = 32 letters and digits (no symbols: Grafana puts it into a
  PostgreSQL connection string, where spaces, quotes and backslashes would need quoting).
- **The merge:**
  1. Merge, then `flux reconcile kustomization configuration --with-source`. Grafana's old pod stops
     (`Recreate`); the new one waits in `wait-for-postgres` (`kubectl -n monitoring logs
     deploy/grafana -c wait-for-postgres` shows psql's reason) until the role and database exist, a
     minute or two.
  2. `kubectl -n postgresql get database grafana` says APPLIED `true`, and
     `kubectl -n postgresql get cluster postgres -o jsonpath='{.status.managedRolesStatus}'` lists
     `grafana` as reconciled.
  3. Grafana's log: `Connecting to DB` with `dbtype=postgres`, `migrations completed`, `finished to
     provision alerting` and `dashboards`, and no errors.
  4. Copy the history, with the four commands at the top of
     `docs/grafana-postgresql-history-export.yaml`: the export says how many rows, psql says
     `annotations_copied`. "imported already?" means it was.
  5. Log in at `https://grafana.lan.gemberkoekje.nl/grafana/` with the password in `grafana-secret`.
     A rule's History (Flux resource not ready, say) goes back to before the switch.
- **How to tell it worked** (Grafana's Explore on Loki, or the API proxy): over the next 24 hours,
  through the next 00:00–01:00Z (the NAS's snapshot and the nightly backups) or the next busy NAS,
  - `sum(count_over_time({namespace="monitoring", container="grafana"} |~ "database is locked|SQLITE_BUSY" [24h]))`
    is 0 (2305 before);
  - `sum(count_over_time({namespace="monitoring", container="grafana"} |= "Failed to evaluate rule" [24h]))`
    is 0, or only data source errors (4 before, all locks);
  - `sum(count_over_time({namespace="monitoring", container="grafana"} |~ "Failed to save alert rule state|Failed to save history batch" [24h]))`
    is 0 (53 before);
  - new trouble from PostgreSQL would show in
    `{namespace="monitoring", container="grafana"} |= "level=error" |~ "pq: |connection refused|too many clients|timeout"`.
- **Rollback:** revert the PR. Grafana opens the old `grafana.db` again, untouched since the switch;
  what it wrote to PostgreSQL in between stays there. The role and database stay too (retain).
- **Later:** after a few weeks, delete `grafana.db`, `grafana.db.pre-grafana12` and
  `grafana.db.pre-grafana13` from the volume, and `docs/grafana-postgresql-history-export.yaml`.

## 2026-11-29 — kasboek: a warning at 09:00 while below the burndown line

To understand this, read the `kasboek` group at the end of
[infrastructure/monitoring/grafana-alerting-provisioning.yaml](infrastructure/monitoring/grafana-alerting-provisioning.yaml)
(its header, and the route and `kasboek-morning` in `policies.yaml`), then [apps/kasboek/README.md](apps/kasboek/README.md), step 4.

- **What:** Grafana warns while Kasboek's balance is below the dashboard's salary-month burndown line (the line to
  € 0 on the day the next salary is due): by email and through Home Assistant on the phone, like every alert, at
  09:00 Amsterdam and once a day while it lasts.
- **How:** Kasboek serves the dashboard's own figures at `/metrics` (Kasboek repo, `Kasboek.WebApp/Metrieken.cs`):
  the difference, the balance, the target, how old the newest balance is and the days to the next salary, only
  while a salary month is running. Prometheus reads them every five minutes (job `kasboek`) with a bearer token
  from a new 1Password item, `kasboek-monitoring` (field `KASBOEK_METRICS_TOKEN`), copied into `kasboek` and
  `monitoring`. A separate item so `monitoring` never holds `kasboek-secrets` (database password, bank key).
  Caddy answers `/metrics` on the LAN name with a 404, so only the cluster reaches it.
- **The rule:** evaluated every 5 minutes; fires when the shortfall (the difference turned round) is above 0.
  Every query is `last_over_time(…[1h])`, so a Kasboek restart or a kured reboot (no figures for a few minutes)
  doesn't resolve the alert and fire it again. The figures change when Kasboek's bank pull runs at 06:00.
- **At 09:00:** a child route (matched on the rule's title) with `active_time_intervals: [kasboek-morning]`, a time
  interval from 09:00 to 10:00 in `Europe/Amsterdam` (so it follows summer time). Grafana flushes the group every
  `group_interval` (5 minutes), so the first flush after nine sends it, by 09:05 at the latest. `repeat_interval:
  12h` sits between the window's hour and the day: once per window, again the next morning. An alert that starts in
  the afternoon waits for the next morning.
- **No "resolved" as a rule:** Alertmanager drops a notification outside the route's active time instead of holding
  it, resolved ones included, and then forgets the resolved alert. The balance usually gets back above the line
  with the 06:00 pull, so the email and the phone's "Resolved" rarely come; Home Assistant's notification stays until
  dismissed or replaced by the next warning (same fingerprint).
- **Why not SQL or Infinity:** the target follows the shape of earlier salary months, worked out in Kasboek's C#
  from Marten's JSON documents; a query can't repeat that. Prometheus with a token file is what Home Assistant
  already does, and keeps the history.
- **Tested:** Kasboek's tests (216, 19 new for `/metrics`), and the endpoint run locally against PostgreSQL 16:
  401 without or with a wrong token (not redirected to the sign-in page), 200 in Prometheus's text format with
  it. The format parsed with `prometheus_client`. The rule's summary and description rendered with Go's
  `text/template` for four cases. `validate.py`'s syntax and Grafana checks pass; its flux, kubeconform and helm
  steps couldn't run here (CI runs them). Not run: Caddy's matcher, and Grafana itself (the time interval and the
  route are untested until the first morning).
- **Gotcha:** in the annotations, compare `$values.X.Value` with `0.0` and `1.0`: it is a float, and Go's
  templates refuse to compare a float with an int.
- **Before the merge:** the 1Password item `kasboek-monitoring` with `KASBOEK_METRICS_TOKEN` (`openssl rand -hex 32`).
- **The image, in the same change:** `09210c89` → `9d48d737`, the merge of Gemberkoekje/Kasboek#4 (`/metrics`).
- **After the merge:** the pod restarts once (Recreate) on the new image; `/metrics` answers 404 until the item
  `kasboek-monitoring` exists and the pod has started after it. Grafana's Alerting → Notification policies shows
  the route with `kasboek-morning` (if Grafana doesn't start, provisioning failed: check its log). Then: the
  `kasboek` target is up in Prometheus, `kasboek_burndown_difference_euros` in Grafana's Explore matches the
  dashboard's "€ x boven/onder de lijn", and `curl -sI https://kasboek.lan.gemberkoekje.nl/metrics` is a 404.

## 2026-11-29 — monitoring: a watchdog over Grafana, through a heartbeat to Home Assistant

To understand this, read the `watchdog` group at the top of `rules.yaml`, the contact point Heartbeat and its route
in [infrastructure/monitoring/grafana-alerting-provisioning.yaml](infrastructure/monitoring/grafana-alerting-provisioning.yaml),
then `template:` and the automation `grafana_watchdog` in [apps/home-assistant/configuration.yaml](apps/home-assistant/configuration.yaml),
and "Monitoring" in [apps/home-assistant/README.md](apps/home-assistant/README.md).

- **Why:** Grafana is the only thing that sends alerts; Prometheus has no Alertmanager. After the database move
  (entry above) the 1Password item `grafana-postgres` didn't exist, so neither did the Secret. From 13:45Z Grafana's
  new pod sat in `Init:CreateContainerConfigError`, every alert rule stopped, and nothing said so. The user found out
  only by asking whether a Kasboek alert would work. The item was made at 15:30Z, and Grafana was ready at
  15:38:44Z; its first start, the one that ran all 728 migrations, was killed once by the liveness probe while it
  was still loading plugins from the NFS volume, and the second went through.
- **What:**
  - Grafana: the rule **Grafana heartbeat** (group `watchdog`, every minute) always fires. It is a plain number (a
    math expression `1`, no data source), so a Prometheus or Loki outage doesn't stop it, with `Alerting` on NoData
    and on error as well. Its own route, first in the list and without `continue`, sends it only to the new contact
    point **Heartbeat** (a webhook to Home Assistant), never by email: `group_wait` 0s, `group_interval` 1m,
    `repeat_interval` 5m.
  - Home Assistant: a trigger-based template sensor, `sensor.grafana_heartbeat`, keeps the time of the last
    heartbeat (restored after a restart, kept out of the recorder so it doesn't fill the logbook).
    `binary_sensor.grafana_alerting` (device class problem) turns on after 15 minutes without one. The automation
    **Grafana watchdog** makes a notification under the bell and pushes "Grafana's alerting is down" to every phone
    (`notify.notify`, like the alerts), and "Grafana's alerting is back" with the same tag when heartbeats return.
  - The heartbeat's webhook ID is `GRAFANA_WEBHOOK_ID` plus `-heartbeat`: Grafana's contact point builds the URL
    with `$__env{GRAFANA_WEBHOOK_ID}-heartbeat`, Home Assistant's deployment the variable
    `GRAFANA_HEARTBEAT_WEBHOOK_ID` with Kubernetes' `$(GRAFANA_WEBHOOK_ID)-heartbeat`. No new secret, no
    1Password step: the outage this guards against came from exactly such a step being missed.
- **Why a heartbeat, not Home Assistant polling `/api/health`:** polling would catch a pod that can't start or keeps
  crashing, but not a Grafana that runs while its alerting has stopped (rules not evaluating, as on the SQLite
  nights; its Alertmanager or notifier broken; the webhook ID wrong). The heartbeat takes the alerts' own path:
  evaluation, Grafana's Alertmanager, the webhook. Chosen by the user from three options; the third, an outside
  dead-man's switch (healthchecks.io or the like) as a second receiver on Heartbeat, would also cover Home Assistant
  being down at the same time and the whole house offline. Not done: it needs an account with an outside service.
- **Timing:** Alertmanager looks every `group_interval` and resends once `repeat_interval` has passed since the last
  send, so a heartbeat arrives every 5m25s in practice (measured below). 15 minutes is two missed heartbeats
  plus slack, and longer than a Grafana restart or a node reboot takes. So the warning comes 15 to 16 minutes after
  the last heartbeat.
- **Home Assistant restarting:** the problem sensor counts from the heartbeat sensor's `last_changed`, which is the
  last heartbeat or, after a restart, the moment the restored state came back. So a restart gives Grafana 15 fresh
  minutes instead of warning about the time Home Assistant itself was away. Without the webhook ID (no 1Password
  item), or with a sensor that never received one (`unknown`), it warns 15 minutes after the start: rightly, as no
  alert reaches Home Assistant then either.
- **Gotchas:**
  - Grafana accepts a rule whose only query is a math expression (`type: math`, `expression: "1"`): it evaluates
    as firing, health ok. No data source or `vector(1)` needed.
  - A variable in a Home Assistant script holding a datetime reaches the next template as text, so the
    notification's "the last one came at" is worked out in a single template.
  - Kubernetes leaves `$(VAR)` as written when `VAR` comes from a missing optional secret (checked in a throwaway
    pod), so without the item the heartbeat ID is literally `$(GRAFANA_WEBHOOK_ID)-heartbeat`.
  - It shows as firing in Grafana's alert list all the time; that is it working.
- **What it doesn't see:** Home Assistant down too (the rule "Prometheus can't read Home Assistant" emails, if Grafana
  is up), Grafana's email side (only the webhook path is tested), the whole house offline. If Grafana comes back while
  Home Assistant is restarting, the phone keeps the "down" push (the problem sensor starts off, so no "back").
- **Tested** locally in Docker, both containers on one network, Home Assistant answering under the Service's
  name:
  - Grafana 13.3.2-distroless (the cluster's image) with this repository's three alerting files, both data
    sources pointing nowhere, and `GRAFANA_WEBHOOK_ID` set. Home Assistant 2026.11.2 with this `configuration.yaml`
    (recorder on SQLite) and the two webhook variables as Kubernetes builds them.
  - Grafana provisioned everything. Grafana heartbeat was firing with health ok. Its alert went to the receiver
    Heartbeat only, while the DatasourceErrors of the other rules went to Email, as before.
  - Heartbeats reached Home Assistant at 15:28:27, 15:33:52, 15:39:17 and 15:44:42Z: every 5m25s. The first came
    47 s after the rule first fired.
  - A restart of Home Assistant at 15:32Z restored the heartbeat as 15:28:27 with `last_changed` at the restart,
    and the problem sensor stayed off.
  - Grafana stopped at 15:45:02Z. The problem sensor turned on at 16:00:05 (15m23s after the last heartbeat).
    The automation made the notification "Grafana's alerting is down … The last one came at 15:44 on 29-11" and
    called `notify.notify` with the tag; the trace finished without errors (no phone in the test, so no push;
    the test's time zone was UTC, the real one shows local time).
  - Grafana started again at 16:11:19Z. The heartbeat came at 16:11:40, the sensor went off, and the automation
    dismissed the notification and sent "Grafana's alerting is back" with the same tag.
  - Rendered in that Home Assistant: the "None has ever arrived." branch, and a missing sensor giving off.
    `check_config` passed.
  - The Kubernetes expansion was checked in a throwaway busybox pod: `$(A)-heartbeat` became `abc123-heartbeat`,
    and `$(B)-heartbeat` stayed as written with `B` from a missing optional secret.
  - `GRAFANA_WEBHOOK_ID` is the same in `monitoring` and `home-automation` (compared by hash), so the live IDs
    match.
  - `validate.py`'s syntax, Flux build, reference and Grafana checks pass (kubeconform and helm not run here;
    CI runs them). The test containers, images and pod are deleted.
  - Not tested: a push to a real phone (the same `notify.notify` call as the alerts, which do arrive), and the
    live cluster: the merge is that test (see "After the merge").
- **After the merge:** Home Assistant restarts by itself (content-hashed ConfigMap). Grafana only reads alert
  provisioning at startup: `kubectl -n monitoring rollout restart deployment grafana`. Then Developer tools →
  States shows `sensor.grafana_heartbeat` updating every 5 or 6 minutes and `binary_sensor.grafana_alerting`
  `off`; Grafana's alert list shows Grafana heartbeat firing, and Notification policies the Heartbeat route first.
  Without that restart Home Assistant warns 15 minutes after its own start, "None has ever arrived".

## 2026-11-30 — AudioBookRequest: a request for a book Chaptarr already has is monitored and searched

- **What was wrong:** ABR showed 63 of its 69 requests as "fulfilled", yet Audiobookshelf held only the 5
  books on disk. ABR hands a request to Chaptarr with `POST /api/v1/book` and marks it fulfilled on the answer.
  Adding an author also adds their whole bibliography to Chaptarr, unmonitored. A request for one of those
  books is posted again; Chaptarr answers 201 but only refreshes the author. The book stays unmonitored and
  is never searched, so only the first request per author worked. The 2026-11-25 Discworld batch left 43
  books like that (book lookup returns them with their Chaptarr `id`; ABR's log shows 201 for each).
- **Fix:** our copy of ABR's `app/internal/chaptarr/client.py`
  ([apps/zeef/audiobookrequest-chaptarr-client.py](apps/zeef/audiobookrequest-chaptarr-client.py)),
  mounted over the image's file from a `configMapGenerator` ConfigMap (content-hashed, so a change restarts
  the pod). When the lookup returns a book Chaptarr already has, ABR now runs `PUT /api/v1/book/monitor`, then
  reads the book back and, only if it is monitored, sends a `BookSearch` command. If Chaptarr doesn't monitor
  it, the request fails visibly (not fulfilled, failure notification) instead of passing silently. New
  authors' books still go through `POST /book` as before.
- **Base:** the file is ABR 2.0.1's, which is identical to upstream `main` (and 2.0.3) apart from the fix.
  When an ABR release includes the fix, drop the mount, the volume and the generator entry; otherwise the
  mount keeps shadowing upstream's file.
- **Tested:** upstream's test suite on the patched file (`tests/test_chaptarr.py`: 11 of 12 pass, 2 of them
  new; the one failure, `test_chaptarr_settings_page`, fails the same without the change, on Windows),
  ruff and basedpyright clean. The two new tests fail on the unpatched file. `kubectl kustomize apps/zeef`
  renders the ConfigMap and the Deployment points at its hashed name; server-side dry run passes.
- **Live test after the merge (2026-11-30):** the new pod (rolled out ~2 minutes after the merge) loads the
  mounted file. The Making Money request (ASIN B002V0Q7KE, Chaptarr book 420, unmonitored) handed over
  again with ABR's own `start_chaptarr_download`, in the pod: ABR logged "existing book monitored and
  searched"; Chaptarr showed the book monitored, searched it at once (12 indexers, 11 releases), sent one
  from Knaben to qBittorrent (956 MB), imported 72 files to `Audiobooks/Terry Pratchett/Making Money - Full
  Cast/` at 09:50, and Audiobookshelf listed it within 10 seconds. Request to library: about 3½ minutes.
- **Not fixed by this:** requests already marked fulfilled stay as they are (re-hand them to Chaptarr once
  this is live). And Chaptarr itself never re-searches missing books (its only scheduled search is RSS); that
  is Cleanuparr's Seeker, where Chaptarr isn't switched on yet.

## 2026-11-30 — Chaptarr: RSS sync off, after every sync ran out of memory

To understand this, read the comment on the `resources` of the `chaptarr` container in
[apps/zeef/chaptarr.yaml](apps/zeef/chaptarr.yaml), then the entry "Chaptarr: memory limit 1Gi → 2Gi"
(2026-11-28) and the AudioBookRequest entry above.

- **What happened:** from 09:09Z Chaptarr hung. Its UI and API timed out (`/ping` readiness failures,
  Kestrel's "thread pool starvation" warnings, `GET /api/v1/queue` failing), the CPU stayed at its 1-core
  limit for the length of each sync, and the process crashed twice (about 09:55Z and at 10:25Z, reason
  `Error`, not `OOMKilled`). Between syncs it answered again.
- **Why:** an RSS sync (every 15 minutes, 900–1,000 releases from 12 indexers) maps every release onto the
  library (`DownloadDecisionMaker.PrepareRssMappings` → `EditionFtsRepository.RecallBooks`) and loads the
  candidate books with their `Chapters` column. Between 08:56Z and 09:08Z Chaptarr imported about 25 of the
  re-handed Discworld requests (entry above), several of them split into many files (Maskerade 120, Thief
  of Time 137). The sync at 08:54Z (1,014 releases) finished in 15 seconds; the one at 09:09Z (986) ran out
  of the .NET heap (75% of the 2Gi limit, about 1.5 GiB): `System.OutOfMemoryException` under "Couldn't
  map RSS release", also in the parsing of the `Chapters` column. Every sync after it did the same; the one
  at 10:58Z peaked at 1.74 GiB with 32 failed mappings. Overnight, before the imports, the syncs already
  held about 1.1 GiB. Docker Hub has nothing newer than 0.9.1000.
- **What RSS was worth:** 1,942 RSS syncs in 21 days (Loki), one of which grabbed a release (11-28,
  17:17Z). The books come from searches: ABR's requests, adding an author, manual searches.
- **The change:** RSS Sync Interval 0 in Chaptarr (Settings → Indexers → Options), set by hand at about
  11:10Z. The setting lives in `chaptarr.db`, not in the manifests. Read back with `sqlite3 -readonly`:
  `Config.rsssyncinterval` is 0 and `ScheduledTasks` has `RssSyncCommand` at interval 0; the last sync ran
  at 11:05Z. In the repo only the comment on the limit changes; the limit stays 2Gi.
- **What it costs:** Chaptarr now has no scheduled search at all (its only one was RSS, see the entry
  above). A wanted book that isn't on an indexer when it's requested stays missing until someone searches
  (Wanted → Missing) or Cleanuparr's Seeker is switched on for Chaptarr. A book search is small: about 10
  releases per book this morning.
- **Not measured:** whether a large import batch alone comes near 2Gi. This morning's imports overlapped
  with the RSS syncs.
- **To check:** no "Starting RSS Sync" in Chaptarr's log after 11:05Z, and over the next days no restarts,
  no `OutOfMemoryException`, and no more of the readiness probe failures (353 between 11-28 22:12Z and
  11-30 10:45Z).

## 2026-11-30 — Dependabot: four patch bumps merged; the postgres clients follow the server's major

To understand this, read the `postgres` rule in the `ignore:` block of
[.github/dependabot.yml](.github/dependabot.yml), then the comment above the image in
[infrastructure/postgresql-backup/backup-cronjob.yaml](infrastructure/postgresql-backup/backup-cronjob.yaml).

- **Merged** (CI green, release notes read; Flux applied them at about 11:20Z): dockhand v1.0.59 (#296),
  Home Assistant 2026.11.3 (#297), Cleanuparr 2.11.3 (#298) and the lan-proxy restart job's kubectl
  v1.37.3 (#300). The three Deployments rolled out and run. Home Assistant's only error is the known
  habluetooth one.
- **#295 (postgres 17/18 → 19) is closed** in favour of this change.
  - The init containers only run `pg_isready` (Grafana's runs `psql`), so their version hardly matters.
    But the PR also moved the nightly `pg_dumpall` to 19, against an 18.6 server. A newer client can dump
    an older server, but PostgreSQL only promises that a dump loads into the same or a newer major, and a
    restore goes into the 18 server.
  - So every `postgres` image is now on the server's major, 18. The eleven init containers on 17 move up.
    The backup job and Home Assistant's init container were already on 18.
  - Dependabot skips postgres majors. With the floating `18-alpine` tag it has nothing else to offer for
    postgres.
  - **When the Cluster moves to 19,** bump all thirteen `image: postgres:` lines in the same change.
- **#299 (Recyclarr 9.0.0) is left open:** a major release in which the image runs a server instead of one
  command and exiting, which is what the CronJob relies on. It's being looked at separately.
- **On merge:** eleven Deployments restart, because the init container is part of the pod template:
  armabotcs, curatool, spacetraders-api, Grafana, and Zeef's AudioBookRequest, Bazarr, Cleanuparr,
  Prowlarr, Radarr, Seerr and Sonarr. Each waits for PostgreSQL as before.
- **Checked:** the edited YAML parses, and CI's `validate.py` and `check_images.py` run on the pull
  request.

## 2026-11-30 — Recyclarr 9: the CronJob runs the CLI, which starts a private server per run

To understand this, read the comment above `args` in [apps/zeef/recyclarr.yaml](apps/zeef/recyclarr.yaml),
then the entry "Zeef: a TRaSH anime profile in Recyclarr" (2026-11-07).

- **Why #299 couldn't go in as it was:** Dependabot's bump 8.8.1 → 9.0.0 only changed the tag, and CI
  only checks manifests and that the tag exists. Recyclarr 9's image runs a long-lived server (HTTP API on
  7982, health and metrics on 7983, its own sync schedule), and its `entrypoint.sh` refuses v8-style
  container arguments. Our `args: ["sync"]` would print a pointer to `docker exec` and exit 1, so every
  nightly run would have failed.
- **The change:** the CronJob stays. It runs `args: ["recyclarr", "sync"]` with `RECYCLARR_SERVER_URL`
  set to an empty string.
  - The image sets that variable to its own server (`http://127.0.0.1:7982`), so that `docker exec` talks
    to it. With it empty and no `cli.yml`, the CLI starts `recyclarr-server --ephemeral=true` as a child
    process, with a one-time API key, an in-memory database and no schedule. It syncs through it, stops
    it and exits with the sync's status. Source: Recyclarr's ADR-010 and `ServerConnectionFactory`.
  - The entrypoint passes anything that doesn't start with a CLI verb through to `exec`, so tini stays
    PID 1 and reaps the child server.
  - `RECYCLARR_STATE_DIR=/work/state`: logs, the guide clones and the state all go to the `/work`
    emptyDir. As before, nothing survives a run. Every run takes over the existing custom formats and
    profiles by name ("already existed … Recyclarr now manages it"). That was a warning in 8.x and is an
    info line now, about 125 of them per run.
  - `/config` holds only `recyclarr.yml`. 9.0 no longer creates `configs/`, `includes/` or `settings.yml`,
    and it still reads `recyclarr.yml` from the root of the config directory. The schema comment points
    at `v9`.
- **Not chosen: a Deployment or the new official Helm chart.** Both run the server all day for a sync
  that takes seconds. They need an API key of at least 32 characters (a new 1Password field), a PVC for
  the state directory (`server.db`), and for the chart a HelmRelease. Switch to the chart if a later
  version drops the one-shot path.
- **Other breaking changes, checked:**
  - The stricter sync (unknown custom format, CF group skip, quality or profile `trash_id` now fails)
    passes with our config against the current guide. No diagnostics were printed.
  - SSE4.2/POPCNT: all three nodes are Haswell i3s (4130, 4160) and have both flags.
  - `RECYCLARR_CREATE_CONFIG`, `RECYCLARR_LOG_LEVEL` and `CRON_SCHEDULE` were never set here.
- **Tested** with a throwaway Job in `zeef` (the CronJob's template with the 9.0.0 image, then deleted):
  - `recyclarr sync --preview` against the live Sonarr and Radarr: exit 0, "Instance movies/series finished
    with status Succeeded; changes: none". It ran 31 s including the image pull, within the 384Mi limit.
  - `--instance doesnotexist`: exit 1, so the Job fails, as a failed sync should.
- **After the merge:** run it once (`kubectl -n zeef create job --from=cronjob/recyclarr recyclarr-manual`)
  and check for "Succeeded" for both instances and exit 0.

## 2026-12-01 — klaverjas: table sheet totals as on Dad's own sheet (image bump)

- **The image:** `48ab8d06` → `7b5e8e7c`, the merge of projects#302. The printed table sheet's bottom block now copies Dad's
  own sheet: the 2592 row is the points, then "Roem Totaal" (with "← Roem") and "Eindtotaal" in the Punten column, and a
  Pitten box beside it. The players had trouble filling in the old block.
- **After the merge:** the pod rolls; `curl -s https://samenspelers.gemberkoekje.nl/healthz` says ok. No new settings.

## 2026-12-01 — klaverjas: an absent substitute, and surnames first (image bump)

- **The image:** `7b5e8e7c` → `f97a65f6`, the merge of projects#303 (Dad's third feedback).
- **The fix:** Dad couldn't save 30 November: a substitute who had a card was already on the entry screen, didn't play, and
  had no Afwezig. A substitute's row now has Afwezig, and an absent substitute is left off the evening.
- **The order:** every list is sorted by surname, without the tussenvoegsel, as in Dad's own member list.
- **After the merge:** the pod rolls; `curl -s https://samenspelers.gemberkoekje.nl/healthz` says ok. No new settings.

## 2026-12-02 — klaverjas: table sheets on A4 portrait, without the overview (image bump)

- **The image:** `f97a65f6` → `cf5fd521`, the merge of projects#306. It also carries projects#305, which was merged
  but not deployed.
- **Portrait print (#305):** every printed page is A4 portrait now. The two A5 sheets are turned a quarter on each
  page. Dad's print had come out portrait, with one and a half sheets per page.
- **Split numbers (#305):** they end 5 mm above the totals, without the "Verdeling" heading.
- **Overview (#306):** the print no longer has the table plan overview, which Dad doesn't use. The button is now
  "Tafelbriefjes printen".
- **After the merge:** the pod rolls; `curl -s https://samenspelers.gemberkoekje.nl/healthz` says ok. No new settings.

## 2026-12-02 — geneaducatie: three header-bar ideas on /bovenbalk

- **Why:** the NGV look of the first mock is dropped (the NGV contact didn't want the resemblance). The
  user's own idea is a green header bar with puzzle pieces cut out and old children's portraits behind
  them. `bovenbalk.html` shows three versions (a calm row, scattered pieces, a laid jigsaw with pieces
  missing), each at full width and in a phone-sized frame. The portraits are drawn placeholders.
- **Change:** the page joins the `geneaducatie-site` ConfigMap (`kustomization.yaml`) and the "site"
  volume's items (`deployment.yaml`). The Caddyfile gets `try_files {path} {path}.html`, so
  `/bovenbalk` works without `.html`. The first mock stays at `/`.
- **Checked:** `flux build kustomization apps --dry-run` passes; the ConfigMap holds both pages and
  the Caddyfile, and the Deployment mounts `bovenbalk.html`.
- **After the merge:** https://geneaducatie.gemberkoekje.nl/bovenbalk and
  https://gemberkoekje.nl/geneaducatie/bovenbalk show the three bars; `/` still shows the first mock.

## 2026-12-03 — router: the MikroTik hAP ax³ as OpenTofu, applied by tofu-controller

- **Why:** the router becomes code too. A MikroTik hAP ax³ is to replace the Odido Zyxel DX5401-B1, straight on
  the ONT (Odido fibre: VLAN 300, DHCP). `router/` copies the Zyxel's settings, read from its pages on 2026-12-03:
  192.168.1.1/24, DHCP .2–.199 with 1.1.1.1/8.8.8.8, the 13 reservations, 80/443 to Traefik, the two Wi-Fi
  networks (WPA2/WPA3). The router isn't in place yet; MAP.md says so.
- **How it reaches the router, without a PC** (the PC has no Wi-Fi, and the laptop shouldn't be needed):
  - `router/bootstrap.rsc`: from the phone, the router fetches it from GitHub and runs
    `/system reset-configuration ... keep-users=yes run-after-reset=bootstrap.rsc`. It brings up the internet,
    the wired LAN, DHCP, the firewall and HTTPS, and has no secrets: only the Zyxel's WAN MAC, which the user
    chose to keep in Git.
  - tofu-controller (`infrastructure/tofu-controller`, chart 0.17) applies the rest: the Terraform object
    `flux-system/mikrotik-router` (`configuration/router-terraform.yaml`) with `approvePlan: auto`. It runs on
    every new commit on `main` (it watches the GitRepository) and every hour, which also puts back changes made
    by hand. `suspend: true` until the cables are moved; the user flips it in the GitHub app.
  - `bootstrap.tf` imports what the bootstrap made, found by name or comment (the routeros provider's
    `field=value` import IDs). The radios can't be created, only imported.
- **Changes against the Zyxel:** the pool skips .50–.99 (the reservations). WPS off. UPnP/NAT-PMP off: the Zyxel
  had mappings for Tailscale (UDP 41641 to .201), the NAS's torrent client (6881 to .211, now a fixed forward) and
  something on .128 (UDP 9308); `local.enable_upnp` turns it back on. IPv6 stays off, as on the Zyxel's LAN.
- **Secrets:** this repository is public, so the router's login, the Wi-Fi names and passwords and the
  reservations' MACs are in the 1Password item `mikrotik-router` (Gembercluster); Git keeps the names and
  addresses. The OpenTofu 1Password provider reads it through Connect (`OP_CONNECT_HOST`/`OP_CONNECT_TOKEN` on
  the runner pod, the token from Connect's own Secret `onepassword-token`). The state, with every value in plain
  text, is tofu-controller's default: the Secret `flux-system/tfstate-default-mikrotik-router`. The runner's
  RBAC is limited to `flux-system` (`runner.serviceAccount.namespacedRoleBindings`).
- **Gotchas:**
  - Hairpin NAT is required: cert-manager checks HTTP-01 challenges through the public address from inside the
    cluster.
  - The provider creates firewall rules in any order: `routeros_move_items` orders the filter rules.
  - `bootstrap.rsc` and `bootstrap.tf` must agree on names and comments, and a resource the bootstrap doesn't
    make must not get an import block. After a new bootstrap, delete the state Secret so the imports run again.
  - OpenTofu's `tofu test` crashes on import blocks, even with `override_resource` ("Importing is not supported
    in testing context"); Terraform's doesn't. The imports are `for_each` over `var.adopt_bootstrap`, which the
    tests set to false.
  - The 1Password data source drops fields outside a section; the item's fields all sit in sections. Mock
    providers can't fake its `section_map`, so the lookups are a module that `tests/` replaces with
    `override_module`.
  - No backend block in `router/`: tofu-controller writes its own as `backend_override.tf` (kubernetes,
    `secret_suffix` = the object's name). The README's PC route uses a gitignored `backend_local.tf` with the
    same values.
  - The tf-runner v0.17.0 image has OpenTofu 1.12.1 (its `runner.Dockerfile`); the CI job uses the same.
  - The chart installs the AWS package by default (`awsPackage.install`); turned off.
- **Checked:** `tofu fmt`, `validate` and `test` with OpenTofu 1.12.1 and 1.13.11: a plan against mock providers
  with made-up secrets (MACs in capitals, ether1's MAC, eight filter rules, a reservation without its MAC stops
  the plan). routeros provider 1.99.1, onepassword 3.4.1. `scripts/validate.py` passes, with the Terraform
  object checked against its schema and the tofu-controller chart rendered. The state's name and the backend file
  read from tofu-controller's v0.17.0 source.
- **Not tested:** against a real router, the real 1Password item, or tofu-controller in the cluster; none is
  reachable from here. VLAN 300 comes from user reports, not from Odido. Of the phone steps, the update commands,
  the reset options and their two-minute limit, and `/interface wifi radio print detail` are checked against
  MikroTik's documentation; none is tried on the router.

## 2026-12-03 — home-assistant: the living-room airco, steered by the Shelly (UI only)

- **Why:** the new Sinclair airco (a Gree unit, Ewpe Smart app) should heat to the living room's temperature,
  not to its own sensor's. That sensor sits near the ceiling: at the first reading the airco said 21 °C while the
  Shelly H&T said 19.2 °C.
- **What:** all of it in the UI, so no manifest changes; the README has a new section, "The airco and the Woonkamer
  thermostat", with every setting and why.
  - Gree Climate (built in) found the airco at 192.168.1.46 by broadcast. Checked first from inside the pod with
    `greeclimate` 3.5.2: it binds with the newer GCM cipher and reports its state locally.
  - Versatile Thermostat 10.6.6 (Marketplace) makes the thermostat "Woonkamer" over the airco: room temperature from
    the Shelly, Medium self-regulation, at most one setpoint change per 15 minutes and whole degrees, AC mode on,
    auto fan off. The user picked it over a home-made offset automation in `configuration.yaml`.
  - The form requires an outdoor temperature sensor and there was none: `sensor.buitentemperatuur` is a template
    helper on `weather.thuis` (Met.no).
- **Gotchas:**
  - Creating the thermostat switched the airco off (it starts in `off`), with every preset at 30 °C. Presets set
    through Developer tools → Actions, then heat + comfort. The airco was off from 09:54 to 09:57.
  - The airco beeps at every command and Gree Climate can't turn that off (`greeclimate` has a `buzzer` property,
    the integration doesn't expose it): hence the 15-minute minimum and the 1° threshold.
  - The Shelly reports about every 6 minutes on USB power; on battery the regulation would be much slower.
- **Checked:** after switching on, Woonkamer read 19.7 °C, target 21 (comfort), and sent 23 °C to the airco, which
  heats again. Not yet checked: how the regulation behaves over hours (it may need Strong if Medium's 2° isn't enough).

## 2026-12-03 — home-assistant: a warning when the living room's Shelly goes quiet (UI only)

- **Why:** the user asked what the Woonkamer thermostat does without its thermometer. Read in Versatile Thermostat
  10.6.6's code: it ignores `unavailable`/`unknown` and keeps the last reading; for a thermostat over a climate the
  safety mode is hard-coded off (`should_climate_be_in_safety = False`, issue #99), so the 60-minute "safety delay"
  in its form does nothing here. The regulation keeps running every cycle on the frozen value and its correction
  runs to Medium's 2° limit (airco at 23 or 19 for a target of 21). Nothing tells you.
- **What:** the automation "Shelly woonkamer stil" (id `shelly_woonkamer_stil`, in `automations.yaml` on the PVC):
  a template trigger on the Shelly's "Laatst gezien" (older than 30 minutes, or the temperature
  `unavailable`/`unknown`; held for 5 minutes against start-up blips), a persistent notification and a push via
  `notify.notify` (tag `shelly_woonkamer_stil`), then a `wait_template` until it reports again, which dismisses the
  notification and replaces the push with "weer terug". README, "The airco and the Woonkamer thermostat".
- **How it was added:** written into `automations.yaml` with Home Assistant's own YAML dumper (a backup
  `automations.yaml.bak-1796289196` next to it), then `automation.reload` from Developer tools: no restart needed.
- **Checked:** "Laatst gezien" updates at every report, about every 6 minutes, also when the temperature stays
  the same. The trigger template rendered False at 4.6 minutes since the last report, and True with a 2-minute
  threshold and for an `unavailable` sensor. A manual run went through all seven steps in 0.4 s; the push carried
  the rendered message ("Geen temperatuur meer sinds 03-12 10:10 ..."). Not tested: a real outage of the Shelly.

## 2026-12-03 — home-assistant, router: the airco on a DHCP reservation, and the setpoints it missed

- **Why:** the airco's display stayed on 23 while Woonkamer asked for 21. The user had just given it a DHCP
  reservation on the Zyxel, 192.168.1.80; the old lease .46 no longer answered (no ping, ARP failed), and Gree
  Climate was still sending there.
- **What:**
  - Reloaded the Gree config entry from Developer tools (`homeassistant.reload_config_entry`), so it found the
    airco on .80 at once instead of at its next 5-minute scan. It then read setpoint 23.
  - Woonkamer didn't send again: Versatile Thermostat 10.6.6 compares its new value with what it last sent (21),
    not with the airco's setpoint. Set the airco to 21 (its `regulated_target_temperature`) with
    `climate.set_temperature` on `climate.580d0d3b3839`; "follow underlying" is off, so Woonkamer ignored that.
  - README: the address, the gotcha, why the display isn't the room target, comfort now 20 (changed by the user
    today), and the "follow underlying" row. That row said a change on the remote is undone at the next regulation;
    the code says otherwise (see the row). MAP.md: the reserved range now reaches .80. The plan's device row: .80.
- **Checked:** read straight from the airco on .80 with greeclimate 3.5.2, from inside the pod: `Pow` 1, `Mod` 4
  (heat), `SetTem` 21.
- **Router:** `router/network.tf` gets the reservation too (`"Airco" = "192.168.1.80"`), so the MikroTik keeps
  it when it replaces the Zyxel; the test's made-up item has a MAC for it. The Terraform object is still
  suspended, so merging changes nothing on a router. **Before un-suspending it:** add a field `Airco` with the
  airco's MAC to the `dhcp` section of the 1Password item `mikrotik-router`, or the plan stops on it.
- **Checked (router):** OpenTofu isn't installed here, so `fmt`, `validate` and `test` are left to CI's `router`
  job.

## 2026-12-03 — home-assistant: the airco lower at night and in an empty living room (UI only)

- **Why:** the user asked for a lower target at night and when they're not home, on the presence sensor (the
  SenseGuard, "Sonoff Abitch" in Home Assistant). Their choices: night 23:00–08:00, eco (18 °C) for both.
- **What:**
  - The schedule helper "Airco overdag" (`schedule.airco_overdag`): 08:00–23:00, every day. Made in the UI, so
    it's in `.storage/schedule` on the PVC.
  - The automation "Airco woonkamer zuinig" (id `airco_woonkamer_zuinig`, `automations.yaml` on the PVC, written
    with Home Assistant's YAML dumper, backup `automations.yaml.bak-1796291639`, then `automation.reload`). It
    runs when the schedule changes, when the living room has been empty for `leeg_minuten` (60), when the
    sensor sees someone, and at start-up. It works out comfort (daytime and someone in the room in the last
    hour) or eco, and only moves between those two: eco from anything but eco or frost; comfort only from eco.
    So a temperature set by hand survives until night or an empty room. Nothing while Woonkamer is off.
  - README, "The airco and the Woonkamer thermostat": what it does and where the hour and the times are.
- **Choices:**
  - The SenseGuard sees the living room, not the house: an hour in the bedroom counts as away. The user chose it
    over the phone's location (`person.gemberkoekje`, which reports fine: 319 updates in three days).
  - An hour, not 30 minutes: in the sensor's first week (since 2026-11-28), of 156 empty spells starting
    between 08:00 and 23:00, 122 were under 5 minutes, 18 over 30 minutes and 7 over an hour. The 30–60 minute
    ones are short trips; dropping the setpoint for their last few minutes saves nothing and costs two beeps.
  - A sensor that's `unavailable` doesn't count as empty, so a broken sensor leaves the daytime warm.
  - `trigger_variables` reach the actions too (`components/automation/util.py` folds them into the run's
    variables when there's no `variables:` block), so the hour is set in one place.
  - Summer: nothing extra. Woonkamer keeps separate cooling presets (comfort 24, eco 26), so with Woonkamer
    switched to cool the same automation keeps the empty room warmer.
- **Checked:** a run by hand in the daytime with the user in the room: comfort wanted, comfort set, nothing
  sent (trace: `overdag` true, `leeg` false). With Woonkamer put on eco by hand, a run set comfort again, and
  the airco itself read back `SetTem` 21 (Woonkamer's regulated value): a preset change does make Versatile
  Thermostat send. Not seen yet: the switch to eco at 23:00 or after an empty hour; its trace will show it.

## 2026-12-03 — home-assistant: the airco switches between heating and cooling by itself (UI only)

- **Why:** the user asked whether Woonkamer switches from heating to cooling on its own, knowing the outside
  temperature. It doesn't: Versatile Thermostat uses the outside temperature only in its regulation (`k_ext`).
  Its "auto" mode passes the choice to the airco, which decides on its own sensor near the ceiling (about 2°
  high), so it could cool a room that's fine.
- **What:** the automation "Airco woonkamer verwarmen of koelen" (id `airco_woonkamer_seizoen`,
  `automations.yaml` on the PVC, backup `automations.yaml.bak-1796292258`, then `automation.reload`). At 07:00 it
  reads today's high from Met.no (`weather.get_forecasts`, daily, `forecast[0].temperature`): 24 °C or more and
  Woonkamer on heat → cool; 16 °C or less and on cool → heat; a push via `notify.notify` either way. Nothing
  when Woonkamer is off or on auto, dry or fan only. README, "The airco and the Woonkamer thermostat".
- **Choices:**
  - First written on the room (Shelly above 25 °C or below 19 °C for an hour) as well as the outside; the user
    preferred the outside alone. On the temperature *now* that flips daily in spring and autumn (warm
    afternoon, cold night), so it uses the day's forecast high, once a day. 16–24 °C is the band where nothing
    changes; a living room rarely needs cooling below a 24 °C day.
  - At 07:00, so the mode is right before the day starts; a restart that misses 07:00 skips that day.
- **Checked:** Woonkamer put on cool by hand kept its preset (comfort) and took the cooling value (24 °C; the
  airco in cool mode at 26, not cooling a 20 °C room). A run by hand then read a high of 8.8 °C, took the
  "back to heat" branch, ran the push, and the airco read back heat at 21. Not seen yet: a real 07:00 switch.

## 2026-12-03 — Zeef: Radarr ranks foreign-dub releases lower (Language: Extra Audio, MULTi)

To understand this, read the `radarr:` section and the `settings.yml` key in
[apps/zeef/recyclarr.yaml](apps/zeef/recyclarr.yaml), then the entries "Zeef: a TRaSH anime profile in
Recyclarr" (2026-11-07) and "Recyclarr 9: the CronJob runs the CLI" (2026-11-30).

- **Why:** Coyote vs. Acme (Radarr movie 10) came in as `Coyote.Vs.Acme.2026.1080p.BDRip.NiTrID`, a Russian
  HDRezka rip. Its audio is rus/rus/eng, with a Russian dub as the default track and a forced Russian subtitle,
  so Jellyfin played it in Russian. Radarr's profile had no language rule at all.
- **What Radarr knew, from its history:**
  - At the grab (from TorrentDownload) it parsed the languages as English only. The title names no language,
    and Radarr then falls back to the film's original language. No language rule could have stopped this grab.
  - At the import it read the audio tracks (Radarr 6 takes a file's languages from media info) and stored
    Russian + English.
  - Two more of the 8 files have the same problem. Onward is French + English: `MULTi` was in the title, but
    Radarr parsed it as English only. Project Hail Mary is Italian + English: the title said `iTA ENG`, and
    Radarr parsed both at the grab. All 9 films have English as their original language.
- **The guide has no rule for this.** Its Radarr `[Optional] Language Profiles` group
  (`13856622cf7a6c9925d3a83f8812d679`, the counterpart of the one Sonarr adds) has "Language: Not Original"
  (`d6e9318c875905d6cfb5bee961afcea9`), which matches when the original language is missing. Russian + English
  contains English, so it doesn't match, and the profile's language setting (Original) already rejects releases
  without the original language. Not added. The guide's MULTi (`4b900e171accbfb172729b63323ea8ca`) matches the
  word in the title and has no score in this profile.
- **The change:**
  - Our own custom format **Language: Extra Audio**: Radarr's language condition "Original" with "Except
    Language" ticked. It matches when any language other than the film's original one is present (Radarr
    6.4's `LanguageSpecification`: `Languages.Any(l => l != original)`). Recyclarr 9 reads it from a local
    `custom-formats` resource provider declared in `settings.yml`: a directory of JSON files in the guide's
    format. The trash_id is our own MD5.
  - The guide's **MULTi**, for titles that Radarr parses as the original language only.
  - Both score -2000 in HD Bluray + WEB, and `min_format_score` goes from 0 to -4000, so a release with one or
    both is ranked lower, not rejected. 2000 is more than the top tier bonus (+1800), so a clean release of the
    same quality always wins. Everything else below 0 in this profile scores -10000 (17 formats), which stays
    far below -4000 even with a tier bonus, so nothing else gets through.
  - The CronJob mounts `settings.yml` at `/config/settings.yml` and the JSON in `/config/custom-formats/radarr/`.
- **Limits:**
  - Quality ranks before score (`DownloadDecisionComparer`), so a dubbed Bluray-1080p still beats a clean
    WEB-1080p. Only -10000 would stop that, but then a film that only has dubbed releases waits. The task asked
    to keep those as a fallback.
  - A release whose title names no language, like Coyote's, still looks English at the grab. The format only
    catches it after the import. A clean release of the same quality then counts as an upgrade (the cutoff
    score is 10000).
  - Radarr's language condition compares with one language, so "neither original nor English" can't be
    expressed: a non-English film with original + English audio matches too. Today every film is English.
- **Checked:**
  - `recyclarr list custom-formats radarr` (the 9.0.0 image, run locally with these files mounted as the
    CronJob does) lists `d74e7e33ec515d47ca111b3b6aa313c6` next to the guide's formats.
  - `recyclarr sync radarr --preview` against the live Radarr (port-forward): it creates Language: Extra Audio
    and MULTi, and changes HD Bluray + WEB: Minimum Format Score 0 → -4000, both scores 0 → -2000. Nothing else.
  - `scripts/validate.py` in a Linux container with the CI's flux 2.10.0, kubeconform v0.8.0 and helm v4.3.1:
    0 errors, 0 warnings.
  - Not seen yet: the scores on the live files, since the format doesn't exist in Radarr before the first sync.
- **After the merge:** run the job once. Coyote vs. Acme and Project Hail Mary should then show Language: Extra
  Audio at -2000, and Onward -4000 (its scene name also has MULTi). Replacing them is the user's call. Never edit
  the `.mkv` itself: it is a hardlink of a torrent that qBittorrent still seeds.

## 2026-12-03 — zeef: Jellyfin's transcode cache evicted the pod; throttling and segment deletion on (UI setting)

To understand this, read the comment at the top of `apps/zeef/jellyfin.yaml`.

- **Why:** while the user watched Coyote vs. Acme in the browser, the kubelet evicted Jellyfin at 13:02
  (Amsterdam): `Usage of EmptyDir volume "cache" exceeds the limit "8Gi"`. Its log (from Loki; the evicted
  container's own log was gone) showed a remux from 12:53: video copied, the AC3 audio to AAC
  (`-codec:v:0 copy -codec:a:0 libfdk_aac`), HLS segments in `/cache/transcodes`. `EnableThrottling` and
  `EnableSegmentDeletion` were both false, so ffmpeg ran through the whole 11.3 GB film at disk speed and kept
  every segment. It finished at 13:02:37; the eviction came 15 s later, 7 minutes into the film. Any large film a
  browser can't direct-play would do the same.
- **What:** both set to true in `/config/config/encoding.xml` on the pod (`ThrottleDelaySeconds` 180 and
  `SegmentKeepSeconds` 720 left as they were): ffmpeg now stays about 3 minutes ahead of the player, and segments
  older than 12 minutes are deleted. Edited by hand rather than in the dashboard, backup
  `encoding.xml.bak-20261203` next to it, then the pod deleted so Jellyfin loaded it. The settings live in
  `/config`, not Git, so `apps/zeef/jellyfin.yaml` now says the 8Gi cap depends on them.
- **The question that led here (nothing changed for it):** "English subtitles" showed only Russian translations
  of the signs. The file is a Russian release (`Coyote.Vs.Acme.2026.1080p.BDRip.NiTrID`, HDRezka tracks): default
  audio Russian voice-over, default subtitle "Forced (HDRezka Studio)", signs only. The English "Full" and "SDH"
  tracks are in it and correct. In subtitle mode "Default" Jellyfin follows the file's default flag; the fix is
  per user (audio and subtitle language English, subtitle mode "Always"). Not with `mkvpropedit`: the file is a
  hardlink of the torrent qBittorrent still seeds. Radarr took the release because its profile has no language
  rule; that's a separate change.
- **Gotcha:** Jellyfin extracts every text subtitle of a file in one pass over the whole file, over NFS: 7
  minutes for this one, and until then no subtitle track shows. Afterwards they're cached in
  `/config/data/subtitles/`.
- **Checked:** after the restart `encoding.xml` still has both true, `/health` answers 200, no warnings or errors
  in the log. Not seen yet: a browser playback with `/cache` staying small.

## 2026-12-03 — geneaducatie: /bovenbalk with the real children's photos

- **Why:** the site owner sent 42 old children's portraits and two colour gradients (green to yellow, white to
  yellow; black text only). The header-bar page now uses the photos instead of drawn placeholders, and has a
  switch between those colours and a softer suggestion. It also gets a fourth idea: round photos with a soft edge.
  The user OK'd putting these family photos online.
- **Change:** `bovenbalk.html` replaced, and `portretten.jpg` (252 KB: 34 sepia tiles of 200x200, six to a row)
  joins the `geneaducatie-site` ConfigMap and the "site" volume's items. Kustomize puts the JPEG under
  `binaryData`; Caddy serves it at `/portretten.jpg`, where the page's relative link finds it, also under
  `/geneaducatie/`. The pages and photo come to about 320 KB, under a ConfigMap's 1 MiB. Their source, and the
  script that makes the tiles, is `Geneaducatie/mock/` in Gemberkoekje/projects.
- **Checked:** `flux build kustomization apps --dry-run` passes; the ConfigMap holds `portretten.jpg` under
  `binaryData`, and the Deployment mounts it.
- **After the merge:** https://geneaducatie.gemberkoekje.nl/bovenbalk shows the four bars with photos, and
  https://geneaducatie.gemberkoekje.nl/portretten.jpg returns the image (`image/jpeg`).

## 2026-12-03 — geneaducatie: the photos as WebP, because Flux left the JPEG out (apps was stuck)

- **What broke:** after #327, the `apps` Kustomization failed: `kustomize build failed: ... file sources:
  [Caddyfile index.html bovenbalk.html portretten.jpg]: open .../apps/geneaducatie/portretten.jpg: no such file or
  directory`. That blocked every app in `apps`, and `ingress` with it (it waits for `apps`). Running pods were fine;
  only new changes weren't applied. The cause is the same as kris's on 2026-11-27, already in these notes: the
  GitRepository has no `spec.ignore`, so source-controller's default exclusions apply, and they drop `*.jpg`
  (also `*.jpeg`, `*.png`, `*.gif`, ...). `flux build --dry-run` reads the checkout, not Flux's artifact, so it
  passed.
- **Fix:** `portretten.jpg` becomes `portretten.webp` (149 KB instead of 252 KB), in `kustomization.yaml`, the
  "site" volume item and the page's links. `kustomization.yaml` now says why it must not be a JPEG.
- **Lesson:** before adding a binary file to an app, check its extension against the default exclusions (GitRepository
  docs, "Default exclusions"); `git ls-tree` shows what's in Git, not what reaches Flux.
- **After the merge:** `kubectl -n flux-system get kustomization apps ingress` both Ready;
  https://geneaducatie.gemberkoekje.nl/portretten.webp returns `image/webp` and `/bovenbalk` shows the photos.

## 2026-12-03 — geneaducatie: /bovenbalk faces take turns, tilt with their pieces, zoomed out

- **Why:** the user's follow-ups on the header-bar mock, for the site owner to judge.
- **Change:** only `apps/geneaducatie/bovenbalk.html`:
  - the portraits change one at a time, a slow 1.6 s fade. A "Wisselen" choice offers every 6 s (default),
    every 3 s, or off. It's off for visitors who set "reduce motion", and only bars on screen change;
  - in the scattered-pieces idea the photos lean with their pieces (the small tilt, not the quarter turns);
  - faces are zoomed out: a photo is drawn about 20% smaller behind its piece, so whole heads show.
- **No new files:** `portretten.webp`, the ConfigMap's keys and the Deployment stay as they are. The new
  ConfigMap hash rolls the pod.
- **Checked:** `flux build kustomization apps --dry-run` passes, also on a copy without Flux's default-excluded
  files (see the WebP entry above).
- **After the merge:** https://geneaducatie.gemberkoekje.nl/bovenbalk has the "Wisselen" row, and a header on
  screen changes a face every few seconds.

## 2026-12-03 — geneaducatie: /bovenbalk with the site's real logo, in the owner's colours only

- **Why:** the user sent the site's logo (a green circle with pale-yellow puzzle pieces, in exactly #009933 and
  #FFFF99) to replace the small drawn puzzle piece, and the site owner prefers her own colours over the suggested
  softer scheme.
- **Change:**
  - `bovenbalk.html`: her colours only. A "Logo" choice offers the logo on the green end with a thin yellow glow (her
    gradient as sent), or the gradient mirrored, so the logo sits on yellow.
  - `logo.webp` (33 KB, 360x329): new. It joins the `geneaducatie-site` ConfigMap (under `binaryData`) and the "site"
    volume's items. It came as a GIF, which Flux would drop like a JPEG (see the WebP entry above), hence WebP.
- **Checked:** `flux build kustomization apps --dry-run` passes, also on a copy without Flux's default-excluded files.
- **After the merge:** https://geneaducatie.gemberkoekje.nl/logo.webp returns `image/webp`, and `/bovenbalk` shows
  the logo in every header.

## 2026-12-03 — geneaducatie: /bovenbalk gets a photo-size slider and a warmer sepia

- **Why:** the user's follow-ups on the header-bar mock.
- **Change:**
  - `bovenbalk.html`: a "Grootte" slider from 50% to 150% (100% is the first version, 82% the default) sets how big
    the photos are drawn behind the pieces. Below about 68% a photo is smaller than its piece, and a paper colour
    fills the rest.
  - `portretten.webp`: rebuilt with a warmer, three-colour sepia (154 KB, was 149 KB).
  - The ConfigMap's keys and the Deployment are unchanged; the new hash rolls the pod.
- **Checked:** `flux build kustomization apps --dry-run` passes, also on a copy without Flux's default-excluded files.
- **After the merge:** https://geneaducatie.gemberkoekje.nl/bovenbalk has the "Grootte" slider, and the photos are a
  warmer brown.

## 2026-12-03 — kasboek: "Uit spaargeld", planned expenses paid from savings (image bump)

- **Why:** a planned purchase paid from savings (money moved from the savings account, then paid from
  the payment account) pushed the salary-month burndown far below the line. In the private Kasboek
  repo (PR #5, NOTES.md there), both lines can now be ticked "Uit spaargeld": they then stay out of
  the month's spending, the averages, the burndown target's shape and the line. Kasboek asks about
  lines of € 500 or more from the last year that weren't answered yet.
- **Cluster:** only the image tag. No new route, volume, secret or setting; the new field lives in
  the existing Marten documents (no migration needed).
- **After the rollout:** the dashboard's "Aandacht" block shows "Grote bedragen deze maand: uit
  spaargeld?" when there is something to answer.

## 2026-12-04 — kasboek: "Vaste lasten", fixed costs out of the burndown line (image bump)

- **Why:** fixed costs (rent, insurance, subscriptions) made the salary-month burndown hard to read.
  In the private Kasboek repo (PR #6, NOTES.md there), Kasboek now suggests payees that come back
  every month, quarter, half year or year, and they are confirmed or rejected one by one on a new
  "Vaste lasten" page. A month's fixed costs are set aside at its start, so the line follows variable
  spending only, and the dashboard lists the fixed costs still to come.
- **Cluster:** only the image tag. No new route, volume, secret or setting. The answers are a new
  Marten document type, which Marten creates by itself on first use (no migration step).
- **Grafana:** `kasboek_burndown_balance_euros` keeps its name and labels but now means the line
  without the fixed costs still to come, so the 09:00 warning compares variable spending. Only the
  metric's HELP text changed; no dashboard or alert edit needed.

## 2026-12-04 — qowaiv-mock: a design mock for the new qowaiv.org on qowaiv-mock.gemberkoekje.nl

To understand this, read [apps/qowaiv-mock/deployment.yaml](apps/qowaiv-mock/deployment.yaml) (its
header and the Caddyfile), then [ingress/qowaiv-mock-route.yaml](ingress/qowaiv-mock-route.yaml).

- **Why:** a mock of a new qowaiv.org (navigation, the root docs moved into `docs/`, a new look,
  dark by default) for Qowaiv/Qowaiv#766, to show the Qowaiv maintainer without a claude.ai share.
  Public, like the other apps: `qowaiv-mock.gemberkoekje.nl` and `gemberkoekje.nl/qowaiv-mock`.
- **How:** a copy of ltr-hud (2026-11-17): Caddy serves `/srv` from an NFS volume
  (`infrastructure/pvcs/qowaiv-mock.yaml`). The page isn't in Git; it changes with every review
  round and is copied in with `kubectl cp` by `deploy-qowaiv-mock.sh` in
  `C:\git\projects\QowaivSite\mock`, so a new version needs no pull request here.
- **Decisions:** the same as ltr-hud: one replica with `Recreate` (ReadWriteOnce volume),
  `Cache-Control: no-cache` so an update shows on the next load, and the bare-domain route passes
  `/qowaiv-mock` as is for the Caddyfile to strip. Named `qowaiv-mock`, not `qowaiv`, so nobody
  takes it for the real site.
- **New listener:** `https-qowaiv-mock` on the public Gateway, and `qowaiv-mock` in
  `https-gemberkoekje-nl`'s allowedRoutes. cert-manager issues `qowaiv-mock-tls` by itself.
- **After the merge:** the volume starts empty (Caddy answers 404) until the deploy script has run.

## 2026-12-04 — qowaiv-mock: a preview host for the real site, noindex, the mock in its own folder

To understand this, read [apps/qowaiv-mock/Caddyfile](apps/qowaiv-mock/Caddyfile), then the
preview's listener in [infrastructure/traefik/gateway.yaml](infrastructure/traefik/gateway.yaml)
and its route in [ingress/qowaiv-mock-route.yaml](ingress/qowaiv-mock-route.yaml). The design is
`QowaivSite/PREVIEW-DESIGN.md` in projects.

- **Why:** the real qowaiv.org redesign will be built on a Qowaiv branch, and must be reviewable
  online before it reaches qowaiv.org (which only rebuilds from Qowaiv's `main`). And the mock was
  indexable, next to the real qowaiv.org.
- **How:** the qowaiv-mock pod serves two sites, picked by hostname: `qowaiv-preview.gemberkoekje.nl`
  from `/srv/preview`, everything else (the mock's two addresses) from `/srv/mock`. The mock moved
  out of the volume's root so the mock's address can't show the preview under `/preview/`. The
  preview is built locally with GitHub Pages' own image (`ghcr.io/actions/jekyll-build-pages`) and
  copied in by `QowaivSite/preview/deploy-qowaiv-preview.sh [branch]`.
- **Decisions:** the preview has **no** `gemberkoekje.nl` path, against the public-routes rule:
  Jekyll links from the site root (`/svo/date/`), which break under a path. `X-Robots-Tag: noindex,
  nofollow` on everything the pod serves (the mock also has the meta tag), as for kris and
  geneaducatie. The Caddyfile is now its own file through a `configMapGenerator`, so a change to it
  rolls the pod (Caddy doesn't reload a changed ConfigMap).
- **Tested:** the Caddyfile in `caddy:2.11.9-alpine` locally, with `Host` headers: both mock
  addresses serve the mock (bare `/qowaiv-mock` gets its slash), the preview host serves
  `/srv/preview` including sub-pages, `/preview/` on the mock's host is a 404, `/ready` answers on
  any host, and every response carries `X-Robots-Tag`.
- **New listener:** `https-qowaiv-preview`, for namespace `qowaiv-mock`. cert-manager issues
  `qowaiv-preview-tls` by itself.
- **After the merge:** both sites are empty until their deploy scripts have run; then remove the
  old `/srv/index.html`.

## 2026-12-04 — qowaiv-mock: the preview serves its own 404 page

To understand this, read the `handle_errors` block at the end of
[apps/qowaiv-mock/Caddyfile](apps/qowaiv-mock/Caddyfile).

- **Why:** the new qowaiv.org layout (Qowaiv branch `new-site-layout`, on the preview since today)
  has a `404.html`, which GitHub Pages serves for every unknown address on qowaiv.org. On the
  preview Caddy answered those with an empty 404, so the page couldn't be reviewed and a mistyped
  link showed a blank screen.
- **How:** `handle_errors 404` serves `/srv/preview/404.html` for the preview's hostname. Caddy keeps
  the error's status, so it is still a 404, and the `X-Robots-Tag` header set before the error stays
  on the response.
- **Decisions:** the mock keeps Caddy's empty 404: it is one page, with nothing to show instead.
- **Tested:** the Caddyfile in `caddy:2.11.9-alpine` locally, with `Host` headers: unknown preview
  addresses (`/nope`, `/svo/Nope/`) give status 404 with the 404 page and `X-Robots-Tag`; real
  preview pages, `/ready`, the mock's empty 404 and the bare `/qowaiv-mock` redirect are unchanged.
- **After the merge:** nothing to do. The `configMapGenerator` gives the ConfigMap a new name, so
  the pod rolls by itself.

## 2026-12-04 — geneaducatie: /bovenbalk with the owner's second batch of photos, all 42 children

- **Why:** the owner sent better photos: fresh scans of all 42 children, and for 32 of them a restored, sharper copy.
- **Change:**
  - `portretten.webp`: rebuilt from them, the restored copy wherever there is one (180 KB, was 154 KB). All 42 are big
    enough now, so none are left out (was 34). The sheet is 6 by 7 tiles, 1200x1400; it was 6 by 6.
  - `bovenbalk.html`: the photo list has all 42, and the page takes the number of rows from the number of photos.
  - The ConfigMap's keys and the Deployment are unchanged; the new hash rolls the pod. The site is about 280 KB now.
- **Checked:** `flux build kustomization apps --dry-run` passes, also on a copy without Flux's default-excluded files.
- **After the merge:** https://geneaducatie.gemberkoekje.nl/bovenbalk lists 42 photos at the bottom.

## 2026-12-04 — mock: one site for the design mocks, mock.gemberkoekje.nl (slice 1)

- **Why:** the user has more and more design mocks, and each change to one in Git was a pull request. Now every mock
  gets a folder on `mock.gemberkoekje.nl` (`/geneaducatie/`, `/kris/`, ...), served like ltr-hud: Caddy reads an NFS
  volume, and the files are copied in, so a new mock or an update needs no pull request. The user's decisions, the
  design and the slices are in [docs/mock-site-plan.md](docs/mock-site-plan.md).
- **Change:**
  - `apps/mock`: Caddy on the `mock-site` volume (`infrastructure/pvcs/mock.yaml`, 2Gi), namespace `mock`. The
    Caddyfile names no mock: `/<name>/` is the folder `/srv/<name>`, pages answer without `.html`, everything is
    `noindex` and `no-cache`, dot-folders are hidden, and `/` is a 404 (the user wants no list of mocks).
  - The route follows "Public routes": listener `https-mock` (certificate `mock-tls`) and `ingress/mock-route.yaml`.
    No `gemberkoekje.nl/mock` path: the mocks' old bare-domain paths will redirect to `mock.gemberkoekje.nl` instead,
    so each mock has one address.
  - `scripts/deploy-mock.sh <name> <folder>`: copies a mock's web files (not its notes or build scripts) into
    `/srv/.<name>.new` through `tar | kubectl exec`, then swaps that folder in, so deleted files go and nobody sees
    half an update. A name that isn't there yet needs `--new`: a new mock going public needs the user's OK; updates
    don't (the user's rule). `--list` shows what would go.
- **Gotchas:**
  - Caddy's `try_files` only matches a folder when the path ends in `/`, so it has no `{path}/index.html`: that would
    serve `/geneaducatie` without its slash, and the page's relative links would point at the site root. Without it,
    `file_server` redirects `/geneaducatie` to `/geneaducatie/` by itself.
  - No `kubectl cp`: it reads `C:/...` as a pod name and copies one file at a time. Git Bash needs
    `MSYS_NO_PATHCONV=1`, or `/srv/...` becomes a Windows path.
  - The script sends a few lines of itself to the pod's busybox `sh`. With `core.autocrlf` a Windows checkout would
    give it CRLF, and busybox reads the CR as part of a command (Git Bash itself doesn't mind). A new
    `.gitattributes` keeps `*.sh` at LF.
- **Checked:** `flux build kustomization --dry-run` passes for namespaces, infrastructure, ingress and apps
  (`validate.py` runs in CI; kubeconform isn't on this machine). The Caddyfile ran in `caddy:2.11.9-alpine` on a test
  volume: `/` 404, `/geneaducatie` 308 to `/geneaducatie/` (a relative Location, so it stays on HTTPS),
  `/geneaducatie/bovenbalk` 200, `/.geneaducatie.old/...` 404, a folder without `index.html` 404, both headers on.
  The script's copy-and-swap ran against a local folder: a stale file went, dot-files and notes stayed behind, and a
  name with a space and an upper-case extension came through.
- **After the merge:** `scripts/deploy-mock.sh --new geneaducatie <projects>/Geneaducatie/mock`, then
  https://mock.gemberkoekje.nl/geneaducatie/bovenbalk shows the bar with the new photos of children 14, 18 and 32.
  `geneaducatie.gemberkoekje.nl` stays as it is until slice 2.

## 2026-12-04 — mock: geneaducatie's old addresses redirect to mock.gemberkoekje.nl (slice 2)

- **Why:** slice 2 of [docs/mock-site-plan.md](docs/mock-site-plan.md). Since slice 1 the geneaducatie mock is on
  https://mock.gemberkoekje.nl/geneaducatie/ (copied in with `scripts/deploy-mock.sh --new` and checked: the files
  online are byte-identical to `Geneaducatie/mock` in projects). The old copy here, a ConfigMap built from Git, goes.
- **Change:**
  - `ingress/mock-route.yaml`: `geneaducatie.gemberkoekje.nl/...` and `gemberkoekje.nl/geneaducatie/...` redirect
    (301) to `mock.gemberkoekje.nl/geneaducatie/...`, keeping the rest of the path and the query string, from port 80
    as well, so in one step. The routes live in namespace `mock`; the `https-geneaducatie` listener now admits `mock`
    (it stays, with its certificate, to answer HTTPS for the redirect), and so does the bare domain's listener
    instead of `geneaducatie`.
  - Removed: `apps/geneaducatie` (Deployment, Service, ConfigMap with the pages), `ingress/geneaducatie-route.yaml` and
    the `geneaducatie` namespace. The pages' source is `Geneaducatie/mock` in projects (projects#308); Git history has
    the old manifests, so nothing goes to `archive/`.
  - `scripts/deploy-mock.sh`: the "is this mock there yet?" probe asks the pod for yes or no, instead of letting
    `test -d` fail through kubectl, which printed "command terminated with exit code 1" before every new mock.
- **Gotcha:** a redirect that adds a prefix (`/` to `/geneaducatie`) was new here. Traefik's code (v3.7.20,
  `pkg/middlewares/gatewayapi/redirect/request_redirect.go`) strips the matched prefix minus a trailing slash and
  appends the rest with `url.JoinPath`, so `/` becomes `/geneaducatie/` and `/bovenbalk` `/geneaducatie/bovenbalk`,
  with the query kept. The target is another host, so a request can't loop.
- **Checked:** `flux build kustomization --dry-run` passes for namespaces, infrastructure, ingress and apps. The new
  probe ran against the live pod: a missing name is refused without the kubectl line, and an update of geneaducatie
  (the same files again) went through and left no working folders.
- **After the merge:** `curl -I https://geneaducatie.gemberkoekje.nl/bovenbalk` gives a 301 to
  `https://mock.gemberkoekje.nl/geneaducatie/bovenbalk`; the same from `http://`, from `/`, and from
  `https://gemberkoekje.nl/geneaducatie/portretten.webp`. The `geneaducatie` namespace is gone.

## 2026-12-04 — mock: kris moves to mock.gemberkoekje.nl/kris/ (slice 3)

- **Why:** slice 3 of [docs/mock-site-plan.md](docs/mock-site-plan.md), as for geneaducatie in slice 2.
- **Change:**
  - The kris mock is on https://mock.gemberkoekje.nl/kris/ (copied in from `Kris/mock` in projects with
    `scripts/deploy-mock.sh --new kris`; all 17 files match what kris.gemberkoekje.nl served, line endings aside).
  - `ingress/mock-route.yaml`: `kris.gemberkoekje.nl/...` and `gemberkoekje.nl/kris/...` redirect (301, path and
    query kept, one step from port 80) to `mock.gemberkoekje.nl/kris/...`. The `https-kris` listener admits `mock`;
    the bare domain's listener no longer lists `kris`.
  - Removed: `apps/kris` (Deployment, Service, the two ConfigMaps with the page and the stand-in pictures),
    `ingress/kris-route.yaml` and the `kris` namespace.
  - `scripts/deploy-mock.sh`: in a Git checkout it copies only what Git tracks plus new files Git doesn't ignore,
    and lists the ignored ones it leaves out. `Kris/.gitignore` keeps Kristoffer's own photos out of `mock/img/`;
    before this, running the script from a working copy that had them would have put them on the site.
- **Checked:** `flux build kustomization --dry-run` passes for namespaces, infrastructure, ingress and apps. The
  script's selection, with `--list`: a git-ignored `img/` photo is left out and named, a new untracked page goes, a
  folder outside Git still works (every file but dot-files), and geneaducatie's list is unchanged.
- **After the merge:** `curl -I https://kris.gemberkoekje.nl/` gives a 301 to `https://mock.gemberkoekje.nl/kris/`;
  the same from `http://`, for `/img/stand-in-01.webp`, and from `https://gemberkoekje.nl/kris/`. The `kris`
  namespace is gone, and geneaducatie's redirects still work.


## 2026-12-04 — mock: ltr-hud moves to mock.gemberkoekje.nl/ltr-hud/ (slice 4)

- **Why:** slice 4 of [docs/mock-site-plan.md](docs/mock-site-plan.md), as for kris in slice 3.
- **Change:**
  - The HUD mocks are on https://mock.gemberkoekje.nl/ltr-hud/ (copied in from `site/` in
    `C:\git\LimitTheory\screenshots\mocks` with `scripts/deploy-mock.sh --new ltr-hud`; all 12 files match what
    ltr-hud.gemberkoekje.nl served, byte for byte). That folder's `deploy-ltr-hud.sh` now builds `site/` and calls
    `deploy-mock.sh` from a gembernodes checkout (`C:/git/gembernodes`, or the one `GEMBERNODES` names).
  - `ingress/mock-route.yaml`: `ltr-hud.gemberkoekje.nl/...` and `gemberkoekje.nl/ltr-hud/...` redirect (301, path
    and query kept, one step from port 80) to `mock.gemberkoekje.nl/ltr-hud/...`; a `#anchor` stays in the browser,
    so it survives the redirect. The `https-ltr-hud` listener admits `mock`; the bare domain's listener no longer
    lists `ltr-hud`.
  - Removed: `apps/ltr-hud`, `ingress/ltr-hud-route.yaml`, the `ltr-hud` namespace and its PVC `ltr-hud-site`.
    `qnap-nfs` deletes a volume with its claim, so its folder on the NAS goes too; it only held a copy of `site/`,
    which is now on `mock-site` as well. Limit Theory isn't in Git, so `site/` and the mock site are the copies left.
  - The comments in `apps/mock` and `apps/qowaiv-mock` no longer point at `apps/ltr-hud`.
- **Checked:** `flux build kustomization --dry-run` passes for namespaces, infrastructure, ingress and apps.
  `deploy-ltr-hud.sh` run against the mock site copies an unchanged build again (0 files differ), and stops with a
  clear message when `GEMBERNODES` points at a checkout without `deploy-mock.sh`.
- **After the merge:** `curl -I https://ltr-hud.gemberkoekje.nl/` gives a 301 to
  `https://mock.gemberkoekje.nl/ltr-hud/`; the same from `http://`, for a page deeper in, and from
  `https://gemberkoekje.nl/ltr-hud/`. The `ltr-hud` namespace and PVC are gone, and the kris and geneaducatie
  redirects still work.


## 2026-12-06 — gemberfit: the backend of a personal fitness app, LAN only

To understand this, read [apps/gemberfit/README.md](apps/gemberfit/README.md), then the gemberfit block in
[infrastructure/lan-proxy/Caddyfile](infrastructure/lan-proxy/Caddyfile). The design and its decisions are in the
projects repo, `GemberFit/PLAN.md` (this is its slice 1b).

- **Why:** GemberFit's Android app uploads Health Connect data (heart rate, sleep, steps, workouts) every hour and
  will get a daily session suggestion back. Health data, so LAN and Tailscale only (its D1), like Kasboek:
  `https://gemberfit.lan.gemberkoekje.nl` through Caddy, and deliberately no Gateway listener or HTTPRoute.
- **How:** modelled on Kasboek.
  - Namespace `gemberfit` (pod security baseline), and one pod (`Recreate`) on the shared PostgreSQL with its own
    database and role.
  - A ClusterIP Service that only Caddy uses, and the 1Password item `gemberfit-secrets` (connection string and
    the phone's device token).
  - Every tailnet guest can reach `*.lan` names, so every `/api` call also needs the device token; only `/healthz`
    is open.
  - Not on Caddy's start page: it is an API for the phone, with nothing to see in a browser.
  - The image comes from projects ("Build and Push GemberFit"); `ghcr-login` (mirrored by Reflector) pulls it.
- **Backups:** nothing new: the nightly `pg_dumpall` covers the new database.
- **Checked:**
  - `flux build kustomization --dry-run` passes for namespaces, infrastructure and apps.
  - `caddy adapt` with the proxy's own image (`caddy:2.11.9-alpine`) parses the Caddyfile, with the new name and
    upstream in it.
- **Before merging:** the user made the role and database and the 1Password item (2026-12-06, the projects repo's
  `GemberFit/DEPLOY.md`). Pasting the psql lines as one block lost the line breaks, so `\password` swallowed the
  rest and the database was only made on a second try: paste them one at a time.
- **After the merge:**
  - `kubectl -n gemberfit get pods` shows `Running, 1/1`.
  - `curl https://gemberfit.lan.gemberkoekje.nl/healthz` answers `ok` at home and over Tailscale.
  - `/api/status` gives a 401 without the token, and zero counts with it.


## 2026-12-14 — spacetraders: switched off

To understand this, read the "Switched off" section of [apps/spacetraders/README.md](apps/spacetraders/README.md).

- **Why:** the user is done with SpaceTraders for now ("hunting more numbers doesn't do anything for me") and may
  come back if the game changes. So the bot is switched off, not removed: bringing it back is a small change.
- **How:**
  - `spacetraders-api` and `spacetraders-webui` at `replicas: 0`. The namespace, Secret, Services, LAN routes,
    dashboards and the `spacetraders` database stay.
  - All six SpaceTraders alert rules get `isPaused: true`: "SpaceTraders logged errors" (group `error-logs`), the
    four in `spacetraders` and "SpaceTraders log volume over budget". "SpaceTraders bot is down" has
    `noDataState: Alerting`, so without the pause it would fire about 10 minutes after the pod stops
    (`max_over_time(up[10m])`) and re-mail every 12 hours. The others would only resolve; they are paused too, so
    the alert list says what is meant.
  - The shared rules need nothing: a deployment at 0 replicas is ready to Flux, and with no pods there is nothing
    to crash-loop, sit Pending or run out of memory.
- **The database:** about 45 MB (`spacetraders_db_size_bytes`): the server reset on 2026-12-13, and the bot deleted
  the run before it. It stays, and the nightly `pg_dumpall` keeps dumping it. Dropping it is the user's call.
- **Also fixed:** the README still named `ingress/spacetraders-ingress.yaml`; the file is
  `ingress/spacetraders-route.yaml` since the move to the Gateway API.
- **Checked:** `kubectl kustomize` builds `apps` and `infrastructure/monitoring`; in the result both deployments have
  0 replicas, and the rendered alert provisioning parses with exactly these six rules paused. `scripts/validate.py`
  needs kubeconform, which this PC lacks: CI runs it.
- **After the merge:**
  - `kubectl -n spacetraders get pods` shows none, and `kubectl -n spacetraders get deploy` shows `0/0` for both.
  - Restart Grafana so it reads the paused rules (it reads provisioning only at startup):
    `kubectl -n monitoring rollout restart deployment grafana`. Do it within about 10 minutes of Flux scaling the bot
    down, or "SpaceTraders bot is down" mails once first.
  - In Grafana, Alerting, Alert rules: the six SpaceTraders rules show as paused.

## 2026-12-14 — beacon-test: a test copy of Eos Frontier's Beacon, for the Beacon phone app

To understand this, read `apps/beacon-test/README.md`, then `apps/beacon-test/deployment.yaml`. The phone app's plan
is `BEACON_PHONE_APP_PLAN.md` in the user's eosfrontier folder (not in Git).

- **Why:** the user is building an Android app that shows Beacon alerts on the lock screen and the band, and wants to
  send real alerts from Beacon's admin panel while testing, without the real Beacon (its alerts show on every
  screen at the event).
- **What:** `https://beacon-test.gemberkoekje.nl`, routes copied from kluskat. No path on the bare domain: Beacon's
  pages use absolute paths (`/socket.io`, `/sounds`, `/broadcasts`), which a prefix would break.
- **No image:** eos-beacon has no Dockerfile or CI, and the gh token here can't push packages. So an init container
  on `node:24-alpine` downloads the source at a pinned commit (`BEACON_COMMIT`) from codeload.github.com, copies the
  test `config.js` over the repository's own and runs `npm ci --omit=dev` into an `emptyDir`. A start takes a few
  seconds more and needs GitHub and npm; nothing is kept between starts, which suits a test instance.
- **Admin login:** the test `config.js` has one account, rank 4, with the code from the 1Password item
  `beacon-test-secrets` (field `BEACON_ADMIN_CODE`), so none of the real event's codes (committed in eos-beacon's own
  `config.js`) work here. The env var is `optional`, so the pod runs before the item exists; nobody can log in until
  then, and the log says so. The code is read at start: `rollout restart` after changing the item.
- **Not private, on purpose:** Beacon checks logins only in the browser; its socket server takes `broadcastSend`,
  `updateSecurity`, `forceReset` and PA uploads from anyone (the phone app's plan has the fix for the real Beacon).
  Here that means at worst stray test alerts. PA uploads have no size cap, so the `emptyDir` has a 256 Mi
  `sizeLimit`: past it the pod is evicted and starts fresh instead of filling the node's disk.
- **Gotcha:** every start logs a stack trace ("System failed to initialize", `ERR_INVALID_URL`): eos-beacon's
  `index.js` runs browser code (`fetch('/get-video-broadcasts')`, `window`) on the server. Harmless. The namespace
  isn't in the "logged errors" alert's list, so it doesn't mail.
- **Checked before the merge:**
  - The exact init and start commands in Docker on this PC with the test `config.js`: the admin page loads, the
    admin code logs in with rank 4, a wrong code is refused.
  - A throwaway pod in `default` reached codeload.github.com and registry.npmjs.org from the cluster.
  - `scripts/validate.py` passes (with `PYTHONUTF8=1` on Windows: without it, rendering the MetalLB chart fails on a
    cp1252 decode error that has nothing to do with this change).
- **After the merge:** create the 1Password item, then `kubectl -n beacon-test rollout restart deployment
  beacon-test`; the certificate for the new listener comes from cert-manager by itself.

## 2026-12-14 — beacon-test runs eos-beacon#38 (the phone app's server changes)

To understand this, read `apps/beacon-test/README.md`, then the PR: https://github.com/eosfrontier/eos-beacon/pull/38.

- **What:** `BEACON_COMMIT` moves from master (`4a63104`) to `56a28a7`, the head of eos-beacon#38 (not merged yet), so
  the phone app's server changes can be tried here before the event's Beacon gets them: commands need a login on the
  server, the server ends timed alerts and applies the priority rule, and `/api/broadcasts` lists every alert with its
  sound. The test `config.js` gains `controlRequiresLogin: true`, matching #38's own `config.js` (true is also the
  default when it's missing).
- **What changes here:** the start-up stack trace (`ERR_INVALID_URL`) is gone; the "Not private" caveat no longer
  holds, so the README says so. The admin panel logs in again by itself after a restart (it keeps the code in a cookie).
- **Follow-up:** once #38 is merged, pin a master commit instead of the branch head. If #38 gets more commits, bump
  the pin to the new head.

## 2026-12-20 — zeef: ClamAV, the virus scanner for the Zeef app's software path

To understand this, read `apps/zeef/clamav.yaml`, then projects `Zeef/DESIGN.md` §4.4 and §6.6, and
the phase 2 entry in projects `Zeef/NOTES.md` (branch `claude/zeef-phase2`), which has the app side.

- **What:** a clamd Deployment and a ClusterIP Service `clamav:3310` in namespace `zeef`. No UI, no
  address on `.234`, no volume, no secret. The Zeef app (phase 2; its deployment is the next entry) streams
  every file of a finished software or game download to it with `INSTREAM`; nothing is released into
  `Software/` or `Games/` without a clean scan. Later the import verifier uses it for what Sonarr and
  Radarr import.
- **README fixed:** it said the Zeef app "follows in phase 1" and listed `:80` as "(Zeef, phase 1)".
  Phase 1 was Seerr; the Zeef app is phase 2.
- **MAP.md:** ClamAV added to "Inside Zeef".

### Decisions

- **`clamav/clamav:1.5.5`, not the `_base` image.** The signature databases are baked in, so a pod
  starts from the image in about a minute, with no 300 MB download and no volume to keep them on.
  freshclam runs in the same container and checks 4 times a day (`FRESHCLAM_CHECKS`). The official
  mirrors rate-limit, so not more often. A restart falls back to the image's databases and catches
  up at the next check.
- **`ConcurrentDatabaseReload no`.** Otherwise clamd loads a second copy of the databases next to the
  first during a reload, about double the memory. With `no` it pauses scanning for the few seconds of
  a reload; Zeef's worker simply tries again at its next tick.
- **Limits:** `StreamMaxLength 1000M`, `MaxFileSize 1000M`, `MaxScanSize 2000M`, plus
  `AlertExceedsMax yes` and `AlertEncrypted yes`. With those two alerts on, clamd says so when it
  could not look inside a file (`Heuristics.Limits.Exceeded.*`, `Heuristics.Encrypted.*`) instead of
  answering "OK". Zeef reads those as "unscannable", not as a virus: such a release goes to
  quarantine, where it can be released by hand. A real hit can never be released.
- **Resources:** requests 100m / 1200Mi, limits 1 CPU / 2Gi, as planned in DESIGN.md §6.6. Measured:
  about 1.02 GiB once the databases are loaded.
- **Probes:** startup is a TCP check for up to 10 minutes (loading takes about a minute); liveness is
  a TCP check, so a slow scan never restarts the pod; readiness is the image's own `clamdcheck.sh`
  (PING/PONG).

### Gotchas

- **clamd drops the connection on a stream longer than `StreamMaxLength`**, mid-upload and without an
  answer (the client saw WinError 10053). So Zeef doesn't send a file over its `ClamAv:MaxStreamBytes`
  (1000 MiB, the same number) and marks it unscannable itself. A file over `MaxFileSize`, or an
  archive over `MaxScanSize`, does get an answer: `Heuristics.Limits.Exceeded.* FOUND`.
- **A large disc image always lands in quarantine.** An ISO over 1000 MiB can't be scanned, and a
  disc image is not inert data, so Zeef's policy quarantines it as releasable. Expected for Linux
  DVDs and most games; "Toch vrijgeven" is the way out.
- **The image writes its configuration from environment variables** (`CLAMD_CONF_<Key>`,
  `FRESHCLAM_CONF_<Key>`) into `/etc/clamav/*.conf` at start. A typo in a key name gives no error:
  check the file inside the pod after changing one.

### Checked before the merge

In Docker on this PC, with the same image and environment:

- clamd started from the baked-in databases in about a minute; the generated `clamd.conf` had every
  setting above. Memory about 1.02 GiB.
- Over `INSTREAM`: EICAR → `stream: Eicar-Test-Signature FOUND`; clean data → `stream: OK`; EICAR
  inside a zip → `FOUND`.
- A second container with tiny limits: over `MaxFileSize` → `Heuristics.Limits.Exceeded.MaxFileSize
  FOUND`; over `StreamMaxLength` → the connection dropped; a zip over `MaxScanSize` →
  `Heuristics.Limits.Exceeded.MaxScanSize FOUND`; an encrypted zip → `Heuristics.Encrypted.Zip FOUND`.
- The Zeef app's own `ClamAvMalwareScanner` against the first container: EICAR and EICAR-in-zip
  infected, 3 MB of zeros clean.

### After the merge

Nothing to prepare. Flux starts it; `kubectl -n zeef get pods -l app=clamav` should be `1/1 Running`
after a minute or two, and `kubectl -n zeef logs deploy/clamav` shows the databases loading and
freshclam's checks.

## 2026-12-21 — zeef: the Zeef app, for software and games

To understand this, read `apps/zeef/zeef.yaml`, then projects `Zeef/DEPLOY.md` part E (the steps
before and after the merge) and the phase 2 entry in projects `Zeef/NOTES.md` (branch
`claude/zeef-phase2`), which has the app itself.

- **What:** the Zeef app's Deployment and Service in namespace `zeef`: search through Prowlarr,
  download through qBittorrent, a mandatory ClamAV scan (previous entry), then a hardlink into
  `Software/` or `Games/` on the Multimedia share. One pod, `Recreate`: its download worker runs
  inside it. On `192.168.1.234:80` and `https://zeef.lan.gemberkoekje.nl` (Caddy block and start-page
  link in `infrastructure/lan-proxy`). LAN and Tailscale only; nothing in `ingress/`.
- **Its database is declared in Git, as Grafana's:** the role `zeef` in the Cluster's
  `managed.roles` (`configuration/postgresql-cluster.yaml`, 20 connections) and the `Database`
  `configuration/zeef-database.yaml`. The password is the 1Password item `zeef-postgres` (`username`,
  `password`), read into `postgresql` for CloudNativePG and into `zeef` for the app.
- **Its other secrets come from `zeef-stack`:** a new field `ZEEF__AUTH__PASSWORD` (the one sign-in
  password), plus `PROWLARR__AUTH__APIKEY` and `QBITTORRENT__PASSWORD`, which were already there.
- **MAP.md:** the Zeef row (its LAN name, the `zeef-postgres` item, the image's source), "Inside Zeef"
  and the PostgreSQL row (the second role and database declared in Git).
- **The image** is `ghcr.io/gemberkoekje/zeef:ce111dbc…`, the merge of projects#408 (the app's phase 2),
  pushed by that repository's `zeef-build-and-push.yml`. Later versions: bump the tag by hand to the
  projects commit, as for the other `ghcr.io/gemberkoekje` images.

### Decisions

- **Runs as `1000:100`, without `fsGroup`, on the whole `multimedia` claim at `/data`:** the stack's
  PUID/PGID, so it can hardlink and move qBittorrent's files (umask 002), and the README's rule for
  every pod that mounts `/data`. Staging (`@Downloads/complete/<category>`), quarantine
  (`@Downloads/quarantine`) and the library folders must be on one filesystem for the hardlinks, so
  no subPath mounts.
- **No volume of its own.** Marten keeps everything in PostgreSQL, the data-protection key ring
  included, so an image bump doesn't sign a device out of its year-long cookie.
- **The connection string is put together in the manifest**, with `$(ZEEF_POSTGRES_PASSWORD)` from
  the `zeef-postgres` Secret (as Home Assistant's webhook id), so the password lives in one 1Password
  item. Hex only for that reason. `SSL Mode=Require` (encrypted, certificate not checked, as
  Grafana's: CloudNativePG signs with its own CA) and `Maximum Pool Size=10`, under the role's 20.
- **`postgres-rw.postgresql.svc.cluster.local`, not `postgresql.flux-system`:** the real Service, as
  Grafana uses. The ExternalName is a leftover the CNPG plan wants gone.
- **The init container logs in** (psql, as Grafana's), not only `pg_isready`: the app updates its
  schema at start, and would crash-loop until the role and the database exist. On the first rollout
  Flux may apply this before `configuration/`.
- **Probes on `/healthz`**, which is anonymous and touches nothing: a PostgreSQL, Prowlarr or
  qBittorrent outage never restarts the pod. Up to 5 minutes to start (the schema update).
- **qBittorrent's user is `admin`**, set in the manifest: DEPLOY.md B3 only changed its password.
- **Resources:** requests 25m / 160Mi, limits 1 CPU / 512Mi. In a container on this PC it used about
  60 MiB after a start and a round of the pages. Not measured during a scan, which streams each file
  to ClamAV instead of holding it; check `kubectl top` after the first downloads.

### Gotchas

- **A wrong `QBITTORRENT__PASSWORD` gets the pod banned.** By default qBittorrent bans an address
  for an hour after 5 failed logins, and the worker tries again at every tick while a download is
  under way. Fix the field first, then wait out the hour.
- **Without `ClamAv__Host` nothing is ever promoted** (the scan is the gate); finished downloads wait
  in "Virusscan". The manifest sets it; the app logs a warning at start when it's missing.
- **A role's password Secret that arrives after the merge leaves the role stuck.** CloudNativePG's
  instance manager reconciles `managed.roles` when the Cluster object changes, not when a Secret
  appears later. Here the 1Password items were made after the merge: Flux changed the Cluster at
  11:14, `zeef-postgres` reached `postgresql` at 11:15, and the Cluster's status kept saying
  `cannotReconcile: failed to get password secret zeef-postgres: secrets "zeef-postgres" not found`.
  The `Database` retried every 30 seconds with `role "zeef" does not exist`; the Zeef pod waited in
  its init container. The next reconcile on its own would be the periodic resync, hours later.
  Make the item before the merge. If it came late, change the Cluster object without changing its
  spec, with a throwaway annotation, then remove it (Flux leaves fields it doesn't own alone):
  ```bash
  kubectl -n postgresql annotate cluster postgres gembernodes/role-nudge="$(date -u +%Y%m%dT%H%M%SZ)" --overwrite
  kubectl -n postgresql get cluster postgres -o jsonpath='{.status.managedRolesStatus.byStatus}'   # the role under "reconciled"
  kubectl -n postgresql annotate cluster postgres gembernodes/role-nudge-
  ```
  Within 20 seconds the role was reconciled, and the `Database` was applied at its next retry.
- **A new field in an existing 1Password item takes up to 10 minutes** (the operator's
  `POLLING_INTERVAL=600`); a new item is read at once. Until then the container is in
  `CreateContainerConfigError` (`couldn't find key ZEEF__AUTH__PASSWORD`). Kubelet retries and
  reads the Secret again each time, so it starts by itself once the field is there; no restart.

### Checked before the merge

- `scripts/validate.py`: every Flux Kustomization builds and passes the schemas.
- The app's image, built locally from the same publish step as CI, run in Docker as the manifest
  runs it: `--user 1000:100`, all capabilities dropped, the manifest's environment (the connection
  string as Kubernetes expands it, `SSL Mode=Require`), `/data` writable by 1000:100. Against a
  PostgreSQL 17 that refused every connection without TLS and served a self-signed certificate, as
  CloudNativePG's is to Npgsql:
  - the init container's command, as UID 1000, waited and then logged in; without TLS it was refused;
  - the app started ("Zeef started, library at /data"), created its 10 tables and stored its
    data-protection key; `/healthz` 200, `/` 302 to `/Aanmelden`, the stylesheet 200;
  - signing in, then all four pages 200 (Regels with its "Prowlarr is niet bereikbaar" message);
  - after `docker restart` the same cookie still opened Regels: the key ring survives a new pod.
- The app's own tests (projects `Zeef/NOTES.md`): 172 specs, the pages through HTTP on PostgreSQL 17.

### After the merge

Projects `Zeef/DEPLOY.md` part E3: the pod `1/1`, sign in, rate the indexers on Regels first, then a
small first download, checked as a hardlink (same inode as qBittorrent's copy).

Deployed 2026-12-21 (#370), with the two gotchas above: the role needed the annotation, the sign-in
field came with the operator's next sync. Then:

- `clamav` and `zeef` both `1/1`, no restarts; the Service `zeef` got `192.168.1.234`.
- The Zeef log: "Zeef started, library at /data", and no warning about `ClamAv:Host`.
- `http://192.168.1.234/healthz` 200; `https://zeef.lan.gemberkoekje.nl/` 302 to `/Aanmelden`.
- Not yet: signing in, the indexer ratings and a first download (E3).

## 2026-12-21 — zeef: the Zeef app talks to qBittorrent with its API key

To understand this, read the `QBittorrent__ApiKey` lines in `apps/zeef/zeef.yaml`, then the entry
"After the downgrade: API keys" (2026-11-11, evening) and projects#409.

- **What happened:** after the deploy (entry above), the first three downloads stayed at "Chosen".
  The Zeef app logged in to qBittorrent as `admin` with `QBITTORRENT__PASSWORD`, which no longer
  matched the WebUI's password (checked against the hash in `qBittorrent.conf`, without showing it).
  qBittorrent's log had five `invalid credentials` within 15 seconds (one login per waiting
  download, every 5 seconds), then `IP has been banned` for an hour. Sonarr, Radarr, Chaptarr and
  Cleanuparr were never affected: they use the API key, from other addresses.
- **Why a password:** the app was built from projects `Zeef/DESIGN.md`, which predates the switch to
  API keys on 2026-11-11 and said "qBittorrent needs a cookie login".
- **What changed:** the app sends `Authorization: Bearer` with every request (projects#409), as the
  Servarr apps do, and the manifest gives it `QBittorrent__ApiKey` from `zeef-stack`'s
  `QBITTORRENT__APIKEY` instead of a user and password. A wrong key gets a plain 403 ("qBittorrent
  weigert de API-sleutel van Zeef." on Bezig), never a ban.
- **README:** the `zeef-stack` table gets `QBITTORRENT__APIKEY`, which was in the item but not in the
  table; `QBITTORRENT__PASSWORD` is now read by no pod.

### Gotchas

- **`zeef-stack`'s `QBITTORRENT__APIKEY` held the old key.** `qBittorrent.conf` has two:
  `[Preferences]` `WebUI\APIKey`, which 5.2.4 reads, and `[WebUI]` `APIKey`, 5.3.0's, which it
  doesn't (the 2026-11-11 entry). The item had the `[WebUI]` one: a request to
  `/api/v2/app/version` with it got 403, with the `[Preferences]` one 200 (`v5.2.4`). It was set to
  the live key before this merge. A new key in qBittorrent goes into all five: Sonarr, Radarr,
  Chaptarr, Cleanuparr and this field.
- **The image and the variable ship together.** The previous image requires `QBittorrent:Username`
  and `QBittorrent:Password` and won't start with only the key; the new one requires the key.

### Checked before the merge

- `scripts/validate.py`: every Flux Kustomization builds and passes the schemas.
- The app's specs (projects#409): 174, two new ones on the key, no `auth/login`, and a 403 answered
  once, without a retry.
- On the cluster, the request the app now sends, from the Sonarr pod: the live key 200, the old
  key and a wrong key 403.

### After the merge

`kubectl -n zeef logs deploy/zeef` should show no `qBittorrent refused` lines, and Bezig should move
the three waiting downloads past "Chosen" within a tick or two. qBittorrent has the categories
`software` and `games` afterwards.

## 2026-12-22 — TheCuratool removed

To understand this, read `infrastructure/traefik/gateway.yaml` and the list of apps in `MAP.md`.

- **What:** TheCuratool is no longer needed, so its app, route, namespace and public listener are gone. Its code left
  the `projects` repository in the same round, together with the sts2 viewer (which left this cluster earlier).
- **Not removed by this change:**
  - The `curatool` database (8 MB: 45 draft sessions and 7 scripts, all from May and June 2026). Dropped by hand later
    the same day, once the app was gone. The nightly dumps keep the newest 7, so the last copy goes about a week later.
  - The 1Password item `curatool-secrets`.
  - The Secret `traefik/curatool-tls`: cert-manager deletes the Certificate with the listener, but keeps the Secret.
- `configuration/postgresql-cluster.yaml` still names `curatool` in the `import` list. That list is a record of what
  the first start imported on 2026-11-12, and is only read when the Cluster is created.
- `curatool.gemberkoekje.nl` still resolves, because the domain has a wildcard DNS record.

## 2026-12-23 — gembermarket: the game's public website, with the beta to download

To understand this, start by reading `apps/gembermarket/README.md` and `apps/gembermarket/deployment.yaml`; the page
itself is `site/` in the private repo Gemberkoekje/GemberMarket.

- **What:** `market.gemberkoekje.nl`, a page that promotes GemberMarket Logistics and offers its Windows beta (56 MB).
  Its own namespace, listener (`https-gembermarket`) and route, after the kluskat model.
- **The zip comes along in the image.** The repo is private, so visitors can't download from its releases, and a proxy to
  them would need a GitHub token in the cluster. A volume would need a way to copy each beta onto it. In the image, page
  and zip can't get out of step, a rollback is a tag, and Flux does the rest.
- **The tag is the beta's version, raised by hand.** GemberMarket makes a beta on every push to main; not each of those is
  for strangers.
- **Strictest settings,** as for the front page: namespace `restricted`, non-root, read-only root filesystem, no
  capabilities, no service account token. Two replicas and a PodDisruptionBudget.
- **Gotcha:** Caddy wants to write a few notes of its own to `/data`; without the `emptyDir` it logs errors at every start.
- **Gotcha:** the very first push of the image made the package on ghcr.io and was itself refused (`denied`). The next push,
  with the same rights, worked.
- **Tested before merging:** the image, on the PC with the same user, rights, read-only filesystem and memory limit: 14 MB
  in use, the download is the zip that went in, byte for byte. DNS already resolves (wildcard record). The certificate comes
  once the listener is there.

## 2027-01-01 — lan-proxy: the dashboard of the Skyseed Minecraft server

To understand this, start by reading the `skyseed` block in `infrastructure/lan-proxy/Caddyfile`.

- **What:** `https://skyseed.lan.gemberkoekje.nl` is Crafty, a web panel for the Skyseed Minecraft server: health,
  console (`whitelist add <name>`, `op <name>`), players, files and backups. LAN and Tailscale only. It is on the start page too.
- **Not in the cluster.** The game and Crafty run on a Windows PC at 192.168.1.90 (a DHCP reservation on the Zyxel), in
  `C:\Crafty`. Players connect to `skyseed.gemberkoekje.nl:25565`: the wildcard record already pointed at the public
  address, and the Zyxel forwards 25565 to the PC. So the game doesn't pass through Traefik or Caddy.
- **The first name here with a backend outside the cluster.** Caddy's requests reach the PC from the address of the node
  Caddy runs on, so the PC's firewall allows 8443 from 192.168.1.201 to .203 only, and Crafty trusts `X-Forwarded-For` from
  those three. A new node has to be added in both places.
- **Gotcha:** Crafty speaks https with a certificate it signed itself, so Caddy doesn't check it. The traffic stays on the LAN.
- **Gotcha:** the block sets `Host` itself. Caddy may send the backend's own address as `Host` to an https backend, and
  then Crafty's live console (a WebSocket) refuses the browser, whose address is a different one.
- **When the PC is off,** the name answers 502. Nothing in the cluster depends on it.
- **The MikroTik doesn't know about this yet:** `router/` has no reservation for .90 and no forward for 25565.
- **Tested before merging:** from outside, 25565 answers and 8443 doesn't. Crafty works on the PC itself. The way through Caddy
  can only be tested after the merge.

### After the merge

`https://skyseed.lan.gemberkoekje.nl` shows Crafty's sign-in without a certificate warning, and the console of the server
shows new lines without a reload.
