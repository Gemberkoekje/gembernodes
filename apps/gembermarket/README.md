# gembermarket

The website of the game GemberMarket Logistics, https://market.gemberkoekje.nl, with one beta of the game to download.

Page and zip are both in the image, `ghcr.io/gemberkoekje/gembermarket-site`, which Caddy serves. The private repo
Gemberkoekje/GemberMarket builds it after every beta it releases (`.github/workflows/ci-gembermarket.yml`, job
"Website image"); the page is `site/` there. No database, no volume, no secrets but the pull secret.

## Make a new beta public

1. Try it: the [releases](https://github.com/Gemberkoekje/GemberMarket/releases) have the same zip.
2. Put its version in the image's tag in [deployment.yaml](deployment.yaml), for example `0.1.42-beta`, and merge that.

A change to the page itself goes the same way: it is in the image of the first beta after it. To go back, put the old tag
back.

## Check

```bash
curl -sI https://market.gemberkoekje.nl | head -1              # HTTP/2 200
curl -sI http://market.gemberkoekje.nl | grep -i location      # https://market.gemberkoekje.nl/
curl -s https://market.gemberkoekje.nl | grep -o 'href="/download/[^"]*"'
```
