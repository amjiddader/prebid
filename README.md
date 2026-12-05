# prebid

Prebid Server + Prebid Cache for `ads.furystream.com` on a plain Ubuntu/Debian VPS behind Cloudflare.
No Docker, no database. Redis is used by Prebid Cache only and listens on localhost.

```
Cloudflare ──443──> nginx ──> prebid-server  127.0.0.1:8000   (stored requests = JSON files in this repo)
                         └──> prebid-cache   127.0.0.1:2424 ──> redis 127.0.0.1:6379
```

## Deploy

```bash
git clone <this repo> /opt/prebid && cd /opt/prebid
vi .env                                  # the one settings file (domain, passwords, providers)
# put the Cloudflare Origin cert/key into certs/cloudflare-origin.pem and .key
bash setup.sh --install --dry-run        # review
sudo bash setup.sh --install
```

Later: `git pull && sudo bash setup.sh --update`. `bash setup.sh --help` lists everything.

| Command | What it does |
|---|---|
| `--install` | Packages, `.deb` files, configs, certificate, nginx, services, health checks. Re-runnable. |
| `--update` | `git pull --ff-only`, newer `.deb`, re-sync configs, restart only what changed. |
| `--check` | Read-only validation of settings, certificate, `.deb` files; shows service status. |
| `--dry-run` | Modifier. Prints every action, changes nothing, works without root. |
| `--env FILE` / `--no-pull` | Overrides file / skip the pull in `--update`. |

## Settings

`.env` lists every setting. Empty = Prebid's default (or generated, for passwords). Precedence: `--env FILE` > `.env` > `/etc/prebid/prebid.env` (deployed).
The merged result lives in `/etc/prebid/prebid.env` (root, 600); systemd reads `/etc/prebid/prebid-server.env` and `prebid-cache.env`.
Any `PBS_*` / `PBC_*` key works (config path `a.b.c` becomes `PBS_A_B_C`).

## Cloudflare

- Fill `certs/cloudflare-origin.pem` and `.key` (key is git-ignored), set Cloudflare SSL mode to **Full (strict)**.
- nginx trusts `CF-Connecting-IP` only from Cloudflare ranges (`00-cloudflare-realip.conf`, refreshed weekly by a timer).
  Prebid gets one normalized client IP in `X-Forwarded-For` / `X-Real-IP`; `CF-IPCountry` and `CF-Ray` are passed along.
- Optional `FIREWALL_CLOUDFLARE_ONLY=yes` limits ports 80/443 to Cloudflare with ufw.

## Admin endpoints

Prebid Server has no admin UI. Its admin port (127.0.0.1:6060) is published at `https://ads.furystream.com/admin/`
(`/admin/version`, `/admin/currency/rates`, optional `/admin/debug/pprof/`) behind nginx basic auth.
Set `ADMIN_USER` / `ADMIN_PASSWORD` in `.env` (empty password = generated, stored in `/etc/prebid/prebid.env`),
optionally `ADMIN_ALLOW_IPS`. `ADMIN_ENABLED=no` removes it.

## Providers

ExoClick, HilltopAds and Adsterra are predefined as custom OpenRTB providers, off until you set `<NAME>_ENABLED=yes` and
`<NAME>_ENDPOINT` in `.env`. How to add and configure providers: **[guide.md](guide.md)**.

## Prebid configuration (this repo is the source of truth)

- `config/prebid-server/pbs.yaml`, `default-request.json`, `stored/` (stored requests and imps as JSON)
- `config/prebid-cache/config.yaml`
- A new server only needs this repo plus your `.env` and certificate key.

## Packages

`.github/workflows/build-deb.yml` builds static `prebid-server` and `prebid-cache` `.deb` files (amd64, arm64) and commits
them to `debs/`. Versions are pinned in `packaging/versions.env`. Run the workflow manually or push a change under `packaging/`.
