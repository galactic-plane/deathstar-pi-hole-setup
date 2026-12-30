# Gatekeeper appliance source

The gatekeeper is a **second Pi**, not the Death Star Pi. It serves the unlock page for the Death Star Pi's encrypted root, and a token API that the Bridge uses for status, a fixed set of maintenance actions and the enrolled-device list. Where it sits: [home-lab diagram](../docs/images/home-lab-diagram.png).

**Rules**
- This folder is a byte-for-byte copy of the live appliance. Never edit it here: fix on the appliance first, then re-import.
- The appliance was built by hand. **No script in this repository installs or deploys it**, `push_to_pi.sh` skips this folder, and `setup.sh`, `update.sh` and `remove.sh` refuse to run on it.
- A rebuild must also [mask rpcbind and NFS](../docs/pi/README.md#setting-one-up-by-hand) by hand, or port 111 listens again.
- Never commit the API `token`, or the unlock page's `local_config.json`, `enrolled.db` (or its backups), `cert.pem`, `key.pem`, SSH unlock key or `initramfs_known_hosts`.
- The page unlocked the Death Star Pi after one deliberate restart (2026-12-29). That does not prove every reboot, power cut or device: keep SSH to the initramfs working.

| File | Installed as |
|------|--------------|
| `gatekeeper_api.py` | `/home/gate-keeper/gatekeeper-api/gatekeeper_api.py` (API, port 8787; its `token` file sits beside it, mode 600) |
| `gatekeeper-api.service` | systemd unit |
| `gatekeeper-maintenance` | `/usr/local/sbin/gatekeeper-maintenance`, `root:root` 755 (the only thing the API may run as root) |
| `gatekeeper-maintenance.sudoers` | `/etc/sudoers.d/gatekeeper-maintenance`, `root:root` 440, after `sudo visudo -cf` |
| `unlock/unlock_server.py`, `unlock/index.html`, `unlock/three.min.js` (Three.js r160, MIT) | `/home/gate-keeper/unlock/` (HTTPS, port 8443) |
| `unlock/enroll.py` | `/home/gate-keeper/unlock/enroll.py` (manages `enrolled.db`, which it never creates) |
| `unlock/local_config.example.json` | Placeholders for `local_config.json` (mode 600) |
| `unlock/gatekeeper-unlock.service` | systemd unit |

Operation, the allowlisted actions, setup by hand, the unencrypted SD card trade-off and known gaps: [the gatekeeper appliance](../docs/pi/README.md#the-gatekeeper-appliance-gatekeeper). Tests (stand-ins only): `tests/gatekeeper-tests.sh`, `tests/gatekeeper-unlock-tests.sh`.
