# Kluskat

One household chore at a time, with a pixel cat. Source: Gemberkoekje/projects `Kluskat/`
(image `ghcr.io/gemberkoekje/kluskat:<commit sha>`, built by the "Build and Push Kluskat"
workflow). Served at https://kluskat.gemberkoekje.nl.

## Before the first deploy

### 1. Database and login on the shared PostgreSQL

```bash
psql -h 192.168.1.232 -U postgres -d postgres
```

```sql
-- Not a superuser, can't create databases or roles (the defaults).
CREATE ROLE kluskat LOGIN;
\password kluskat
CREATE DATABASE kluskat OWNER kluskat;
-- Every login may connect to a new database; only kluskat may connect to this one.
REVOKE CONNECT, TEMPORARY ON DATABASE kluskat FROM PUBLIC;
```

Make the password with `openssl rand -hex 24` (hex keeps the connection string valid). The app
creates its own tables (Marten) at its first start.

### 2. The sign-in apps

Sign-in is with Google (required: the owner signs in with it) or Microsoft (optional, for invited
people). The step-by-step set-up with the console links is in the projects repo,
`Kluskat/DEPLOY.md` steps 2 and 3. In short:

- **Google:** a Google Cloud project of its own named Kluskat (the consent screen shows its name),
  External, basic scopes only, **published**; a Web application client with redirect URI
  `https://kluskat.gemberkoekje.nl/signin-google`.
- **Microsoft:** an Entra app registration for "any organizational directory and personal Microsoft
  accounts", redirect URI (Web) `https://kluskat.gemberkoekje.nl/signin-microsoft`, and a client
  secret whose **Value** goes in the item. It expires: note the date.

### 3. The 1Password item

Item `kluskat-secrets` in the Gembercluster vault, with exactly these field labels:

- `ConnectionStrings__Postgres`:
  `Host=postgresql.flux-system.svc.cluster.local;Port=5432;Database=kluskat;Username=kluskat;Password=<from step 1>`
- `Auth__Eigenaar`: the owner's Google address. Its first Google sign-in claims the owner's
  account; after that the sign-in itself is remembered.
- `Authentication__Google__ClientId` and `Authentication__Google__ClientSecret`.
- `Authentication__Microsoft__ClientId` and `Authentication__Microsoft__ClientSecret` (optional).

Other fields are ignored. A missing required one keeps the pod in `CreateContainerConfigError`.
The operator copies a changed item within 10 minutes but doesn't restart the pod:
`kubectl -n kluskat rollout restart deployment kluskat`.

## Deploying

Bump the image tag in `deployment.yaml` to a sha that the workflow has already pushed, and merge.

```bash
kubectl -n kluskat get pods                      # Running, 1/1
kubectl -n kluskat logs deploy/kluskat | grep -m1 Startvulling
```

The first start seeds the chore list; later starts leave it alone. The data-protection key ring
lives in the database too, so a redeploy doesn't sign anyone out.

Since the accounts release (2026-11-30) every account is a household of its own. Its first start
moved everything from the one-user days to the owner and logged `Gegevens van voor de huishoudens
verhuisd naar de eigenaar …`; later starts move nothing. The image from before that release cannot
write to the moved data, so don't roll back past it without restoring the safety copy taken before
(`Kluskat/DEPLOY.md`, "The first deploy with accounts").
