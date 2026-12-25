# Death Star Bridge source

The Bridge is the web app that runs on the live Pi from `~/network-dashboard`. These files are a byte-for-byte copy of what ran there as of 2026-12-25. **No script in this repository installs or deploys them**, and `push_to_pi.sh` does not copy this folder.

| File | What it is |
|------|------------|
| `app.py` | The server: page, API, passkey login, Cast, admin actions |
| `index.html` | The page |
| `versions_tab.py` | Versions tab and the release-notes security classifier |
| `reactor.py` | Reactor Core |
| `eye.py` | The Eye |
| `cleanup.py` | Cleanup on the Overview tab: a fixed list of things it can clear |
| `gatekeeper_tab.py` | The Gatekeeper tab: pulls the [gatekeeper appliance](../gatekeeper/README.md)'s status API server-side |
| `model_idle.py` | Model idle tracking and unload |
| `eye_cleanup.py` | The idle watchdog run by cron |
| `image_monitor.py` | Image CVE scan and upstream checks; runs from `~/image-scan/`, not from here |
| `restart.sh` | Restarts the Bridge |
| `cast-volume.sh` | Sets the Office speaker's volume, run from cron |
| `local_config.example.json` | Placeholders for `local_config.json` |

## Look and layout

A Fluent UI dark theme in vanilla JavaScript: pitch-black pages, cards and sign-in page over the starfield, red-bordered buttons that fill red on hover, a set of Death Star icons, a black-metal Death Star with a red beam in the header (its pulse stops with reduced motion), a Death Star favicon (`/favicon.svg`), and Reactor Core and The Eye in Sith red. The Overview has a DNS Health panel under *Where Queries Go* and vitals rows that match the Gatekeeper tab's (*Throttled now* is the live state, not since boot); the Security tab shows image CVEs as cards; the Versions tab has a *Local, cron & scanned images* card. The nine tabs fit one desktop row and keep their icons when they show counts. Opening the Cast tab or picking a speaker connects to nothing, so no speaker chimes until a control is pressed.

## Image monitoring

`image_monitor.py` reads Docker, scans each image with Syft and Grype and writes two reports into the Bridge folder, which the Versions and Security tabs read. A run that cannot list Docker writes no all-clear: it keeps the previous reports, marks them with `inventory_error` and exits `2`. It pulls, builds and restarts nothing; for an ntopng without version labels it creates a never-started temporary container to copy the dpkg status file out, then removes it. The Versions tab, and Reactor Core's `/versions` with it, show a manifest `current` as unknown once the manifest is older than 48 hours, marked by a failed run or no longer lists the container, saved results included; a failed registry check is unknown; and Reactor Core's `/security` says unknown instead of all-clear. A scan counts only for the `image_id` it scanned: a rebuilt or recreated image reads **UNKNOWN — NOT SCANNED**, the Security tab lists it, and the Versions header reads **totals UNKNOWN** instead of the old counts (some [known gaps](../docs/pi/README.md#image-cve-monitoring) are left). Copy it to `~/image-scan/` with the two tools, checksum-verified, in `~/image-scan/bin/`; `./setup.sh` or `./update.sh` then schedule it (Monday to Saturday 05:23, Sunday 05:43, logging to `~/image-scan/logs/monitor.log`). Its reports, SBOMs, database and binaries stay on the Pi. [Deploying it, and its known gaps](../docs/pi/README.md#image-cve-monitoring).

## Serving

The HTTPS listener hands each new connection to its own thread before the TLS handshake (10 seconds to finish it), with an accept queue of 128, so a stalled client cannot keep others from connecting. Plain HTTP on 8080 serves localhost and the Cast announcement.

## Cleanup

`cleanup.py` answers `GET /api/cleanup` (sizes) and `POST /api/cleanup` (clear one category, or `all`; `"dry_run": true` changes nothing). It only runs its own fixed commands: request text never reaches a shell. Both calls use the same sign-in rules as every other API. Clean keeps Pi-hole's query history, recent Suricata archives (numbered or date-named), the version and image-scan reports and live ssh and tmux socket folders; some categories need `sudo -n`: read [Cleanup](../docs/pi/README.md#cleanup) before using them. `tests/cleanup-tests.sh` covers it, `tests/bridge-tests.sh` the Versions tab (its page run with node), the image monitor, Reactor Core, the vitals, Cast, speedtest, the page's tabs, the model calls, announcements and the HTTPS handshake, and `tests/gatekeeper-tests.sh` the Gatekeeper tab.

## Deploying a change

There is no installer. Deploying is a reviewed copy of the changed files by hand, after a dated backup of each, followed by a restart: [the steps](../docs/pi/README.md#the-death-star-bridge-source-bridge).

## Local configuration

The owner's LAN addresses, Cast device UUID and the gatekeeper API's URL and token are not in the source: `app.py`, `gatekeeper_tab.py` and `cast-volume.sh` read them from `local_config.json` beside themselves. Copy `local_config.example.json` to `local_config.json`, `chmod 600` it and replace every placeholder (delete the two `gatekeeper_` keys if you have no appliance). **The real file stays on the Pi and is never committed** (`.gitignore` excludes it). What each key does: [Local configuration](../docs/pi/README.md#local-configuration-local_configjson).

Passkey and session files, the backdoor token, CA and server keys, certificates, API keys and passwords, caches, activity state, logs, MP3s, model assets, the image-scan reports, `.bak` files and `local_config.json` stay on the Pi; `.gitignore` excludes everything in this folder but the files above and this README.

What the Bridge and its local AI do, how a change is deployed and rolled back by hand, and what `pi-audit.sh` checks: [docs/pi/README.md](../docs/pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan).
