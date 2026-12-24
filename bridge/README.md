# Death Star Bridge source

The Bridge is the web app that runs on the live Pi from `~/network-dashboard`. These files are a byte-for-byte copy of what ran there on 2026-12-23. **No script in this repository installs or deploys them**, and `push_to_pi.sh` does not copy this folder.

| File | What it is |
|------|------------|
| `index.html` | The page |
| `versions_tab.py` | Versions tab and the release-notes security classifier |
| `reactor.py` | Reactor Core |
| `eye.py` | The Eye |
| `model_idle.py` | Model idle tracking and unload |
| `eye_cleanup.py` | The idle watchdog run by cron |
| `restart.sh` | Restarts the Bridge |

`app.py` (the server) and `cast-volume.sh` are **not here yet**: they write down values of the owner's network and devices, which a public repository must not carry. Without them these files cannot run on their own.

Passkey and session files, the backdoor token, CA and server keys, certificates, API keys and passwords, caches, activity state, logs, MP3s, model assets and `.bak` files stay on the Pi; `.gitignore` excludes everything in this folder but the files above.

What the Bridge and its local AI do, how a change is deployed and rolled back by hand, and what `pi-audit.sh` checks: [docs/pi/README.md](../docs/pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan).
