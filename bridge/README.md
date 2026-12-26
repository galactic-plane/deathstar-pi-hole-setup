# Death Star Bridge source

The Bridge is the web app on the live Pi (`~/network-dashboard`). This folder is a byte-for-byte copy of its source.

**Rules**
- Never edit or reformat these files here. Fix on the Pi first, then re-import byte for byte.
- No script in this repository installs or deploys them; `push_to_pi.sh` skips this folder. Merged is not deployed.
- The real `local_config.json` (LAN addresses, Cast device UUID, gatekeeper URL and token) stays on the Pi, mode 600. Only the placeholder example is committed.
- Passkey and session files, the backdoor token, CA and server keys and certificates, API keys, passwords, caches, logs, model assets, scan reports and `.bak` files stay on the Pi. `.gitignore` allows only the files below.

| File | What it is |
|------|------------|
| `app.py` | Server: page, API, passkey login, Cast, admin actions |
| `index.html` | The page |
| `versions_tab.py` | Versions and Security tabs |
| `reactor.py` | Reactor Core |
| `eye.py` | The Eye |
| `cleanup.py` | Cleanup on the Overview tab |
| `gatekeeper_tab.py` | Gatekeeper tab: status, cleanup and allowlisted actions on the [appliance](../gatekeeper/README.md) |
| `model_idle.py` | Model idle tracking and unload |
| `eye_cleanup.py` | Idle watchdog (cron) |
| `image_monitor.py` | Image CVE scan and upstream checks; runs from `~/image-scan/` |
| `restart.sh` | Restarts the Bridge |
| `cast-volume.sh` | Sets a speaker's volume (cron) |
| `local_config.example.json` | Placeholders for `local_config.json` |

How it works, how to deploy and roll back a change by hand, and known gaps: [Outside This Repo](../docs/pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan). Tests: `tests/bridge-tests.sh`, `tests/cleanup-tests.sh`, `tests/gatekeeper-tests.sh`.
