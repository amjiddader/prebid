# Guide: providers, bidders and settings

Everything below lives in this repo. A new VPS needs only `git clone` + `sudo bash setup.sh --install`.
After any change: commit, push, then on the server `git pull && sudo bash setup.sh --update`
(`--update` does the pull itself, and restarts Prebid Server because it reads these files at startup).

| I want to... | Edit |
|---|---|
| change a setting, enable a provider, set a password | `.env` |
| define a new custom provider | `config/prebid-server/bidders/<name>.yaml` + `.env` |
| set which provider/params an ad slot uses | `config/prebid-server/stored/stored_imps/*.json` |
| change request-wide defaults (currency, tmax, targeting) | `config/prebid-server/default-request.json` |
| change low-level Prebid Server behaviour | `config/prebid-server/pbs.yaml` (or a `PBS_*` key in `.env`) |

Check before deploying: `bash setup.sh --check`, preview: `bash setup.sh --update --dry-run`.

---

## 1. Turn on ExoClick, HilltopAds or Adsterra

These three are **not** built-in Prebid Server bidders. They are shipped as custom providers (aliases of the
generic OpenRTB adapter `epom`, which forwards a standard OpenRTB 2.x request to any URL and reads a standard
OpenRTB response). They stay **off** until you give the real endpoint, because the URL is network and account
specific and must come from your account manager.

1. Ask the network for: the **OpenRTB 2.x endpoint URL**, and any ids they require per placement (zone/site/tag id).
2. In `.env`:
   ```
   EXOCLICK_ENABLED=yes
   EXOCLICK_ENDPOINT=https://<url-from-exoclick>
   ```
   (`HILLTOPADS_*`, `ADSTERRA_*` work the same way.)
3. Put the placement ids into a stored imp (section 3) under `ext.prebid.bidder.exoclick`.
4. Deploy: `sudo bash setup.sh --update`. Setup refuses to continue if `ENABLED=yes` has no valid endpoint.
5. Verify: `curl -s https://ads.furystream.com/info/bidders | tr ',' '\n' | grep -i exoclick`.

Limits you should know:
- The network must speak OpenRTB over HTTP and return a standard bid response. If it only offers ad tags, direct
  links, pop/push scripts or its own API, it cannot be used through Prebid Server.
- The request must carry a device IP. Prebid Server fills it from `X-Forwarded-For`, which nginx sets to the real
  client IP behind Cloudflare.
- Usersync (cookie matching) is not set up for custom providers.

## 2. Add another custom provider (any OpenRTB endpoint)

1. Copy a file: `cp config/prebid-server/bidders/exoclick.yaml config/prebid-server/bidders/mynet.yaml`
2. Edit the comment lines only. The name is the filename: lowercase letters and digits only.
3. Add to `.env`:
   ```
   MYNET_ENABLED=no
   MYNET_ENDPOINT=
   ```
4. Enable it later exactly like section 1.

Do not put the real URL in the YAML. The YAML keeps a placeholder and `.env` supplies the endpoint, so the
provider is switched on or off from `.env` alone. Removing the YAML file removes the provider on the next
`--update`.

## 3. Choose providers and params for an ad slot (stored imps)

A stored imp is a JSON file. Its file name (without `.json`) is the id you refer to from Prebid.js or from a request.

`config/prebid-server/stored/stored_imps/home-top.json`
```json
{
  "banner": { "format": [ { "w": 300, "h": 250 } ] },
  "ext": {
    "prebid": {
      "bidder": {
        "exoclick":   { "zoneid": "123456" },
        "hilltopads": { "zone": "7890" },
        "appnexus":   { "placementId": 13144370 }
      }
    }
  }
}
```
The names inside `bidder` are the provider names. For custom providers the params can be anything the network wants:
they arrive in the outgoing request at `imp[].ext.bidder`. For built-in bidders the params must match that bidder's
schema (section 4). The names `zoneid`/`zone` above are examples; use what the network told you.

Test (from anywhere):
```bash
curl -s https://ads.furystream.com/openrtb2/auction -H 'Content-Type: application/json' -d '{
  "id": "t1",
  "site": { "page": "https://example.com/" },
  "device": { "ua": "curl" },
  "imp": [ { "id": "1", "ext": { "prebid": { "storedrequest": { "id": "home-top" } } } } ],
  "ext": { "prebid": { "storedrequest": { "id": "example-request" } } }
}'
```
Add `"test": 1` and `"ext":{"prebid":{"debug":true}}` (needs `PBS_DEBUG_OVERRIDE_TOKEN` header
`x-pbs-debug-override`) to see what each provider was sent and returned.

## 4. Use a built-in Prebid bidder (appnexus, rubicon, pubmatic, ...)

About 400 bidders ship in the package, enabled by default.
- List: `curl -s https://ads.furystream.com/info/bidders`; details: `/info/bidders/<name>`; param schema: `/bidders/params`.
- Params: add them under `ext.prebid.bidder.<name>` in a stored imp. Reference: https://docs.prebid.org/dev-docs/pbs-bidders.html
- Server-side credentials some bidders need go in `.env` as `PBS_ADAPTERS_<NAME>_<KEY>`, for example
  `PBS_ADAPTERS_RUBICON_XAPI_USERNAME`, `PBS_ADAPTERS_RUBICON_XAPI_PASSWORD`, `PBS_ADAPTERS_APPNEXUS_PLATFORM_ID`.
- Turn one off: `PBS_ADAPTERS_<NAME>_DISABLED=true`. Re-point one: `PBS_ADAPTERS_<NAME>_ENDPOINT=https://...`.

## 5. Settings in `.env`

`.env` lists every option. Empty means "use Prebid's default". Two rules:
- Any `PBS_*` or `PBC_*` key works, even if not listed. A config path `a.b.c` becomes `PBS_A_B_C`
  (for example `auction_timeouts_ms.max` becomes `PBS_AUCTION_TIMEOUTS_MS_MAX`).
- Passwords left empty (`REDIS_PASSWORD`, `ADMIN_PASSWORD`) are generated on first install and kept on the server in
  `/etc/prebid/prebid.env`. Read one with `sudo grep ^ADMIN_PASSWORD /etc/prebid/prebid.env`.

Admin: `https://ads.furystream.com/admin/` (user `ADMIN_USER`, password `ADMIN_PASSWORD`). It only shows version,
currency rates and optionally pprof. Providers cannot be added there; that happens in this repo.

## 6. Remove or disable a provider

- Pause it: set `<NAME>_ENABLED=no` in `.env`, then `--update`.
- Delete it: remove `config/prebid-server/bidders/<name>.yaml`, its `.env` keys and its entries in stored imps, then `--update`.

## 7. When something fails

```bash
bash setup.sh --check                                  # validates .env, certificate, .deb files
journalctl -u prebid-server -n 80 --no-pager           # startup errors name the bad setting or bidder
curl -s http://127.0.0.1:8000/status                   # on the server
ls /etc/prebid-server/stored/stored_imps               # deployed copies of your JSON
```
Prebid Server refuses to start if a bidder is enabled with an invalid endpoint. `setup.sh` validates that before
anything is changed, and keeps backups of replaced files in `/var/backups/prebid/<timestamp>/`.
