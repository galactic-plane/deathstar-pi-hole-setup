# Death Star Pi-hole Setup

Scripts and source for a home-network server on a Raspberry Pi 5: Pi-hole ad-blocking DNS, monitoring (Grafana, Prometheus) and a security stack (Unbound, Suricata, ntopng, Alertmanager, ntfy). Pi-hole and monitoring come from the [internet-pi](https://github.com/geerlingguy/internet-pi) playbook.

| Part | What it is | How it gets installed |
|---|---|---|
| [`deathstar-pi-hole-setup/`](docs/pi/README.md) | Pi scripts: install, check, audit, update, remove | `./push_to_pi.sh`, then `./setup.sh` on the Pi |
| Repository root | Scripts you run on your computer: deploy, connect, check | Nothing to install |
| [`bridge/`](bridge/README.md) | The Death Star Bridge, the Pi's web control panel, with the [orphan watchdog](docs/pi/README.md#orphan-busy-loop-watchdog) | By hand |
| [`gatekeeper/`](gatekeeper/README.md) | A second Pi: unlock page for the encrypted root, its enrolled-device database, and a token API for status and a fixed set of maintenance actions | By hand |
| Optional extras | [Image CVE monitoring](docs/pi/README.md#image-cve-monitoring), [local AI](docs/pi/README.md#local-ai), Tor, netscan, Fing agent | By hand; the audit checks them |

No script here installs the extras. Once you have deployed the image scan, `setup.sh` and `update.sh` schedule it, plus a refresh job for the Bridge's Versions cache; `remove.sh` can remove the scan jobs (the refresh job stays with the Bridge).

![Home lab overview: LAN clients, router, internet and Tailscale; the admin devices (phone, PC, stormtrooper); deathstar.core with Pi-hole and Unbound, the Bridge, the Docker monitoring stack, local AI, Tor and its encrypted root; the gatekeeper appliance with its unlock page and status and control API; and the change process, noting that the gatekeeper unlock was proven end to end on 2026-12-29.](docs/images/home-lab-diagram.png)

## Tested status

This is the house DNS server, so read this first.

| What | Status |
|---|---|
| The stack on the production Pi 5 (16 GB, 1 TB NVMe, Debian 13) | In production. Last recorded audit (2026-12-30): 91 passed, 12 warnings, 0 failed. **Not an all-clear:** that day's image rescan still found 1 critical and 178 high fixable CVEs (0 known exploited), mostly Grafana, with no newer image tag |
| Encrypted root | Migrated by hand on 2026-12-21 and proven through several real boots, including an unlock from the owner's phone. `update.sh` passed the scripts' boot-file guard on the Pi on 2026-12-29. No `remove.sh` run is recorded there, and the guard's restore path has only run against fakes |
| Script changes after the 2026-12-23 deploy | Unit-tested with fake commands. The Pi's copies matched `7d32edf` on 2026-12-30; the `remove.sh` cleanup rule that keeps local builds was then changed there first and imported from it. The new Versions-refresh scheduling has not run there (that cron job was added by hand). No `setup.sh` or `remove.sh` run from them is recorded there |
| `bridge/` | Imported byte for byte from the live Pi, where it was built and run. Here it is compile-checked and partly unit-tested; nothing has been deployed from this repository |
| `gatekeeper/` | Imported byte for byte from the live appliance, which was built by hand. Here it is unit-tested with stand-ins; no script installs it |
| Gatekeeper actions | **UPDATE GATEKEEPER** run live 2026-12-30: nothing to upgrade, no reboot needed; it only *checks* the EEPROM. The pending EEPROM update (2 Dec 2026) was then applied by hand with a gatekeeper-only reboot, and rpcbind/NFS were [masked](docs/pi/README.md#setting-one-up-by-hand). "CLEAN EVERYTHING" has **not** been run live on the gatekeeper |
| Unlocking from the gatekeeper page | **Proven once, 2026-12-29:** the owner restarted the Pi, the page unlocked its encrypted root and the Pi was verified healthy. A 2026-12-26 attempt had failed until `ssh -tt` gave `cryptroot-unlock` a terminal. One restart does not prove every reboot, power cut or enrolled device: keep SSH to the initramfs working as the fallback |
| `./setup.sh` on blank media | Not rehearsed end to end |
| `./update.sh` on a real older install | One Docker-method run on the production Pi (2026-12-29) exited 0 and found local-build faults. They are fixed, but `update.sh` has **not** been re-run there since. Otherwise unit tests, fixtures and the replica |
| Host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh`) | No unit suite |
| Other Pi models and OS releases | Untested |

**Merged is not deployed.** Code goes to the Pi only after a throwaway Debian 13 replica (on stormtrooper) passes a full run of setup, remove, status, update and audit. The last run (2026-12-30, `7d32edf`, rootless on amd64) passed apart from what such a container cannot do: the arm64 ntopng image does not build (the one audit failure, beside 40 passes and 2 warnings), and `remove.sh` could not undo the container's own mounts and hostname. That run predates the change that makes `remove.sh`'s cleanup keep local builds.

## Quick start

**Your computer:** Bash 4.4+, `jq`, `ssh`, `ssh-keygen`, `ssh-copy-id`, `rsync`, `ping`, `sha256sum` (or `shasum`) and Python 3. [Details and optional tools](docs/host/README.md).

**The Pi:** Raspberry Pi 5, Debian 13 (trixie) aarch64, SSH enabled, a normal user with `sudo`, internet access.

```bash
git clone https://github.com/galactic-plane/deathstar-pi-hole-setup.git
cd deathstar-pi-hole-setup
cp .env.example .env      # set DEATHSTAR_PI_HOST and DEATHSTAR_PI_USER
./integrity-check.sh
./push_to_pi.sh
./connect_to_pi.sh
```

Then on the Pi, in `~/Repo/deathstar-pi-hole-setup/`:

```bash
sudo apt update && sudo apt install -y jq
./setup.sh
./status.sh
```

- **Put your own address in `.env`.** `config.json` ships the owner's lab address as the default, so pressing Enter without one aims the scripts at it.
- If key login is not set up, `./push_to_pi.sh` creates an `ed25519` key **with no passphrase** (only if you have none), installs it and exits. Run it again to deploy. Make your own key first if you want a passphrase. Password login on the Pi is left as it is.
- `setup.sh` asks a few questions and can reboot the Pi by itself. Run it again afterwards; it resumes.
- Finish with [the router step](#point-your-router-at-the-pi), or nothing uses Pi-hole.

## Commands

### On your computer (repository root)

| Command | What it does |
|---|---|
| `./push_to_pi.sh` | Compare the Pi with this repository, then deploy. Files changed on the Pi are not replaced without confirmation |
| `./push_to_pi.sh --check-drift` | Compare only. Exit 0 in sync, 1 differs or nothing deployed, 2 cannot check |
| `./push_to_pi.sh --quick` | No preview or confirmation; stops on drift |
| `./push_to_pi.sh --force` | Replace files changed on the Pi; the Pi's copies are saved under `backups/` |
| `./push_to_pi.sh --status` / `--ssh` | Show what is deployed / open a shell in the deployed folder |
| `./connect_to_pi.sh ["command"]` | SSH into the deployed folder, or run one command there. `--info` only shows the settings |
| `./integrity-check.sh` | Offline checks and the unit tests in `tests/`. Exit 1 when a check fails. Options: `--skip-tests`, `--drift`, `--urls`, `--online` |

### On the Pi (as your normal user)

| Command | What it does |
|---|---|
| `./setup.sh` | Install, or resume an install. Options: `--status`, `--reset` (forgets progress, removes no software), `--debug`, `--help` |
| `./status.sh` | Health check with suggested fixes. Changes no service or configuration, but installs Python 3 and pip with `apt` if missing (never on an encrypted root) and upgrades Rich with `pip3 --break-system-packages` |
| `./pi-audit.sh` | Read-only audit. `--security` for that subset, `--no-color`. Exit 0 pass, 1 warnings, 2 failures, 64 bad option |
| `./update.sh` | Update everything and migrate an older install. Menu: 1 Docker Compose (recommended), 2 Ansible playbook, 3 cancel. It can exit 0 and still list items needing attention: read them |
| `./remove.sh` | The first run only writes `~/deathstar_removal_config.json`. Enable items, run again and type `EXECUTE REMOVAL PLAN`. Exit 1 when anything selected was not removed or restored |

- `DRY_RUN=1 ./setup.sh` is **not a full dry run**: system updates, Docker, the playbook and containers really run.
- `DS_ENABLE_RPI_CONNECT=yes` opts in to Raspberry Pi Connect; `DS_REMOVE_AUTOLOGIN=yes|no` answers the autologin question.
- Setting `REMOVE_ALL=true` inside `remove.sh` selects everything, Docker and every image included (local builds too), and on the second run removes it **without** the confirmation phrase.

What each script does, its exit codes and how to undo it: [docs/pi](docs/pi/README.md) and [docs/host](docs/host/README.md).

## Safety

### The Pi is the house DNS server

While it is off, rebooting or mid-update, devices that only know the Pi cannot resolve names. Reboot when nobody needs the internet, and write down your router's old DNS settings first.

### Encrypted root and unlock

- An encrypted root (LUKS2) is optional and set up by hand. No script creates, changes or removes it, its passphrases or the initramfs hooks. Keep the separate recovery passphrase safe.
- There is no automatic unlock, on purpose. **After every reboot or power cut the Pi waits, and DNS is down, until you unlock it** (SSH to its initramfs and run `cryptroot-unlock`, or use the gatekeeper's unlock page).
- `setup.sh`, `update.sh` and `remove.sh` check the boot files around their own package operations. `unattended-upgrades` and anything you install by hand are **outside that guard**: run `./pi-audit.sh` after such a change and before a planned reboot.
- Do not reboot while the audit's disk encryption section fails.
- The gatekeeper page unlocked the Pi after one deliberate restart (2026-12-29). **Do not rely on the page as your only way in:** keep SSH to the initramfs working.
- The gatekeeper's SD card is not encrypted. It holds the SSH unlock key, so someone who takes or swaps the card could serve a look-alike page that captures the passphrase.

### Passkeys and secrets

| Secret | Where it lives |
|---|---|
| Your Pi's address and user | `.env` in this folder (git-ignored) |
| Pi-hole and Shelly passwords | `~/pi-hole/.env`, `~/shelly-plug-prometheus/.env` (mode 600) |
| Grafana password | Grafana's database; the first-start copies are deleted |
| Fing API key, Bridge CA key, passkeys, sessions, backdoor token, ntopng password, `local_config.json` (includes the gatekeeper URL and token) | `~/network-dashboard/` on the Pi |
| Gatekeeper API token | `~/gatekeeper-api/token` on the appliance (mode 600) |
| Unlock page config, enrolled devices (`enrolled.db`), TLS key, SSH unlock key, pinned initramfs host key | `~/unlock/` and `~/.ssh/` on the appliance |
| Disk passphrases | Not stored by anything here. The unlock page holds the one you type in memory only |

- Never commit any of these. `.gitignore` and `integrity-check.sh` guard the common cases, not every case.
- The Bridge needs a passkey over HTTPS (port 8443), but **anything on the Pi itself calls every API without logging in**, and so does anyone with its backdoor token. Plain HTTP (8080) gives the LAN only the Cast announcement file.
- The unlock page (HTTPS, port 8443 on the appliance) answers only enrolled devices, with at most 5 attempts per 10 minutes each.
- The gatekeeper API (port 8787) is **plain HTTP**: its bearer token crosses the LAN unencrypted. A tailnet `gatekeeper_url` is encrypted by Tailscale.

### Network exposure

- Pi-hole (53, 80, 443), Grafana (3030) and Prometheus (9090, no login) are published on every interface, as are the optional Shelly (9924) and Starlink (9451) exporters. **UFW does not filter Docker-published ports.** Keep the Pi behind your router's NAT and forward no ports to it.
- ntfy has no login, so it is published on the Pi's tailnet address only (`127.0.0.1` if there is none). ntopng listens on `127.0.0.1:3000` only.
- No script creates or edits a sudoers rule ([passwordless sudo](docs/pi/README.md#passwordless-sudo) is your choice) or switches Pi-hole blocking on or off.

### The appliance fence and the source rule

- `setup.sh`, `update.sh` and `remove.sh` refuse to run where `gatekeeper-api.service`, `gatekeeper-unlock.service` or `/usr/local/sbin/gatekeeper-maintenance` exists. `push_to_pi.sh` never sends `gatekeeper/` or `bridge/`.
- **Never push to the gatekeeper appliance:** `push_to_pi.sh` does not check what it is pushing to.
- `bridge/` and `gatekeeper/` are byte-for-byte copies of the live devices. **Never edit them here:** fix on the live device first, then re-import.

### What this public repository discloses

It is meant to hold no secrets, but it does hold some of the owner's details:

- `config.json` has the owner's lab address, and the ntfy compose template and docs have the owner's tailnet address as a fallback.
- `bridge/` names local host names (`*.empire`, `deathstar.core`, `gatekeeper`, `stormtrooper`), the user (`r2-d2`), the printer model, the default speaker's room and the owner's first name.
- `gatekeeper/` names its user (`gate-keeper`), the Bridge address and the LAN range its API accepts. The docs name `unlock.empire` and `gatekeeper.gate`.
- The Fing derivative's definition and docs say the owner's Fing agent still carries an end-of-life OpenSSL.
- The diagram also shows the router's host name, device names and operating systems, that the internet connection is behind carrier-grade NAT, the weekly backup, and the date the gatekeeper unlock was proven.

Do not add your own addresses: keep them in `.env` or on the device.

## Pinned images

These versions are written once, in [`lib/stack_versions.sh`](deathstar-pi-hole-setup/lib/stack_versions.sh), which also pins PADD exactly and sets the [Ansible floor](docs/pi/README.md#ansible-version) (15.1.0: a newer version is kept, not downgraded). After a bump, run `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table` and paste the output between the markers; `./integrity-check.sh` fails if they disagree.

<!-- stack-versions:begin -->

| Compose service | Pinned image |
|---|---|
| `pihole` | `pihole/pihole:2026.12.0` |
| `pihole-exporter` | `ekofr/pihole-exporter:v1.4.0` |
| `prometheus` | `prom/prometheus:v3.17.0` |
| `grafana` | `grafana/grafana:13.4.1` |
| `ping` | `prom/blackbox-exporter:v0.30.0` |
| `nodeexp` | `prom/node-exporter:v1.13.1` |
| `alertmanager` | `prom/alertmanager:v0.35.1` |
| `ntfy` | `binwiederhier/ntfy:v2.41.0` |
| `unbound` | `klutchell/unbound:1.26.3` |
| `suricata` | `jasonish/suricata:8.0.9` |
| `speedtest` | `miguelndecarvalho/speedtest-exporter:latest@sha256:f1064d49124c7fc45faabb87c6c876a2fd04e92b3dc14d4b871301217ba30fed` |
| `ntopng` | `ntopng-arm64:7.1` |

<!-- stack-versions:end -->

`ntopng` is built on the Pi. Docker Engine, Tailscale, the Fing agent and the optional Shelly, Starlink and AirGradient pieces are not pinned here.

The table is what `setup.sh` installs. The production Pi runs its own [local builds](docs/pi/README.md#known-local-builds) of the speedtest exporter and `nmap`, which `update.sh` never pulls or replaces. The cleanups of `update.sh` and `remove.sh` keep them and the patched Fing agent; only removing Docker completely deletes them.

## Point your router at the Pi

Do this once `./status.sh` shows Pi-hole answering. Menus differ between routers, and no script touches yours.

1. Note the current DNS settings. They are your way back.
2. Set the router's internet (WAN) DNS **and** the DHCP DNS to your Pi's address, as both primary and secondary. A public secondary lets queries skip Pi-hole.
3. Reconnect devices or renew their DHCP leases.
4. Check from a device that `nslookup google.com` answers and `nslookup doubleclick.net` returns `0.0.0.0` (if it is on your blocklists), and that Pi-hole's Query Log (`http://<your-pi-ip>/admin`) shows the queries.

If ads get through, look for a manual DNS setting, DNS over HTTPS or "Private DNS", or an IPv6 DNS server handed out by the router.

**If the internet stops working:** unlock the Pi if it is encrypted and has rebooted. Then run `docker ps` and `docker restart pihole` on it. If Unbound is the problem, `~/internet-monitoring/unbound/ROLLBACK.txt` shows how to use public resolvers meanwhile. Otherwise put the router's old DNS settings back.

`setup.sh` does not switch Pi-hole's upstream to Unbound for you: see [Unbound](docs/pi/README.md#unbound).

## Documentation

| Document | Covers |
|---|---|
| [docs/pi/README.md](docs/pi/README.md) | Operating the Pi and the gatekeeper appliance: scripts, services, ports, hardening, encryption, Bridge and its Command tab, watchdog, known gaps, troubleshooting |
| [docs/host/README.md](docs/host/README.md) | Working from your computer: connect, deploy, drift and integrity checks, config files, tests |
| [bridge/README.md](bridge/README.md) | Rules for the Bridge source |
| [gatekeeper/README.md](gatekeeper/README.md) | Rules for the appliance source |
| [docs/README.md](docs/README.md) | Index |

Contributions: add a test for new behaviour, run `./integrity-check.sh` before committing, and say how you tested. Where a document and a script disagree, the script is right.

## License and acknowledgments

MIT License, see [LICENSE](LICENSE).

Thanks to Jeff Geerling ([internet-pi](https://github.com/geerlingguy/internet-pi)), the Pi-hole team, the [Rich](https://github.com/Textualize/rich) library, the Raspberry Pi Foundation and the open source community.

**May the force be with your network security!**
