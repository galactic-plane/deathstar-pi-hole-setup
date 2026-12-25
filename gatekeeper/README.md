# Gatekeeper appliance API

The gatekeeper is a **second Pi**, not the Death Star Pi, meant to serve the Death Star Pi's unlock page one day. **That page is not built.** These files are a byte-for-byte copy of the status API that ran on the appliance on 2026-12-25. **No script in this repository installs or deploys them**, `push_to_pi.sh` does not copy this folder, and `setup.sh`, `update.sh` and `remove.sh` refuse to run on the appliance.

| File | What it is |
|------|------------|
| `gatekeeper_api.py` | Read-only status API on port 8787: vitals, Tailscale, software, services and pending updates |
| `gatekeeper-api.service` | Its systemd unit; it names the appliance's user and paths |

It answers only loopback, `192.168.0.0/24` and the tailnet ranges, then only with the bearer token from the `token` file beside it (mode 600, **never committed**: `.gitignore` excludes everything here but these files). It never changes anything and never runs `apt update`. The Bridge's Gatekeeper tab (`bridge/gatekeeper_tab.py`) reads it. `tests/gatekeeper-tests.sh` tests both with stand-ins.

How it works, how to set one up by hand, and its known gaps (the firewall reads as INACTIVE, for one): [docs/pi/README.md](../docs/pi/README.md#the-gatekeeper-appliance-gatekeeper).
