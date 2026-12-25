# Gatekeeper appliance

The gatekeeper is a **second Pi**, not the Death Star Pi. It serves the unlock page for the Death Star Pi's encrypted root and a status API for the Bridge. These files are a byte-for-byte copy of what ran on the appliance on 2026-12-25: it was built live, and **no script in this repository installs or deploys them**. `push_to_pi.sh` does not copy this folder, and `setup.sh`, `update.sh` and `remove.sh` refuse to run on the appliance. The deliberate test reboot unlocked from the page has not been done yet.

| File | What it is |
|------|------------|
| `gatekeeper_api.py` | Read-only status API on port 8787: vitals, Tailscale, software, services and pending updates |
| `gatekeeper-api.service` | Its systemd unit; it names the appliance's user and paths |
| `unlock/unlock_server.py` | The unlock page's HTTPS server on port 8443: enrolled devices only, rate limited, passphrase in memory only |
| `unlock/index.html` | The page: hologram Death Star, passkey field, core state, hyperspace warp to the Bridge, favicon |
| `unlock/three.min.js` | Three.js r160 (MIT, header intact), served by the appliance itself |
| `unlock/local_config.example.json` | Placeholders for `local_config.json` (the initramfs and core addresses, the enrolled devices) |
| `unlock/gatekeeper-unlock.service` | Its systemd unit |

The API answers only loopback, `192.168.0.0/24` and the tailnet ranges, then only with the bearer token from the `token` file beside it. It never changes anything and never runs `apt update`; what it cannot prove reads unknown. The Bridge's Gatekeeper tab (`bridge/gatekeeper_tab.py`) reads it.

**Never committed** (`.gitignore` excludes everything here but the files above and this README): the API's `token`, and the unlock page's `local_config.json`, `cert.pem`, `key.pem`, SSH unlock key and `initramfs_known_hosts`.

`tests/gatekeeper-tests.sh` tests the API and the tab, `tests/gatekeeper-unlock-tests.sh` the unlock page, both with stand-ins.

How it works, how to set one up by hand, the trade-off of its unencrypted SD card and its known gaps (one silent client can block the unlock page, for one): [docs/pi/README.md](../docs/pi/README.md#the-gatekeeper-appliance-gatekeeper).

