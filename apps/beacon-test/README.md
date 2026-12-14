# beacon-test

A test copy of Eos Frontier's Beacon (the larp's broadcast screens,
[eosfrontier/eos-beacon](https://github.com/eosfrontier/eos-beacon)) at
`https://beacon-test.gemberkoekje.nl`. It is for developing the Beacon phone app: sending alerts
from the admin panel and watching phones, screens and the band react, without the real Beacon.

- **Screens:** `https://beacon-test.gemberkoekje.nl/`. **Admin panel:** `/adm/`.
- **Phone app:** set its Beacon address to `https://beacon-test.gemberkoekje.nl`.

## Admin login

The only login is the code in the 1Password item **`beacon-test-secrets`** (vault `Gembercluster`),
field **`BEACON_ADMIN_CODE`**. Beacon's codes are five digits. None of the real event's codes work
here: `config.js` in this folder replaces the repository's own.

Without the item the pod still runs, but nobody can log in; the log says so at start. Beacon reads the
code at start, so after creating or changing the item, restart it:

```sh
kubectl -n beacon-test rollout restart deployment beacon-test
```

## How it runs

- **No image:** Beacon has none. An init container on `node:24-alpine` downloads the source at the
  commit in `BEACON_COMMIT` (`deployment.yaml`), copies `config.js` over the repository's own and
  runs `npm ci`. To test a newer Beacon, change the commit.
- **Runs an unmerged branch:** the commit is the head of
  [eosfrontier/eos-beacon#38](https://github.com/eosfrontier/eos-beacon/pull/38), the server changes
  for the phone app (logins checked on the server, alert expiry and priority on the server,
  `/api/broadcasts`). Once it's merged, pin a master commit instead.
- **Nothing is kept.** Every restart is a fresh Beacon: alert level green, no PA recordings.
- **Commands need the admin code.** With #38 the server only takes broadcasts, alert levels,
  resets and PA recordings from a connection that logged in; the admin panel logs in again by itself
  after a restart. Screens and the phone app only listen and need no login. PA recordings are capped
  at 2 MiB each; the 256 Mi volume limit stays as a backstop (past it the pod restarts fresh).
