# Death Star Bridge source

The Bridge is the web app on the live Pi (`~/network-dashboard`). This folder is a byte-for-byte copy of its source.

**Rules**
- Never edit or reformat these files here. Fix on the Pi first, then re-import byte for byte.
- No script in this repository installs or deploys them; `push_to_pi.sh` skips this folder. Merged is not deployed.
- The real `local_config.json` (LAN addresses, Cast device UUID, gatekeeper URL and token) stays on the Pi, mode 600. Only the placeholder example is committed.
- Passkey and session files, the backdoor token, CA and server keys and certificates, API keys, passwords, caches, logs, model assets, scan reports, the backup record, the watchdog's state and captures and `.bak` files stay on the Pi. `.gitignore` allows only the files below.

| File | What it is |
|------|------------|
| `app.py` | Server: page, API, passkey login, Cast, admin actions |
| `index.html` | The page |
| `versions_tab.py` | Versions and Security tabs, and their [cache refresh](../docs/pi/README.md#versions-cache) (thread and cron) |
| `reactor.py` | Reactor Core |
| `eye.py` | The Eye |
| `cleanup.py` | Cleanup on the Overview tab |
| `command_tab.py` | Command tab: one roll-up of exit node, unlock, backup, updates, clients, security, dependencies and power |
| `gatekeeper_tab.py` | Gatekeeper tab and the enrolled unlock devices, through the [appliance](../gatekeeper/README.md)'s API |
| `model_idle.py` | Model idle tracking and unload |
| `eye_cleanup.py` | Idle watchdog (cron) |
| `orphan_watchdog.py` | [Orphan busy-loop watchdog](../docs/pi/README.md#orphan-busy-loop-watchdog) (cron, every 5 min) |
| `image_monitor.py` | Image CVE scan and upstream checks; runs from `~/image-scan/`, not `~/network-dashboard/` |
| `restart.sh` | Restarts the Bridge |
| `cast-volume.sh` | Sets a speaker's volume (cron) |
| `local_config.example.json` | Placeholders for `local_config.json` |

How it works, how to deploy and roll back a change by hand, and known gaps: [Outside This Repo](../docs/pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan). Tests: `tests/bridge-tests.sh`, `tests/cleanup-tests.sh`, `tests/command-tests.sh`, `tests/gatekeeper-tests.sh`.
