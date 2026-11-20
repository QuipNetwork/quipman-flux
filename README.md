# quipman-flux

The Flux side of [Travelling Quipman](https://gitlab.com/quip.network/travelling-quipman): the images and spec for its Flux app, and the tools that rehearse it. The app itself, and the scripts Orbit runs (`deploy/flux/`), live in the app's repository.

```
Flux front door (TLS) -> web -> api (Orbit, `production` branch) -> db
                                 bak: hourly backups to Storj
```

One instance, four components. A move to another host starts every volume empty, and the app comes back by itself:

| Data | Comes back from | If it cannot |
| --- | --- | --- |
| Database (share links, QPU usage, places) | `db`: newest hourly dump in `db/` | Refuses to start, and retries with a wait that doubles up to 30 minutes |
| Results | `api` start script: `results/`, which is only ever added to | Starts; retries at the next start |
| Prepared road data | `api` start script: one archive per state in `roads/` | Starts and rebuilds it from Geofabrik |

`db/` and `results/` are encrypted with rclone crypt; the passphrase is in the vault. `roads/` is public OSM data. The bucket is `quipman-backups`, and each component has its own Storj key, scoped to its prefix.

## Images

| Directory | Image | What it is |
| --- | --- | --- |
| `web/` | `:web-<commit>` | The app's nginx base. It serves the page and config that each API release writes to the `page` mount, and reloads when they change. Everything but `/api/health` is behind one login, and its log goes to observe. |
| `db/` | `:db-<commit>` | The app's PostGIS, restored from Storj on an empty volume. |
| `bak/` | `:bak-<commit>` | The hourly dump and results copy, and the heartbeat after each good cycle. |
| `osrm-bundle/` | a tarball | The OSRM tools of `osrm-backend:v26.10.0-debian` with the glibc they need: Orbit's image has an older one. `build.sh` makes it byte-for-byte from the pinned image. |

`scripts/build-images.sh` builds and checks the three images, and `PUSH=1` pushes them and prints their digests. `osrm-bundle/upload.sh <sha256>` uploads the bundle to this project's package registry, only if it matches the checksum the app pins. Tags never move: FluxOS re-checks every tag's digest every 6 hours and redeploys the whole app when it differs, even when the spec names a digest. Images are amd64 only.

## Operating

- **First deploy, in two steps.** Register `spec/quipman.register.json`: no secrets, no `GIT_REPO_URL` and no `ALLOW_EMPTY_RESTORE`. Until the next step `api`, `db` and `web` refuse to start, so nothing is written to their volumes and nothing is served. Then one update adds everything in `spec/quipman.update.json`; the secrets come from values staged with `flux-arm stage`. Why not placeholders: Orbit saves its clone URL, token included, in `/app/config.json` on its first run and keeps it, and postgres keeps the password of its first initialisation. `scripts/register-specs.py` writes both files from the template.
- **After the first deploy.** `ALLOW_EMPTY_RESTORE=1` is on `db` because there is no dump yet. Remove it once the first dump and every state's road data are in the bucket. That update can move the app, which is then its first real restore.
- **db refuses to start.** Its log says why and when it tries again. Fix the bucket access and it recovers by itself. Only if the data is gone for good, set `ALLOW_EMPTY_RESTORE=1` for one start, then remove it.
- **Spec.** `spec/quipman.template.json`, with every secret as a `<placeholder>`. A change to `hdd` or to the list of components empties every volume.
- **Login.** `web` does not start without `QUIPMAN_WEB_LOGIN`, one line `user:<SHA-512 crypt hash>` that `scripts/web-login-line.sh` prints for a password it reads. The password is in the vault and with its user. To change it, stage a new line and update the spec. `/api/health` stays open for the outside uptime check.
- **Logs.** nginx logs the visitor's network only (/24 or /48), to the container log as before. With `ONEUPTIME_TELEMETRY_KEY` set (the observe ingestion key "quipman"), they also go to observe.quip.network as the service `quipman-web`, which keeps logs for 30 days. The API's start script ships its log the same way, as `quipman-api`. On `web`, a spool in `/tmp/quipman-logs` (two files of 20 MB) and the collector's queue there carry the log over restarts and observe outages. A move loses only what was not sent yet. The log never holds up nginx: without the key, or with the collector down, the page is served as before.

## Tests

- `test/web-checks.sh <image> <travelling-quipman checkout> [ref ...]`: the login, the log's way to a local OTLP sink, its addresses, rotation, restarts and an outage of the sink, with the page and template of each ref and a stub API.
- `test/api-logs-orbit.sh <web image> <travelling-quipman checkout> <otelcol-k8s tarball>`: the app's `deploy/flux/logs.sh` in the Orbit image, shipping `app.log` to a local sink once per line across Orbit's logrotate, a second start, a killed collector and a closed output pipe.
- `test/db-drills.sh`: every way a restore can fail must refuse an empty database, keep refusing over restarts, and recover once the bucket is readable.
- `rehearsal/stack.sh`: the whole app on this machine, with Orbit building from a local repository and MinIO, or a Storj rehearsal key, standing in for the bucket.
