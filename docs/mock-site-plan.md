# One site for the design mocks: mock.gemberkoekje.nl

**Status: slices 1 to 4 built 2026-12-04.** The site (`apps/mock`, `scripts/deploy-mock.sh`) is live with
geneaducatie, kris and ltr-hud on it, and their old addresses redirect there. Slice 5 (qowaiv-mock) is next.

Goal: every design mock at `https://mock.gemberkoekje.nl/<name>/`, served the way ltr-hud is (Caddy reading
an NFS volume, files copied in, not in Git), so a new mock or an update needs no pull request. The old
addresses redirect there.

## Today

| Mock | Served from | Addresses | Source, and how it gets in |
|---|---|---|---|
| geneaducatie | ConfigMap built from Git (`apps/geneaducatie`) | `geneaducatie.gemberkoekje.nl`, `gemberkoekje.nl/geneaducatie` | `Geneaducatie/mock` in projects (not on main yet); a PR here for every change |
| kris | Two ConfigMaps built from Git (`apps/kris`) | `kris.gemberkoekje.nl`, `gemberkoekje.nl/kris` | `Kris/mock` in projects; a PR here for every change |
| qowaiv-mock | NFS volume (`apps/qowaiv-mock`) | `qowaiv-mock.gemberkoekje.nl`, `gemberkoekje.nl/qowaiv-mock`, and the preview on `qowaiv-preview.gemberkoekje.nl` | `QowaivSite` in projects (not on main yet); `deploy-qowaiv-mock.sh`, `deploy-qowaiv-preview.sh` |
| ltr-hud | NFS volume (`apps/ltr-hud`) | `ltr-hud.gemberkoekje.nl`, `gemberkoekje.nl/ltr-hud` | `C:\git\LimitTheory\screenshots\mocks`; `deploy-ltr-hud.sh` |

All four already work under a path (they are on `gemberkoekje.nl/<name>` too), so they move as they are.
The Qowaiv preview doesn't: Jekyll links from the root of the site (`/svo/date/`).

## Decided

All on 2026-12-04, by the user:

- **D1. One site, a folder per mock:** `mock.gemberkoekje.nl/geneaducatie/`, `mock.gemberkoekje.nl/kris/`, and so on.
- **D2. Served like ltr-hud:** Caddy reads an NFS volume and the files are copied in; they are not in Git. A new
  mock or an update needs no pull request.
- **D3. All four move:** geneaducatie, kris, qowaiv-mock and ltr-hud.
- **D4. The old addresses redirect and keep the rest of the path:** `geneaducatie.gemberkoekje.nl/bovenbalk` goes
  to `mock.gemberkoekje.nl/geneaducatie/bovenbalk`. The same goes for `gemberkoekje.nl/geneaducatie/...`.
- **D5. Going live:** an update to a mock that is already online goes live without asking. A new mock (a new
  folder going public) needs the user's OK first. The four in D3 are approved by this plan.
- **D6. The bare `mock.gemberkoekje.nl` shows nothing (404).** There is no list of mocks: some imitate real sites,
  and one has family photos.

## Design (proposed; open to change)

- **C1. One namespace and pod:** namespace `mock`, Deployment `mock` (Caddy, the same image as ltr-hud), Service
  `mock-service`, and PVC `mock-site` (2Gi, `qnap-nfs`, ReadWriteOnce, so `strategy: Recreate`).
- **C2. A generic Caddyfile, with no line per mock:**
  - `try_files {path} {path}.html {path}/index.html`, so `/geneaducatie/bovenbalk` serves `bovenbalk.html`. For a
    folder without its slash, `file_server` redirects to add one, so relative links work.
  - `X-Robots-Tag: noindex, nofollow` and `Cache-Control: no-cache` on everything, as the mocks have now.
  - `hide .*`, so the deploy script's working folders (`.<name>.new`) are never served.
  - No `index.html` at the root and no `browse`: `/` is a 404 (D6).
