# GemberFit

The backend of GemberFit, a personal fitness app: the Android app uploads Health Connect data (heart
rate, sleep, steps, workouts) and, from later slices, gets a daily session suggestion back. Source and
plan: Gemberkoekje/projects, `GemberFit/` (image `ghcr.io/gemberkoekje/gemberfit:<commit sha>`, built by
its "Build and Push GemberFit" workflow).

Served at https://gemberfit.lan.gemberkoekje.nl, **LAN and Tailscale only**: Caddy
(`infrastructure/lan-proxy/Caddyfile`) is the one way in. It holds health data, so it has no Gateway
listener or HTTPRoute, and must never get one. Every tailnet guest can reach `*.lan` names, so every
`/api` call also needs the phone's device token as a bearer header. Only `/healthz` is open.

## Before the first deploy

The full steps, with commands, are in the projects repo's `GemberFit/DEPLOY.md`. In short:

1. **Database and login** on the shared PostgreSQL: role `gemberfit` (LOGIN, with a password), database
   `gemberfit` owned by it, and `REVOKE CONNECT, TEMPORARY ON DATABASE gemberfit FROM PUBLIC`. Paste the
   psql lines one at a time: pasted as one block, `\password` swallows the lines after it. The app
   creates its own tables (Marten). The nightly `pg_dumpall` (`infrastructure/postgresql-backup/`)
   includes the new database by itself.
2. **The 1Password item** `gemberfit-secrets` in the Gembercluster vault, with exactly these field
   labels:
   - `ConnectionStrings__Postgres`:
     `Host=postgresql.flux-system.svc.cluster.local;Port=5432;Database=gemberfit;Username=gemberfit;Password=<from step 1>`
   - `Auth__DeviceToken`: 32 or more random characters (64 hex), also typed into the phone's app.

   A missing field keeps the pod in `CreateContainerConfigError`; a token under 32 characters stops
   the API at start. Later slices add `Weather__Latitude`, `Weather__Longitude` and
   `Anthropic__ApiKey`, with their own `secretKeyRef`s here.

## Checking it

```bash
kubectl -n gemberfit get pods                      # Running, 1/1
kubectl -n gemberfit logs deploy/gemberfit --tail=20
curl https://gemberfit.lan.gemberkoekje.nl/healthz              # ok
curl -i https://gemberfit.lan.gemberkoekje.nl/api/status        # 401 without the token
curl -H "Authorization: Bearer <token>" https://gemberfit.lan.gemberkoekje.nl/api/status
```

The last one answers with a count per kind of data (all zero until the phone has synced). Try
`/healthz` once over Tailscale away from home as well.

## Deploying

Bump the image tag in `deployment.yaml` to a sha from the projects repo's main, and merge. The
"Images exist" check waits for a build that is still running.