- **C3. The Qowaiv preview keeps its own hostname and moves into the same pod.** Caddy matches
  `qowaiv-preview.gemberkoekje.nl` by host, serves `/srv/qowaiv-preview` with its own `404.html`, as the
  qowaiv-mock Caddyfile does now. Then `apps/qowaiv-mock` can go. (Rebuilding the preview with a Jekyll `baseurl`
  would change the real site's config, so not that.)
- **C4. One deploy script, `scripts/deploy-mock.sh <name> <folder>`,** that the projects' own scripts call after
  building:
  - It copies web files only (`html css js json webp jpg jpeg png gif svg ico woff woff2`), and lists what it
    skipped. The mock folders also hold notes and build scripts (`NOTES.md`, `maak-portretten.sh`), which stay
    private.
  - It streams a tar through `kubectl exec -i ... tar -x` into `/srv/.<name>.new`, then swaps that folder with
    `/srv/<name>`. Deleted files go away, and nobody sees half an update.
  - It refuses a name that isn't on the volume yet unless `--new` is given. That is where D5's OK is asked.
  - Git Bash gotchas, as in the existing scripts: `MSYS_NO_PATHCONV=1` (otherwise `/srv/...` becomes a Windows
    path), and no `kubectl cp` from an absolute path (it reads `C:/...` as a pod name).
- **C5. JPEG and PNG work again.** Flux doesn't fetch the volume, so its default exclusions (`*.jpg`, `*.png`, ...)
  no longer matter, and neither does a ConfigMap's 1 MiB. The WebP files can stay as they are.
- **C6. The public route follows CLAUDE.md, "Public routes":** listener `https-mock` with certificate `mock-tls`,
  and `ingress/mock-route.yaml`. `*.gemberkoekje.nl` already points here, so there is no DNS step. One exception:
  no `gemberkoekje.nl/mock` path. The old bare-domain paths redirect to `mock.gemberkoekje.nl` instead, so each
  mock has one address.
- **C7. The redirects live in namespace `mock`** (`ingress/mock-route.yaml`), and each old listener allows that
  namespace instead of its own. The old hostnames keep their listener and certificate, because they must answer
  HTTPS to redirect. Each one has a `RequestRedirect` with hostname `mock.gemberkoekje.nl` and
  `ReplacePrefixMatch` from `/` to `/<name>`, plus a `PathPrefix /<name>` rule on the bare domain, with a 301
  (as klaverjas's short link). Port 80 goes there in one step. Then the old namespace, Deployment, Service,
  ConfigMaps and PVC go. A volume is deleted only after its content is on `mock-site` and its source is
  committed in its own repository.

## Slices

One pull request each, and a stop after each for the user to check.

1. **The site.** Namespace, PVC, Deployment with the Caddyfile, Service, listener, route,
   `scripts/deploy-mock.sh`, and NOTES.md and MAP.md entries. After the merge, copy `Geneaducatie/mock` in and
   check `mock.gemberkoekje.nl/geneaducatie/bovenbalk`. That also brings the new photos of children 14, 18 and 32
   online (restored again without the light spots; held back for this on 2026-12-04, so the old address keeps the
   older ones). `geneaducatie.gemberkoekje.nl` stays as it is. Separately,
   a projects PR commits `Geneaducatie/mock`, because after slice 2 the volume and that folder are its only copies.
2. **geneaducatie redirects.** The routes from C7 for `geneaducatie.gemberkoekje.nl` and
   `gemberkoekje.nl/geneaducatie`; `apps/geneaducatie` and its namespace go. Check with `curl -I` that a deep
   link (`/bovenbalk`, `/portretten.webp`) lands on the same file.
3. **kris.** Copy `Kris/mock` in, add the redirects, and remove `apps/kris`.
4. **ltr-hud.** `deploy-ltr-hud.sh` (in `C:\git\LimitTheory`) calls `deploy-mock.sh`. Copy it in, add the
   redirects, and remove `apps/ltr-hud` and its PVC.
5. **qowaiv-mock and the preview.** C3, and the QowaivSite deploy scripts call `deploy-mock.sh`. Copy both in,
   point `qowaiv-preview.gemberkoekje.nl` at the mock pod, redirect the other addresses, and remove
   `apps/qowaiv-mock` and its PVC. QowaivSite is another session's work in progress, so check with the user
   before changing its scripts.

## Risks and checks

- **A redirect that adds a path prefix is new on this cluster.** Klaverjas's redirects only strip one (`/klaverjas`
  to `/`). The Gateway API spec says `ReplacePrefixMatch` from `/` to `/geneaducatie` turns `/bovenbalk` into
  `/geneaducatie/bovenbalk`; check that Traefik does the same, with `curl -I` in slice 2. If it doesn't, the
  fallback is to route the old hostnames to the mock pod and let Caddy redirect by host
  (`redir https://mock.gemberkoekje.nl/geneaducatie{uri}`).
- **The volume isn't in Git.** Every mock's source must be committed in its own repository before its old copy
  here goes (slices 1, 4 and 5).
- **One pod for every mock.** If it is down, all of them are. These are mocks, and a restart takes seconds.
