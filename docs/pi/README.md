# Raspberry Pi and Gatekeeper Operations

How to operate the Death Star Pi (scripts, services, security stack) and the gatekeeper appliance. The host-side scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh`, `integrity-check.sh`) and the tests are in [../host/README.md](../host/README.md).

![Home lab overview: router, LAN clients, admin devices and Tailscale tailnet around the Death Star Pi (deathstar.core: Pi-hole and Unbound, Docker monitoring stack, the Bridge, local AI and Tor, LUKS2-encrypted root) and the gatekeeper appliance (unlock page and status/control API) that unlocks it over pinned SSH, with the repository change process below.](../images/home-lab-diagram.png)

**Target:** Debian 13 (trixie), aarch64, Raspberry Pi 5. Other boards and releases are untested; they skip the Pi 5 steps.

**Tested status** (more in the [main README](../../README.md#tested-status)):

- The scripts run in production on a Pi 5 (16 GB, 1 TB NVMe). The last recorded audit there (2026-12-30) reported 91 passed, 12 warnings, 0 failed.
- **Image findings remain (2026-12-30 rescan):** 1 critical and 178 high fixable CVEs, 0 known exploited, mostly Grafana, with no newer image tag. That is upstream lag, not an all-clear. Firefox 162.0.2 is not yet in the Pi's apt (candidate 162.0), so it is not installed.
- **Merged is not deployed.** Code goes to the Pi only after the stormtrooper replica passes a full-script test. The [local-build handling](#known-local-builds) passed that test and is on the Pi, but `update.sh` has not been re-run there since. `remove.sh`'s matching cleanup rule was made on the Pi on 2026-12-30 and imported from it; as of that day it had run only against a fake `docker`.
- `setup.sh` from blank media has not been rehearsed end to end.
- The encrypted root has booted and been unlocked for real, and `update.sh` passed the [unlock guard](#encrypted-root-and-remote-unlock) on the Pi on 2026-12-29. The guard's boot-file restore has only run against fakes.
- `bridge/` and `gatekeeper/` were imported byte for byte from the live devices, where they were built and run. Nothing was deployed from this repository, and tests use stand-ins.
- The gatekeeper's **UPDATE GATEKEEPER** was run live on 2026-12-30 (nothing to upgrade, no reboot needed; EEPROM [checked only](#the-status-api)). Its "CLEAN EVERYTHING" has **not** been run live.
- **The unlock page is proven once:** on 2026-12-29 it unlocked the core after a deliberate restart ([details](#tested-status-and-known-gaps)). Keep SSH to the initramfs working as the fallback.

## Script Overview

| Script | Purpose | Changes the Pi? | Resumable |
|--------|---------|-----------------|-----------|
| [`setup.sh`](#setupsh) | Install Pi-hole, monitoring, security stack, hardening | Yes | Yes |
| [`status.sh`](#statussh) | Health check | Only upgrades Rich (see below) | n/a |
| [`pi-audit.sh`](#pi-auditsh) | Read-only audit | No | n/a |
| [`update.sh`](#updatesh) | Update everything; move an older install forward | Yes | No |
| [`remove.sh`](#removesh) | Plan-based removal | Yes | No |

The Pi scripts live in `~/Repo/deathstar-pi-hole-setup/`. Order of use:

1. On your computer: `./push_to_pi.sh`, then `./connect_to_pi.sh`.
2. On the Pi: `./setup.sh`. If it reboots, run it again; it resumes.
3. Then `./status.sh` to check and `./update.sh` to update. `./push_to_pi.sh --check-drift` (on your computer) shows whether the Pi's scripts still match the repo.

`setup.sh`, `update.sh`, `status.sh` and `remove.sh` refuse to run as root; they use `sudo` where needed. `pi-audit.sh` accepts root. `setup.sh`, `update.sh` and `remove.sh` also refuse to run on the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper). On an encrypted root, see [Encrypted Root and Remote Unlock](#encrypted-root-and-remote-unlock).

---

## setup.sh

Turns a fresh Pi into the full setup: Docker, Ansible, Pi-hole, Grafana and Prometheus, optional Shelly, AirGradient and Starlink exporters, the [security stack](#security-stack), PADD, [hardening](#system-hardening) and optional [Tailscale](#tailscale). Pi-hole and monitoring come from [geerlingguy/internet-pi](https://github.com/geerlingguy/internet-pi), cloned to `~/Repo/internet-pi`.

```bash
./setup.sh              # install, or resume from the last completed state
./setup.sh --status     # saved state, whether a configuration exists, log paths
./setup.sh --debug      # show debug messages (same as DEBUG=true)
./setup.sh --reset      # delete saved state and answers; removes nothing else
./setup.sh --help
```

One option per run; unknown arguments are reported and ignored.

| Variable | Effect |
|----------|--------|
| `DEBUG=true` or `VERBOSE=true` | Show debug messages on screen (the debug log file is `enable_debug` in `lib/config.json`) |
| `DRY_RUN=1` | Previews only the steps that check it: Docker log defaults, Pi 5 tuning, RPi Connect, stack hardening, security stack, Tailscale, hardening, autologin offer, mandatory reboots, `--reset`. **Not a full dry run:** packages, Docker, Ansible, hostname, playbook, containers, PADD and cleanup really run, answers and the Pi-hole password are saved, and a playbook error still reboots. The preview records no state |
| `DS_ENABLE_RPI_CONNECT=yes` or `no` | Opts in to [Raspberry Pi Connect](#raspberry-pi-connect); `no` skips the question |
| `DS_REMOVE_AUTOLOGIN=yes` or `no` | Pre-answers the [console autologin](#console-autologin) offer |

### Steps and States

The last completed state is on the first line of `~/.deathstar_setup_state` (plus a few `KEY=value` facts for later steps and `remove.sh`). A step at or before it is skipped; after an error, reboot or Ctrl+C, run `./setup.sh` again. The order never changes.

| # | State | What it does |
|---|-------|--------------|
| 1 | `SYSTEM_UPDATE` | `apt update` and `apt upgrade -y` (under the [unlock guard](#encrypted-root-and-remote-unlock) on an encrypted root) |
| 2 | `CORE_PACKAGES` | `git curl wget dnsutils python3-pip net-tools vim unzip htop` (`iotop` on a Pi 5) |
| 3 | `FASTFETCH_INSTALL` | Fastfetch |
| 4-5 | `DOCKER_INSTALL`, `DOCKER_VERIFY` | get.docker.com; adds you to `docker`. A failed verification only warns. Then, on **every** run, the [Docker log defaults](#docker-log-defaults) |
| 6-7 | `ANSIBLE_INSTALL`, `ANSIBLE_VERIFY` | Ansible in `~/.local/venv-ansible`, at the [version floor](#ansible-version) or newer |
| 8 | `PI5_OPTIMIZATIONS` | Memory cgroups, `gpu_mem=16`, console boot target; boot files backed up first |
| 9 | `RPI_CONNECT_CONSOLE` | [Off unless you opt in](#raspberry-pi-connect) |
| 10 | `HOSTNAME_CHANGE` | Hostname from `lib/config.json` (`deathstar-core`) and `/etc/hosts` |
| 11 | `REBOOT_REQUIRED` | Reboots (after checking the boot files on an encrypted root, and a 10 s wait) when Docker group, cgroups or hostname need it |
| 12-13 | `INTERNET_PI_CLONE`, `ANSIBLE_COLLECTIONS` | Clone and collections |
| 14 | `CONFIG_GENERATION` | Asks: Pi-hole and its password, monitoring (includes the security services) and the Grafana password, Shelly, AirGradient, Starlink, confirm. A blank password gets a random one, shown once at the prompt. Answers without passwords go to `~/.deathstar_config` (600), which is reused |
| 15 | `ANSIBLE_PLAYBOOK` | Runs internet-pi's playbook. **Skipped** when a hand-built compose file defines a security service ([playbook guard](#the-playbook-guard)). An existing Pi-hole compose file is not rewritten (`pihole_enable: false`), even after `--reset`. A playbook error reboots after 5 s without marking it done |
| 16 | `CONTAINER_DEPLOYMENT` | Normally nothing: the playbook already started the stacks |
| 17 | `STACK_HARDENING` | Passwords into `.env` files, contained ports, pinned images and log limits ([libraries](#libraries)). Failure stops setup |
| 18 | `SECURITY_STACK` | Kept for old state files; no longer written |
| 19 | `PADD_INSTALL` | Pinned PADD (SHA-256 checked) in the Pi-hole container, `padd` and `padd-simple` aliases |
| 20 | `VERIFICATION` | Docker, containers, web UIs, disk space (warns under 1 GB), Rich. Recorded only if nothing failed |
| 21 | `HARDENING` | [System hardening](#system-hardening). If the firewall is not active or a kept rule cannot be restored, setup stops with exit 1. Then, on **every** run, the autologin offer |
| 22 | `TAILSCALE_SETUP` | Optional [Tailscale](#tailscale) |
| 23 | `CLEANUP` | Before it, on **every** run, the security stack is converged (after Tailscale, so ntfy gets its tailnet address). Cleanup removes `get-docker.sh`, runs `apt autoremove` (not on an encrypted root) and `apt autoclean`, rotates the log |
| 24 | `COMPLETE` | Prints URLs (never the Pi-hole password) and offers a reboot |

**The state file is not what keeps the security services alive.** The security step only adds what is missing and never removes a running service, so deleting the state or `--reset` cannot wipe them. A reset asks the questions again and reruns the playbook (unless guarded).

### Files

| What | Where |
|------|-------|
| State, answers (no passwords) | `~/.deathstar_setup_state`, `~/.deathstar_config` (600) |
| Backups | `~/.deathstar-backups/` (UFW rules, crontab, `ufw-pending.txt`); `/etc` files next to the original as `.bak.<timestamp>` (`sshd_config.backup.<timestamp>`), compose files the same, boot files as `.backup.<timestamp>` |
| Stacks | `~/pi-hole/`, `~/internet-monitoring/`; optional `~/shelly-plug-prometheus/`, `~/starlink-exporter/` |
| internet-pi, Ansible | `~/Repo/internet-pi`, `~/.local/venv-ansible` |
| Logs | `lib/deathstar-pi*.log` |

Exit codes: `0` success, help, status, reset or a declined prompt; `1` run as root or on the gatekeeper, a missing library (push again) or `lib/config.json`/`jq` (even for `--help`), a failed step, a firewall problem or the unlock guard; otherwise the failing command's code.

---

## status.sh

```bash
./status.sh          # every check
./status.sh --help   # the only other option; anything else exits 1
```

Checks tools, system configuration, containers, health, network services, passwords and Tailscale, the security stack and recent log errors, then prints URLs, recommendations and a verdict: `FULLY OPERATIONAL` (only with every required component and no issue), `OPERATIONAL WITH WARNINGS (N issues)` or `CRITICAL ISSUES DETECTED`. It changes no service or configuration, and prints `FIX:` commands for many problems.

- It is **not** purely read-only: it runs `lib/rich_installer.sh`, which installs Python/pip with `apt` if missing (never on an encrypted root) and upgrades Rich with `pip3 install --break-system-packages`.
- The security section is `pi-audit.sh --security` (3 minute limit; the repo's copy, never `~/pi-audit.sh`). Run `./pi-audit.sh` for vitals, containers, Pi-hole, monitoring, Tailscale and updates.
- **The exit status says nothing about health.** `0` means the checks ran (or `--help`); `1` means root, a bad option or no `jq`/`lib/config.json`. Script on `pi-audit.sh` instead.

---

## pi-audit.sh

A read-only audit: no restarts, no configuration, firewall or file changes (only a temporary private unpack of the initramfs on an encrypted root). Safe for cron.

```bash
./pi-audit.sh              # all checks
./pi-audit.sh --security   # security services, Fing, Bridge, optional parts, hardening, disk encryption
./pi-audit.sh --no-color
./pi-audit.sh --help
```

Lines are `[PASS]`, `[WARN]`, `[FAIL]` or `[INFO]`; `[FIX]` gives the command for the line above. Every `[FAIL]` and nearly every `[WARN]` has one; the exceptions (Alertmanager alerts unreadable; Fing API reports no devices or answers oddly; Bridge answers but no Python process is found) say everything in the line. Exit: `0` pass, `1` warnings, `2` failures, `64` bad usage.

It needs `bash`, `curl` and Docker, and uses `dig`, `ss`, `openssl`, `python3`, `systemctl`, `crontab` and `sudo` when present. Root-only data (UFW, sudoers, NVMe SMART, throttling) is read as root or with `sudo -n`, which never prompts; otherwise the check is a note. As root it looks for the Bridge and Fing key under `/root` unless `DS_AUDIT_BRIDGE_DIR` is set. Run it as the Bridge's user (not from root's cron) for the crontab checks.

**A standalone copy is two files:** `pi-audit.sh` and `lib/boot_unlock.sh` in a `lib/` folder beside it. Without the library, disk encryption is not checked (a warning if `/etc/crypttab` has entries), and a full run on an encrypted root warns that the unlock node is offline.

### What It Checks

**Security stack** (also in `--security`):

| Section | Checks |
|---------|--------|
| Unbound | Config passes `unbound-checkconf`; effective `tcp-idle-timeout` at least 1 s and `incoming-num-tcp` at least 100; names resolve with DNSSEC validation (inside the container); no non-loopback published port; recent warnings; Pi-hole uses it as upstream; old mvance image or audit shim reported |
| Suricata | Rules loaded and at most 7 days old; `eve.json`, `fast.log`, `suricata.log`, `stats.log` each at most 1024 MiB; `eve.json` readable; alerts from the last 24 h of the current log (high severity warns) |
| ntopng | Answers on `127.0.0.1:3000`, localhost only |
| Alertmanager | Healthy on `127.0.0.1:9093`, active alerts, Prometheus sends to it |
| ntfy | Healthy at its published address; warns if on all interfaces or none |
| Fing agent | Container state (missing fails only if the API key file exists), API on 49090, key file permissions, device counts |
| Death Star Bridge | HTTPS 8443 answers; one process, started by full path; certificate expiry (warns under 30 days, fails expired); HTTP 8080 answers locally, 403 for the UI on the LAN, 200 or 404 for the announcement; login redirect; passkey enrolled, enrollment closed, store readable; CA key mode 600; Cleanup, Gatekeeper and [Command](#command-tab) tab files complete (`/api/command` itself is not requested); a UFW allow/limit rule opens TCP 8443 |
| [Orphan watchdog](#orphan-busy-loop-watchdog) | Present beside the Command tab; crontab line; state at most 15 minutes old and no busy-loop candidates. Missing, unreadable or future state is **unknown** |
| Unlock allowlist | Only where `~/unlock` is (run on the appliance; `DS_AUDIT_UNLOCK_DIR`): `enrolled.db` mode 600, version and schema, device counts. Never addresses or labels |

**Optional parts** (also in `--security`). Absent ones are one `[INFO]` line and count for nothing:

| Section | Checks |
|---------|--------|
| [Local AI](#local-ai) | `ollama.service` active and enabled; listening elsewhere than localhost is a **failure**; model `qwen3:4b-instruct-2507-q4_K_M` present; Reactor/Eye tabs match their modules; Eye model files; `eye_cleanup.py` crontab line |
| Tor | Running; 9050 on localhost and tailnet only (anything else **fails**); no relay or exit settings in `torrc` or its `%include`s (a relay **fails**) |
| netscan | Nightly scan in crontab; newest `scans/scan-*.xml` at most 2 days old |
| [Image CVE scan](#image-cve-monitoring) | Daily and weekly cron jobs; scan at most 48 h old with an updated database. Warns for: fixable critical/high or KEV CVEs; failed scans; drift, re-pushed tags, unchecked upstream, local builds, old images, an outdated browser; an image changed since its scan; a manifest entry with no scan row; a scan row a newer manifest no longer lists; a marked (failed) or unreadable report. Unproven is **unknown, never all-clear** |

**System hardening** (also in `--security`; `status.sh` shows them):

| Check | Result |
|-------|--------|
| Journal | Warns if volatile, or effective `SystemMaxUse` under 500M or retention under 30 days |
| Console autologin | **Fails** if present (louder with a `NOPASSWD` rule). `NOPASSWD` alone is a note |
| Raspberry Pi Connect | Warns if running or enabled, for any user |
| UFW port 3000, SSH X11, ModemManager | Warns on a leftover allow rule, X11 forwarding on, or ModemManager active. Other SSH settings are not audited |

**Disk encryption** (also in `--security`; one note on an unencrypted machine). Values are compared with the machine itself; nothing machine-specific is in the repo. It needs `sudo -n` or `sudo ./pi-audit.sh`.

| Check | Fails (or warns) when |
|-------|-----------------------|
| Root and crypttab | `/` is not on the crypttab mapping; no entry, wrong source or no `initramfs` option |
| LUKS header | Not LUKS2, not `aes-xts-plain64`, not Argon2id, or fewer than two keyslots (no recovery) |
| Initramfs hooks | `hooks/tailscale` or `hooks/pi-encryption-modules` missing or not executable |
| Boot settings | `config.txt` has `include`, `os_prefix`, `ramfsfile`, `boot_ramdisk=1`, two initramfs files or undecidable filtered kernel/initramfs/cmdline settings, or an `autoboot.txt` chooses partitions |
| Boot image | The loaded initramfs lacks Dropbear, Tailscale daemon or state, `cryptsetup`, an authorized key, the crypttab entry or the kernel's modules, or is unreadable. Warns if its crypttab source cannot be compared or the boot kernel is not a copy of an installed one |
| Command line | `root=` in `cmdline.txt` does not name the encrypted root |
| EEPROM | Warns unless `BOOT_ORDER` is `0xf146` (Pi 5) |
| `pi-backup` user | If present: unlocked password, a key without forced `command=`, or a `from=` allowing every address. No key warns |

**Rest of the Pi** (full run only):

| Section | Checks |
|---------|--------|
| Vitals | Temperature; throttling now or since boot; NVMe SMART (critical fails; wear or missing values warn); EEPROM update (note only; you apply it: `sudo rpi-eeprom-update -a`); disk, memory, load |
| Containers | Stopped, restarting, unhealthy, or restarted more than 5 times |
| Pi-hole | Answers on `127.0.0.1:53`; gravity at most 10 days old; FTL "Connection prematurely closed" today (warn above 100, fail above 3000); blocking shown as information only (your switch) |
| Monitoring | Prometheus ready; a down target **fails**; unscraped targets are a note (a warning if none has been scraped 10 minutes after start); Grafana on 3030; node exporter on 9100 |
| Tailscale | Connected; offered as exit node (else fail); unexpected offline devices |
| OS updates | Reboot pending; updates waiting (note); a failed `apt list --upgradable` warns as **unknown** |

### Notes

- A fresh install warns that Pi-hole does not use Unbound yet; see [Switching Pi-hole to Unbound](#switching-pi-hole-to-unbound).
- **Two audit copies exist.** The live Pi also runs its own `~/pi-audit.sh` from cron. Nothing syncs them: `push_to_pi.sh` never touches it and `status.sh` never calls it. Copy it over by hand after a change (they matched on 2026-12-29), or their results can differ.
- **Expected-offline devices:** `TAILNET_EXPECTED_OFFLINE` in the script (default `stormtrooper`), or `DS_AUDIT_TAILNET_IGNORE=name,name` for one run (empty shows all). Offline `tag:initramfs` is expected on an encrypted root.
- **The exit-node failure is the live Pi's expectation.** If you declined it at setup, run the printed `sudo tailscale set --advertise-exit-node` and approve it, or ignore that line.
- Thresholds are variables at the top of the script (`FTL_CLOSED_WARN`, `FTL_CLOSED_FAIL`, `RESTART_WARN`, `GRAVITY_MAX_DAYS`, `SURICATA_RULES_MAX_DAYS`, `NETSCAN_MAX_AGE_DAYS`, `IMAGE_SCAN_MAX_AGE_HOURS`, `PROM_FIRST_SCRAPE_GRACE`, `CERT_WARN_DAYS`). `DS_AUDIT_*` overrides paths and ports, mainly for tests.
- **Secrets:** the Fing key is sent on stdin, never printed. The Bridge's CA key is only checked for its mode; its tokens, sessions and `local_config.json` are never read. No key, fingerprint or UUID from the encryption checks is printed. The audit never calls the gatekeeper, Cleanup or the Command tab.

---

## update.sh

Updates the OS, Pi-hole, the monitoring and security stack, the Fing agent image, gravity and PADD, and brings an older install forward to the [pinned images](#pinned-images-and-the-migration) and [hardening](#system-hardening). No options. You must type `yes` at the disclaimer.

A second run is **not** a no-op: the migration finds nothing, but the full OS upgrade, image pulls, gravity, Fing pull, PADD and Rich refresh run every time. ntopng is rebuilt only when its inputs change.

```bash
./update.sh
```

**Before the menu:** on an encrypted root the [unlock guard](#encrypted-root-and-remote-unlock) checks and saves the boot files first. Then `apt update` and `full-upgrade -y` (failure only warns), Fastfetch, the [Ansible venv](#ansible-version), Tailscale and its UFW rules, Docker (without Docker only non-Docker updates run; an unusable Docker exits 1), and stack detection.

```text
1. Docker Compose method (faster, component-by-component)   <- recommended
2. Ansible Playbook method (complete refresh)
3. Cancel
```

Both methods first apply the hardening that asks nothing: journal, X11 off, ModemManager off, diagnostic tools, stale port 3000 rule, Docker log defaults, Suricata and [image-scan and Versions-refresh](#image-cve-monitoring) cron jobs. It never changes how you log in and never turns Raspberry Pi Connect on or off.

**Option 1, Docker Compose:**

1. Pi 5 tuning is verified, stack hardening and the migration re-applied.
2. Pi-hole is pulled and restarted; gravity (`pihole -g`) once DNS answers.
3. The [monitoring stack](#how-the-monitoring-stack-is-updated).
4. Optional Shelly, Starlink and AirGradient folders: `pull`, `up -d --no-deps`, check. **Not pinned**; a failure only warns.
5. Unused images removed, but never the replaced Unbound image, any `mvance/unbound-rpi` image, any `rollback` tag or a [known local build](#known-local-builds).
6. The Fing image is pulled after the cleanup (so it survives). The container is never touched; you are told to recreate it, or for the [local patched derivative](#fing-agent) to rebuild it when the base moved.
7. PADD reinstalled (pinned, SHA-256 checked).

**Option 2, Ansible playbook:** only for internet-pi's own layout; **refused** for hand-built security services ([playbook guard](#the-playbook-guard)). It runs `git pull` in internet-pi, moves an old Unbound declared in the override first, sets the override aside, runs the playbook (failure restores it and exits 1), then re-applies hardening and migration. Gravity, monitoring and Fing follow as in option 1; no Docker cleanup.

It ends with `Update Complete!` or `finished, but N item(s) need your attention:` and a list. **Read the list: the exit status is still `0`.** A failed Pi-hole or optional-stack pull, or Pi-hole not answering DNS, is only printed where it happens. A Pi 5 may offer a reboot.

Exit codes: `0` finished, cancelled or declined; `1` root, gatekeeper, no `jq`/`lib/config.json`, missing library, unusable Docker, no stacks, playbook failure or unlock guard. Without Docker: `2` EEPROM update available, else `1` if a check fails.

### Ansible version

`DS_ANSIBLE_VERSION` in `lib/stack_versions.sh` (15.1.0) is a **floor**, not a pin (PADD is pinned exactly). `setup.sh` (when it runs steps 6-7) and `update.sh` treat `~/.local/venv-ansible` like this:

| Ansible in the venv | `setup.sh` | `update.sh` |
|---|---|---|
| No venv | Installs the floor | Installs nothing |
| Older | Installs the floor | Installs the floor |
| The floor | Keeps it | Keeps it |
| Newer | Keeps it and warns | Keeps it and lists it for attention |
| Not plain dotted numbers, such as `15.2.0rc1` | Stops with exit 1; venv untouched, `/usr/local/bin` links already removed | Leaves it and lists it for attention |

A broken venv (usual after an OS upgrade) is rebuilt at the floor, or at the installed version if that is newer; one whose version is in another form is treated as in the last row. **If rebuilding a newer venv fails** (for example, no network), its version is forgotten and the next run installs the floor. Before running either script again, run `~/.local/venv-ansible/bin/pip install "ansible==<that version>"`.

### How the Monitoring Stack Is Updated

One failing service never skips the others.

1. Missing security config files are installed; existing ones kept.
2. An old Unbound is moved first ([checked move](#the-unbound-move)), and only then is the override written.
3. **ntopng is built, never pulled**, and only when its files, `build:` definition or base image changed ([details](#ntopng)).
4. Every other service is pulled on its own; a failure keeps the current image. Held services and [known local builds](#known-local-builds) are not pulled.
5. Unbound's edited settings are validated first; invalid or uncheckable means **no restart**. A valid edit recreates it.
6. Start with `up -d --no-build`. ntopng, known local builds, held services and services with `build:` start under `--pull never --no-deps` (a missing image fails instead of downloading).
7. Prometheus is connected to Alertmanager if needed.

---

## remove.sh

Two runs, so nothing goes by accident:

```bash
./remove.sh                              # 1st run: accept terms; writes the plan, removes nothing
nano ~/deathstar_removal_config.json     # set "enabled": true for what to remove
./remove.sh                              # 2nd run: shows the plan, then type EXECUTE REMOVAL PLAN
```

No options. Anything but the exact phrase cancels. The plan is deleted afterwards; a broken JSON plan exits 1 (delete it). On an encrypted root the second run is under the unlock guard. `REMOVE_ALL=true` in the script enables **every** item, including removing Docker (every image, local builds too) and rebooting, and runs **without** the confirmation. Leave it `false`.

### The Removal Plan

| Category | Item | Removes |
|----------|------|---------|
| `services` | `pi_hole` | Pi-hole, its volumes and `~/pi-hole`. **Change your router's DNS first** |
| `services` | `internet_monitoring` | **The whole stack including all five security services**, volumes, `~/internet-monitoring` (your Unbound edits too) and the Suricata and image-scan cron jobs |
| `services` | `shelly_monitoring`, `starlink_monitoring`, `airgradient_monitoring` | Each optional stack |
| `infrastructure` | `internet_pi_repo` | `~/Repo/internet-pi` |
| `infrastructure` | `docker` > `cleanup_resources` | Unused Docker resources and build cache (so the next rebuild of a local build starts cold). Keeps the Fing agent, rollback images and declared [local builds](#known-local-builds); other unused images go. With the Fing agent stopped, stopped containers and networks stay |
| `infrastructure` | `docker` > `remove_completely` | **Danger:** Docker, every container (Fing included), every image (rollback and local-build copies too), volumes, `/etc/docker`. Not included by enabling the whole category |
| `infrastructure` | `ansible` | Ansible venv, `/usr/local/bin` links, collections, config, system packages |
| `system_modifications` | `hostname` | Original name (`raspberrypi`) |
| `system_modifications` | `rpi_connect` | Restores what was there, only if setup swapped it (with no record, removes `rpi-connect-lite`) |
| `system_modifications` | `pi5_optimizations` | Boot files and boot target; also removes the `padd` alias |
| `system_modifications` | `padd` | PADD and `padd` alias (a stopped Pi-hole reports it as not removed) |
| `system_modifications` | `docker_group` | Your user from `docker` |
| `system_packages` | | `vim htop iotop unzip net-tools dnsutils` (keeps git, curl, wget, python3-pip) |
| `cleanup_files` | | State and temp files, internet-pi's `config.yml`, empty `~/Repo`; compose/`.env` only of removed stacks |
| `system_reboot` | | Reboots after 5 s |

**Parents and children:** `containers`, `configuration` and `data` sub-items are never read. The `docker` parent alone does nothing; `docker` plus a child is needed, and a child without its parent is skipped. Enable `rpi_connect` together with another `system_modifications` item or the category. The confirmation names no-op selections.

If Pi-hole uses Unbound and you remove monitoring, DNS stops. The script prints (never runs) the fix: `docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'`.

**Boot files:** `remove.sh` restores the oldest unused `.backup.<timestamp>` copy (from before setup), deletes it and lists used copies in `<file>.restored-backups`, so tuning never comes back. With none left it removes only `gpu_mem=16` and the cgroup parameters (never from an already restored file). An unreadable list restores nothing and the run exits 1. **On an encrypted root no old copy is restored** (they predate encryption); only setup's settings are removed, after a `.pre-remove` copy.

### What `remove.sh` Leaves Behind

- **Disk encryption:** LUKS, `/etc/crypttab`, hooks, Dropbear config, `pi-backup` user, EEPROM boot order. No `apt autoremove` on such a Pi.
- **The Bridge** (files, cron lines including the Versions cache refresh, firewall rule), the **Fing agent** and `pi-audit.sh`.
- **Rollback images and declared [local builds](#known-local-builds)**, even with Docker cleanup. Only `remove_completely` (or `REMOVE_ALL=true`) deletes them.
- `~/image-scan/` and its reports.
- **Local AI, Tor, netscan.** Removing `dnsutils`, the `docker` group or monitoring can still take away what they or the Bridge use.
- **Hardening** and UFW rules (undo: [System Hardening](#system-hardening)), `~/.deathstar-backups/`, unused boot copies.
- Tailscale, and Raspberry Pi Connect unless setup installed it.

The two Suricata and two image-scan cron jobs are the exception: only the marked lines setup added are removed, after saving your crontab.

**Exit status is `0` only when everything selected was removed or restored** (or there was nothing to do). Anything left (containers, volumes, packages, boot files, cron jobs, a check Docker could not answer and so on) is listed, the run says **INCOMPLETE** and exits `1`; the rest of the plan still runs. Fix it, run again and reselect (the state file is kept while anything is left). `1` also means root, gatekeeper, missing library or config, or the unlock guard.

---

## Security Stack

| Service | Container | Image | Reachable on | Role |
|---------|-----------|-------|--------------|------|
| Unbound | `internet-monitoring-unbound-1` | `klutchell/unbound` | 5335 on Docker network `internet-monitoring-back-tier`; **no host port** | Recursive DNSSEC resolver for Pi-hole |
| Suricata | `internet-monitoring-suricata-1` | `jasonish/suricata` | Host network | Intrusion **detection** only; blocks nothing |
| ntopng | `internet-monitoring-ntopng-1` | `ntopng-arm64` (local) | `127.0.0.1:3000` | Traffic view |
| Alertmanager | `internet-monitoring-alertmanager-1` | `prom/alertmanager` | `127.0.0.1:9093` | Alerts to ntfy |
| ntfy | `internet-monitoring-ntfy-1` | `binwiederhier/ntfy` | Tailnet address:8085, **no login** | Push, topic `deathstar-alerts` |

A full install runs 10 containers in `internet-monitoring` and 2 in the Pi-hole project; the Fing agent is separate. Logs are capped at 3 × 10 MB per container. Check: `cd ~/internet-monitoring && docker compose config --quiet`.

**How they are added:** internet-pi rewrites `~/internet-monitoring/docker-compose.yml` on each playbook run, so services it lacks go in a generated `docker-compose.override.yml` (first line `# Generated by deathstar-pi-hole-setup ...`). A file without that marker is never touched, and a service the base file defines is never added or replaced (only [migrated](#what-the-migration-changes)). The override is paused during playbook runs.

Config files are copied from `stack/internet-monitoring/` to `~/internet-monitoring/` **only when missing** and only for override services: `unbound/custom.conf.d/deathstar.conf`, `unbound/ROLLBACK.txt`, `alertmanager/alertmanager.yml`, `ntfy/server.yml`, `ntopng/Dockerfile`, `ntopng/entrypoint.sh` and `suricata/rotate-suricata-logs.sh`. `~/internet-monitoring/.env` holds `DS_CAPTURE_IFACE` (default-route interface, for Suricata and ntopng) and `NTFY_BIND_ADDRESS`; setup writes each only when unset.

### Unbound

The image is distroless (**no shell**): every `docker exec` names the binary, and the healthcheck is `CMD`, never `CMD-SHELL`. Our settings are `unbound/custom.conf.d/deathstar.conf`, mounted at `/etc/unbound/custom.conf.d`; the image supplies root hints and the trust anchor (there is no `root-hints` line). It answers any source, safe only because no port is published. For a loopback port for `dig`, add `127.0.0.1:5335:5335` (tcp and udp) to your own compose file.

Pi-hole is not switched to it for you: see [Switching Pi-hole to Unbound](#switching-pi-hole-to-unbound). Ask it from inside, and put `-p 5335` **before** the server (the other order asks port 53):

```bash
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 cloudflare.com A       # answers
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 dnssec-failed.org      # SERVFAIL: DNSSEC works
docker exec internet-monitoring-unbound-1 unbound-checkconf -o tcp-idle-timeout /etc/unbound/unbound.conf
```

Tuned values: `tcp-idle-timeout: 300000` (**milliseconds**; Unbound caps it at 120000, which is expected) and `incoming-num-tcp: 100`. Never go back to `300` (300 ms, about 900 warnings a day).

To change settings (`setup.sh` and `update.sh` validate before any restart; a pass by a host `unbound-checkconf` never counts):

```bash
cd ~/internet-monitoring
# back up beside the folder, not in it: Unbound reads every *.conf in custom.conf.d/
cp unbound/custom.conf.d/deathstar.conf unbound/deathstar.conf.bak-$(date +%Y%m%d)
# edit, then validate:
docker compose run --rm --no-deps --entrypoint unbound-checkconf unbound /etc/unbound/unbound.conf
# recreate (not just restart) and restart Pi-hole:
docker compose up -d --force-recreate --no-deps unbound && docker restart pihole
```

`unbound/ROLLBACK.txt` has rollback steps, including how to answer DNS from a public resolver meanwhile.

**Audit shim:** a hand-moved Pi may mount a file at `/opt/unbound/etc/unbound/unbound.conf`. It is no longer needed. Delete that line from `unbound`'s `volumes:` in `docker-compose.yml`, then run the recreate line above.

### Switching Pi-hole to Unbound

A fresh install runs Unbound but **does not change Pi-hole's upstream** (deliberate: Pi-hole resolves the name only at start, so a recreated Unbound could cut DNS for the house).

```bash
docker exec pihole pihole-FTL --config dns.upstreams '["unbound#5335"]'          # switch
docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'    # go back
```

After recreating Unbound, run `docker restart pihole` (the checked move does it itself).

### ntopng

- Built as `ntopng-arm64` from `~/internet-monitoring/ntopng/` with pinned trixie arm64 `.deb` files from `https://packages.ntop.org/apt/trixie_pi` (`DS_*_DEB_VERSION` in `lib/security_stack.sh`). A `.deb` in that folder or committed under `stack/internet-monitoring/ntopng/` is used first. A failed download skips the build; the running ntopng keeps running.
- `./integrity-check.sh --urls` checks the URLs. If ntop drops a version, bump those pins, or copy the packages from a working Pi (`scp <user>@<pi>:internet-monitoring/ntopng/*.deb deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/`), commit and push.
- Rebuild inputs are recorded in `~/internet-monitoring/ntopng.build-inputs` (delete to force). A non-standard `build:` definition is rebuilt every update.
- Use `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`, open `http://127.0.0.1:3000`, set the admin password at first login. It sees only traffic reaching the Pi (no port mirroring).
- Settings and password live in a Redis in the container (port 6379, `/var/lib/ntopng/dump.rdb`). Keep the port, path and `--dont-change-user`, or everything resets.
- An existing `entrypoint.sh` is never overwritten. To adopt the shipped one (waits for Redis, clean stop, unprivileged Redis):

```bash
cd ~/internet-monitoring
cp ntopng/entrypoint.sh ntopng/entrypoint.sh.bak
cp ~/Repo/deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/entrypoint.sh ntopng/entrypoint.sh
docker compose build ntopng && docker compose up -d ntopng     # to undo, restore the .bak and repeat
```

### Suricata

Detection only, never inline. State is in bind mounts `suricata/etc`, `lib` (rules) and `log`, so recreating the container keeps it. Setup loads the Emerging Threats Open rules unless a running Suricata already has them. Keep `--fail`: it makes a failed download an error and leaves the rules on disk alone; without it, `suricata-update` succeeds with only bundled or cached rules. Refresh by hand:

```bash
cd ~/internet-monitoring
docker compose exec -T suricata suricata-update --fail     # downloads and reloads
```

If it is not running: `docker compose run --rm --no-deps suricata suricata-update --fail && docker compose restart suricata`. Do not wrap it in `sh -c`: the image's entrypoint splits the script into words.

### Suricata upkeep

`setup.sh` and `update.sh` add two cron jobs when missing (each under a `# deathstar-pi-hole-setup:` comment; `<dir>` is `~/internet-monitoring` written out):

| Job | Cron line |
|-----|-----------|
| Rules, 04:00 | `0 4 * * * cd '<dir>' && docker compose exec -T suricata suricata-update --fail --quiet && docker compose exec -T suricata suricatasc -c reload-rules >/dev/null` |
| Rotation, every 6 h | `30 */6 * * * '<dir>/suricata/rotate-suricata-logs.sh' >/dev/null` |

- The script rotates the four logs, has Suricata reopen them, and only then gzips; if the reopen is not confirmed it puts the names back. It keeps 28 archives per log (`DS_SURICATA_KEEP`). Run it by hand to rotate now.
- **Your own job wins.** A rule update or rotation found in your crontab (and scripts it runs), `/etc/crontab`, `/etc/cron.*` or logrotate means nothing is added. Your rotation script only gets `stats.log` added if missing (backup first, undone if `bash -n` fails) and the executable bit. Other forms are reported. A rules job from an earlier setup is kept too: add `--fail` to it with `crontab -e`.
- Setup's old daily job is moved to every 6 hours, only if the script is the unedited current one.
- Nothing is installed if `crontab` is missing (`sudo apt install cron`) or the path contains `%`.
- Undo: `crontab -e` and delete the lines.

### Alerts: Prometheus, Alertmanager and ntfy

Prometheus sends internet-pi's alerts to Alertmanager (the `alerting:` block and scrape job are added to `prometheus.yml` only if missing, checked with `promtool`, restored if rejected). Alertmanager groups by `alertname` (first after 30 s, then every 5 min, repeat 4 h) and posts to ntfy, which keeps messages 12 hours. Subscribe at `http://<tailnet address>:8085/deathstar-alerts`.

**ntfy has no login and is published on the Pi's tailnet address only.** Anyone on your tailnet can read and publish; put nothing sensitive in it. Setup sets `NTFY_BIND_ADDRESS` to the Tailscale IPv4 address, or `127.0.0.1` with a warning (then set it and run `docker compose up -d ntfy`). The template's fallback when the variable is missing is the maintainer's own tailnet address. If Tailscale is not up when Docker starts ntfy, run the same command.

### Fing Agent

A container `FingAgent` started by hand outside Compose; local read-only API on 49090. Its API key is in `~/network-dashboard/fing_api_key` (600), never stored here. Setup keeps its UFW rules (44444 tcp/udp) but never creates them; `remove.sh` leaves it.

A stock install runs `fing/fing-agent:latest`: `update.sh` pulls a newer image and you recreate the container.

**The production Pi runs a local patched derivative** (first adopted 2026-12-26, rebuilt 2026-12-30 as `fing-agent-patched:candidate-20261230-ndt7removed`), from [`stack/internet-monitoring/fing/Dockerfile.fing-agent-patched`](../../deathstar-pi-hole-setup/stack/internet-monitoring/fing/Dockerfile.fing-agent-patched): `fing/fing-agent` v1.2.0 pinned at `sha256:5b9844651285ab58e5d2885a2ba87f2183b0abb95e2c5cdd7f30a60743d8eef3`, `apt-get upgrade`, and `ndt7-client` removed. The rebuild's SBOM-covered packages scanned 0 fixable.

- **Fing is not "fixed":** the bundled OpenSSL 1.0.2l (`libssl`/`libcrypto.so.1.0.0` in `FingAgent/lib`) is end-of-life and outside the SBOM scan.
- **Lost:** the on-demand M-Lab ndt7 internet speed test. Discovery, the API, UPnP, mDNS and cloud attach still work.
- **Told apart** by its `local.base` and `local.candidate` labels; a `fing-agent-patched` image without them reads unknown, never local.
- **Rebuild** when `fing/fing-agent:latest` moves off that digest (`update.sh` asks for as long as the running image's layers do not start with `latest`'s) or Ubuntu has security fixes: update the `FROM` digest if the base moved, then on the Pi (`apt-get upgrade` depends on the date, so the tag carries it):
  ```bash
  cd ~/Repo/deathstar-pi-hole-setup/stack/internet-monitoring/fing
  day=$(date +%Y%m%d)
  docker build --no-cache -t fing-agent-patched:candidate-$day-ndt7removed \
      --label local.candidate=fing-apt-patched-ndt7removed-$day -f Dockerfile.fing-agent-patched .
  ```
- **Recreate** `FingAgent` from the new tag with the same options: that name, host network, `NET_ADMIN`, the data volume `fing-data-volume` (back it up first; it holds the agent's identity). This repository records no full `docker run`; read the rest from the running container with `docker inspect`, whose output includes secrets.
- **Roll back** by recreating it from the previous build, `fing-agent-patched:candidate-20261226-ndt7removed`, or the unpatched `fing-agent-rollback:20261226-prepatch`; both are kept on the Pi.
- **Never** recreate it from `latest`: that drops the patches. Never commit its volume, identity or API key.

### Safe to Re-run

`setup.sh` and `update.sh` never change Pi-hole's upstream or blocking, the Bridge or the Fing container, and keep your files with **four exceptions**: (1) an mvance-era `ROLLBACK.txt` is replaced (old one kept as `ROLLBACK.txt.pre-klutchell`); (2) a hand-defined service in a [known-old shape](#what-the-migration-changes) is rewritten (backup first); (3) a Suricata rotation script without `stats.log` gets it; (4) an unedited older shipped rotation script is replaced (backup first).

---

## Pinned Images and the Migration

The twelve services of the stack are pinned once, in `lib/stack_versions.sh` (`DS_STACK_IMAGES`); the [Pinned images](../../README.md#pinned-images) table is generated from it. An update never changes a version under you. **Not pinned:** the Fing agent, the optional Shelly and Starlink exporters (whatever their folder's compose file names; internet-pi publishes `9924` and `9451` on every interface), Docker, Tailscale, the ntopng base image, Fastfetch and Rich. The speedtest exporter (abandoned upstream) is pinned by digest; a [local build](#known-local-builds) of it counts as current.

**Changing a version:**

1. Edit the line in `DS_STACK_IMAGES`.
2. For the five security services, also edit `stack/internet-monitoring/docker-compose.security.yml`.
3. From the repo root, run `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table` and paste it between the markers in the main README.
4. Optionally add the old tag to `DS_RETIRED_IMAGES` so `update.sh` moves base files off it; otherwise an explicit tag there is left alone.
5. Run `./integrity-check.sh`.

### What the Migration Changes

`lib/stack_migration.sh` (run by `setup.sh`, `update.sh` and after every playbook run) edits base compose files only where a definition matches a **known-old shape**; everything else is reported and left alone.

| Old | New |
|-----|-----|
| `:latest` or no tag, or a tag in `DS_RETIRED_IMAGES` | Pinned image |
| `mvance/unbound-rpi` | `klutchell/unbound`, by the checked move |
| `ping`/`speedtest` ports published | `expose:` only |
| `nodeexp` 9100, `pihole-exporter` 9617 published on all interfaces | `127.0.0.1` |
| `nodeexp` `privileged: true`, deprecated mount flag | Removed; current flag |
| Prometheus `--web.console.*` flags | Removed; in a scalar `command:` the service is **held** (not moved or pulled) |
| No log limits | 3 × 10 MB (`x-logging` anchor) |
| Grafana datasource `basicAuthPassword: foobar` | Removed |

Rules: volumes are never renamed or removed; Prometheus 9090, Grafana 3030 and Pi-hole 53/80/443 are never touched; unknown services are ignored; a [known local build](#known-local-builds) counts as current (never repinned or reported); Unbound is edited only inside its move (a custom or pinned one with faults is only reported; add `logging: *logging` yourself, then recreate and restart Pi-hole). Every rewrite makes `<file>.bak.<timestamp>`, runs `docker compose config -q` and restores on rejection. A current file is left byte-identical. Held services and ntopng are not downloaded by the start either.

### The Unbound Move

DNS is never debugged live:

1. With nothing stopped: install missing settings, pull the new image, check the settings with its `unbound-checkconf`. Failure changes nothing.
2. Rewrite the definition (backup, `config -q`, recheck with its mounts; restore on failure).
3. Recreate Unbound and wait up to 90 s for health.
4. Restart Pi-hole (unless it does not use Unbound).
5. Verify: resolution works, `dnssec-failed.org` SERVFAILs, Pi-hole answers.
6. **On failure of 3 to 5, roll back automatically.** If even that fails, the run says so and points at `unbound/ROLLBACK.txt`; fix it by hand before running again.

Success prints the command to go back. The replaced image is recorded in `unbound/replaced-image` and kept. Expect 30 to 50 s without upstream. While the move is blocked or rolled back (or Unbound is your own), the override never declares a new Unbound, so a reboot cannot start an unverified resolver.

### The Playbook Guard

The playbook replaces the monitoring compose file with its template, which has none of the security services; a regenerated override would use different volume names (`ntfy_cache` for `ntfy_data`: ntfy would start empty). So it is **refused** when the base file defines Unbound, Suricata, ntopng, Alertmanager or ntfy by hand, or cannot be read or understood. `update.sh` asks again (choose option 1); `setup.sh` skips the step. No option overrides it. To run the playbook anyway, copy the compose file and volumes first and restore your definitions yourself.

---

## System Hardening

`setup.sh` applies this once (the autologin offer every run); `update.sh` re-applies what needs no question (marked *U*); `DRY_RUN=1` previews. `remove.sh` leaves it all in place, so this is how to undo each piece.

| Piece | What it does | Undo |
|-------|--------------|------|
| UFW | Deny incoming; allow SSH 22, DNS 53, Pi-hole 80, Grafana (if monitoring), `tailscale0` and `41641/udp`; [keeps](#ufw-what-the-reset-keeps) Bridge, Tor and Fing rules. *U: removes a stale 3000-only rule* | Saved rules in `~/.deathstar-backups/`; dropped ones are printed with the command to add them |
| SSH | `PermitRootLogin no`, `PubkeyAuthentication yes`, `AuthorizedKeysFile .ssh/authorized_keys` (replaces whatever it said: keys kept elsewhere stop working), **not** checked with `sshd -t`. Password login is untouched | Copy `sshd_config.backup.<timestamp>` back; `sudo systemctl restart ssh` |
| SSH X11 *U* | `sshd_config.d/99-hardening.conf`: `X11Forwarding no`, checked with `sshd -t`; other lines kept | Delete or restore the file |
| fail2ban | `/etc/fail2ban/jail.local`: 3 failures in 10 min = 1 h ban. **Replaces** yours, no backup | Delete and restart |
| Sysctl | `/etc/sysctl.d/99-custom-hardening.conf`. **Replaces** that file, no backup | Delete; reboot |
| Auto updates | `unattended-upgrades`, `apt-listchanges` | `sudo dpkg-reconfigure unattended-upgrades` |
| Services off | `triggerhappy`, `bluetooth`, ModemManager *U*. avahi, CUPS, wpa_supplicant, exim4 stay | `sudo systemctl enable --now <name>` |
| Journal *U* | `journald.conf.d/99-persistent.conf`: persistent, 500M, 30 days; an old `clean.conf` moves to `.bak` | The run prints the exact undo |
| Diagnostics *U* | `nvme-cli smartmontools raspi-utils rpi-eeprom` (EEPROM reported only) | `sudo apt remove` |
| Docker logs *U* | `daemon.json` merged ([below](#docker-log-defaults)) | `daemon.json.bak.<timestamp>` |
| Suricata cron *U* | [Suricata upkeep](#suricata-upkeep) | `crontab -e` |
| Image scan cron *U* | Only where [deployed](#image-cve-monitoring) | `crontab -e` |
| [Console autologin](#console-autologin) | Offered removal | Printed command |
| [Pi Connect](#raspberry-pi-connect) | Opt-in | `rpi-connect off` |

No script disables SSH password login, applies EEPROM updates, switches Pi-hole blocking, sets up disk encryption or edits sudoers.

### UFW: What the Reset Keeps

`ufw --force reset` deletes every rule, so setup snapshots first and replays, exactly as written, rules whose ports are all in **8443, 8080** (Bridge), **9050** (Tor), **44444** (Fing). It **never creates** them. Mixed lists and ranges are not replayed; the report names the kept port they opened or blocked, with the command to restore it. Add new services to `ds_ufw_preserve_ports` in `lib/system_hardening.sh`.

The firewall is never left off or reset blind:

- If rules cannot be read, nothing is reset; setup exits 1.
- A refused rule is reported, the rest still go in, and `enable` runs last. A refused kept rule is saved in `~/.deathstar-backups/ufw-pending.txt` and retried next run; setup exits 1 until it works or you delete the line.
- If SSH or DNS cannot be allowed, the firewall stays off (to avoid locking you out), commands are printed and setup exits 1.

A port 3000 rule (ntopng is localhost only) is removed only when it opens nothing else; a list or range that opens it is reported by `update.sh` as a problem.

### Docker Log Defaults

`/etc/docker/daemon.json` gets `json-file`, `max-size 10m`, `max-file 3`. Only missing keys are added, invalid or unreadable files are left alone, and **Docker is not restarted** (applies at the next daemon start, to containers when recreated).

### Console Autologin

With passwordless sudo, a keyboard is one command from root, so setup offers to remove the tty1 autologin drop-in, only when you have a usable password and proven SSH key login (a logged key login or your confirmation). It enables linger, backs the file up as `autologin.conf.bak.<timestamp>` and takes effect at the next boot. Only Enter, `y` or `yes` agree. Without a terminal or `DS_REMOVE_AUTOLOGIN`, nothing changes. `update.sh` never changes login.

### Raspberry Pi Connect

Off by default: it is a remote-access path through Raspberry Pi's cloud. Opting in swaps `rpi-connect` for `rpi-connect-lite`; then `rpi-connect on` and `rpi-connect signin`. The step runs once; later, install by hand (`sudo apt install rpi-connect-lite`). Setup records what was there for `remove.sh`. A Connect already running is **left running** with a warning (turn it off: `rpi-connect off`). The audit checks the `rpi-connectd` process and enabled units, because `rpi-connect status` can say "not running" while connected.

## Passwordless sudo

**No script here creates or edits a sudoers rule, or asks for a password to be piped anywhere.** To add one: `sudo visudo -f /etc/sudoers.d/<name>`. To revoke: `sudo rm /etc/sudoers.d/<name>`. It makes console autologin dangerous, so the audit notes the rule and fails if both exist. Raspberry Pi OS may ship one. (The [gatekeeper's](#the-gatekeeper-appliance-gatekeeper) exact-command rules are installed by hand there.)

---

## Tailscale

`setup.sh` asks `Set up Tailscale on this Pi? (y/N)` and remembers the answer (`--reset` forgets it). If yes, it:

- installs it with `curl -fsSL https://tailscale.com/install.sh | sh` if missing;
- uses `--accept-dns=false` (the Pi is the DNS server);
- asks about Tailscale SSH (default yes), advertising the home subnet (default yes) and exit node (default no); routes enable forwarding in `/etc/sysctl.d/99-tailscale.conf`;
- runs `tailscale up` (or `set`), enables auto-update, and allows `tailscale0` and `41641/udp` in an active UFW.

Then, in the admin console: disable key expiry, approve routes and exit node, add your search domain, and for an exit node allow `autogroup:internet`. To filter tailnet devices with Pi-hole too, add the Pi as nameserver with **Override DNS servers**: those devices then need the Pi for DNS, and cannot resolve names while it is off or locked. That is your choice (the production tailnet's setting is not recorded here). No auth key is asked for or stored; `remove.sh` leaves Tailscale alone.

---

## Encrypted Root and Remote Unlock

The production Pi's root was encrypted by hand. **No script creates, re-keys, resizes or removes a LUKS container, changes a passphrase or edits initramfs hooks.** Without encryption all of this is skipped.

**Layout:** ext4 on `/dev/mapper/cryptroot`, LUKS2 (aes-xts-plain64, Argon2id, no discard) on the NVMe's second partition; the boot partition is unencrypted. `crypttab`: `cryptroot UUID=<LUKS UUID> none luks,initramfs`. Two keyslots: the unlock passphrase and a different **recovery** passphrase. The initramfs joins the tailnet as a separate tagged node (TCP 22 only) running Dropbear (settings in `/etc/dropbear/initramfs/`, owner keys only); the hooks `tailscale` and `pi-encryption-modules` in `/etc/initramfs-tools/hooks/` add Tailscale and the modules.

**Unlock:** SSH to the initramfs node and run `cryptroot-unlock`, or use the [unlock page](#the-unlock-page).

> **Warning:** there is deliberately no keyfile, Tang, Clevis or auto-unlock. After every reboot or power cut the Pi waits, and **the house has no DNS until someone unlocks it**. Keep the recovery passphrase safe and the router's original DNS settings written down.

**The guard** in `update.sh`, `setup.sh` and `remove.sh` (`lib/boot_unlock.sh`):

- Before any package step it checks hooks, boot settings, boot image and command line, and stops if anything is wrong or undeterminable.
- It saves kernel, initramfs, device trees, `config.txt`, `cmdline.txt` and `autoboot.txt` to `/var/backups/deathstar-initramfs/` (root only, newest three).
- After upgrades, before reboots, before success and on exit, changed files are rechecked. Bad ones are **restored**, the run stops and prints the rebuild command (`sudo dpkg-reconfigure linux-image-<version>`).
- A Pi without a Raspberry Pi boot partition stops before changing anything. No script installs Python or pip for Rich outside the guard.

**Not covered:** `unattended-upgrades` and manual installs can rebuild the initramfs unguarded. Run `./pi-audit.sh` afterwards and before planned reboots. The image check covers programs, keys and modules, not every boot script; device-tree overlays are not checked. If a run stops here, **do not reboot** until the audit's disk section passes.

---

## Outside This Repo: the Bridge, Local AI, Tor and netscan

These run on the live Pi. **No script here installs or configures them**; once you deploy the image scan, `setup.sh` and `update.sh` only schedule it and the Bridge's [Versions cache refresh](#versions-cache), and UFW rules for them are preserved. Absent ones are normal.

### The Death Star Bridge source (`bridge/`)

A Python web app in `~/network-dashboard`: **HTTPS 8443** behind a passkey (private CA; the key stays on the Pi); **HTTP 8080** serves the LAN only the Cast announcement (403 otherwise). **Localhost skips login**, so anything on the Pi can call every API, including Cleanup, enrollment and gatekeeper actions; a backdoor token file also grants API access. The first passkey can be enrolled only while none is stored; an unreadable store keeps enrollment closed. Started from the crontab (`@reboot` and every 5 minutes) by full path. TLS handshakes are per connection (10 s limit), with 64 connections (32 per address) and a capped number of sign-in challenges. It never follows a redirect with the gatekeeper token.

Tabs: Overview (DNS health, vitals including **Throttled now** (live bits, soft temperature limit included; needs `sudo -n`), [Cleanup](#cleanup)), [Command](#command-tab), Fing devices, Cast (silent until you use a control), Traffic, Security, Versions, [Gatekeeper](#the-gatekeeper-appliance-gatekeeper), Reactor Core, The Eye; plus fixed admin actions (restarts, gravity, blocking, reboot). The **Reboot** button needs a sudo rule only you can add. The **Flush Pi-hole logs** button runs `pihole -f`, which **deletes the last 24 hours of queries** (it says so).

**Unproven reads unknown, never all-clear:** Overview alerts before the first refresh, on a stats error or when Prometheus alerts cannot be read; a failed Versions refresh in Reactor `/security` and `/versions`; a failed apt check (never "0 waiting"); a failed image inspect; a registry 404 for a pulled image ("local build" only with no or a foreign RepoDigest); and a cached Versions row when the manifest shows another or no image.

Files are listed in [bridge/README.md](../../bridge/README.md). The source keeps the live user `r2-d2` in its paths; other names will not resolve. `cast-volume.sh <0-100> [mute|unmute]` sets a speaker's volume (for cron).

**Deploying (owner only, a reviewed copy; `push_to_pi.sh` skips `bridge/`).** Fix on the Pi first and re-import byte for byte. `orphan_watchdog.py` also needs its [crontab line](#orphan-busy-loop-watchdog).

1. `cp -p ~/network-dashboard/<file> ~/network-dashboard/<file>.bak-$(date +%Y%m%d)`
2. Copy file by file (never mirror the folder: it holds secrets and state not in git), keep scripts executable, compare `sha256sum`, leave `local_config.json`.
3. `~/network-dashboard/restart.sh` (not needed for `index.html` or `cast-volume.sh`), run `./pi-audit.sh`, open the page. **Rollback:** restore the `.bak-<date>` file and restart.

`image_monitor.py` goes to `~/image-scan/` instead.

#### Versions cache

The Versions and Security tabs, Reactor and the Command tab read `versions_cache.json`. It is stale after 6 h, or as soon as the [image monitor](#image-cve-monitoring) writes a newer manifest or scan. No page view is needed: the running Bridge checks 60 s after it starts and then every 15 minutes, and a cron job (`versions_tab.py --refresh-if-stale`, at 05:47, 11:47, 17:47 and 23:47) backs it up. The job's log line says `ran` even when the refresh failed; the old data then stays stale.

#### Cleanup

The Overview card clears the categories below, each after confirmation (or **CLEAN EVERYTHING**). `GET /api/cleanup` gives sizes; `POST /api/cleanup` takes `{"category": "<id or all>", "dry_run": true}`. Only these ids run, one cleanup at a time. `sudo -n` categories need passwordless sudo, which no script sets up.

| Id | Clean does | sudo |
|----|------------|------|
| `suricata` | Deletes archives beyond 28 or older than 7 days, then rotates current logs | only if container stopped |
| `docker` | **All stopped containers** (FingAgent too), untagged images, build cache; tags and volumes kept | no |
| `journal` | Vacuum to 50 MB, delete rotated `/var/log` archives | yes |
| `pihole_logs` | Empties log files; **query history kept** | no |
| `apt_cache` | Package cache | yes |
| `tmp` | `/tmp` items with everything inside over 6 h old. Kept whole: ssh, tmux and system folders, and any item holding, at any depth, a socket, something changed in the last 6 h, something unreadable, or a mount or other device. Symlinks are not followed; each item is checked again just before removal | yes |
| `user_cache` | `~/.cache` | no |
| `bridge_backups` | `.bak-*` except the newest per file | no |
| `bridge_cache` | Bridge logs, temp audio, `__pycache__` (scan and version reports kept) | no |
| `container_logs` | Truncates container logs | yes |
| `netscan` | Empties logs, deletes scans over 30 days | no |

#### Local configuration (`local_config.json`)

Network values stay on the Pi in `~/network-dashboard/local_config.json` (600), **never committed**. Copy `local_config.example.json`, `chmod 600` and replace the placeholders (delete unused keys).

| Key | Use |
|-----|-----|
| `pi_lan_ip`, `lan_network` | The Pi and LAN for Traffic flags |
| `ignored_device_ips` | Never flagged |
| `dns_check_server`, `lan_ip_fallback` | Test resolver; announcement address |
| `office_cast_uuid` | Device for `cast-volume.sh` |
| `gatekeeper_url`, `gatekeeper_token` | [Gatekeeper API](#the-status-api) (`http://<address>:8787`) |
| `known_devices` | `{"mac", "name", "type", "ignored"}` entries naming devices on the Command tab |

Restart the Bridge after changes (the Gatekeeper tab rereads it on every pull). Without the file the LAN flags find nothing.

#### Command tab

The second tab (`GET /api/command`, cached about 30 s). **Family Status** takes the worst card: red over yellow or unknown over green, and nothing unproven reads green.

| Card | Says |
|------|------|
| Exit node | Tailscale advertises it, forwarding and health |
| Unlock | Gatekeeper services and the enrolled devices, with Enroll, Enable, Disable and Revoke (LAN or tailnet addresses; each asks first). First match wins: not configured, unknown; stale or unreachable, red (its list unknown); a service down, red; service or Tailscale state missing, unknown; Tailscale not running, yellow; list unavailable, unknown; no device enabled, red; otherwise green. It also reports the [unlock proven end to end](#tested-status-and-known-gaps) on 2026-12-29: a fixed record, not a test of today, so keep SSH to the initramfs working |
| Backup | Green only from a `backup_proof.json` marker (`{"ok": true, "last_success": "YYYY-MM-DD"}`, at most 8 days old, else yellow). A date in `backup_record.json` (`{"last_known": "YYYY-MM-DD"}`) reads yellow, recorded but not live. Neither, a future date or an unreadable file: unknown. Both files stay on the Pi |
| Updates | Green only when the Pi, the gatekeeper and the containers are proven current; known local builds are counted apart |
| Clients | Fing devices, named from `known_devices` or make and model; no IP or MAC is sent |
| Security | Totals only from a complete scan at most 48 h old. KEV is red; a fixable critical or high, a firing alert or a flagged release, repush or drift is yellow. The queue lists KEV first, then firing alerts, then the rest, each with a How to fix (update, check, replace or wait). "Fixable" means a patched package exists, not that upstream has published a patched image |
| Dependencies | Containers (matched by whole name: `pihole-exporter` is not Pi-hole), systemd, Prometheus targets and the links between them |
| Power | Thermal apart from the UPS (none monitored, so yellow at best); red when throttling now or at 85 °C; the [watchdog](#orphan-busy-loop-watchdog) |
| Diagnostics | Copyable text without addresses or tokens |

Enrollment and gatekeeper actions log **OK** only on proof and **UNKNOWN** (check before retrying) on a timeout or an unclear answer.

#### Orphan busy-loop watchdog

Added after two days of orphaned busy loops heated the Pi unnoticed. `orphan_watchdog.py` runs from cron:

```text
*/5 * * * * /usr/bin/python3 /home/<user>/network-dashboard/orphan_watchdog.py >>/home/<user>/network-dashboard/orphan-watchdog.log 2>&1
```

- **Candidate:** at least 70% of one core, at least 20 minutes old and not an always-on service; acted on after 3 checks in a row (about 15 minutes).
- **Capture first:** process list, `docker stats`, temperature and process detail go to `orphan-captures/` (mode 700, files 600), then an `OrphanBusyLoop` alert goes to Alertmanager.
- **Kills only** its user's headless browser that is orphaned (parent 1) and 30 minutes old, or 2 hours old. Everything else is only alerted.
- **Termination:** the snapshot is only a hint. The tree is found again in `/proc`, frozen with `SIGSTOP` and rescanned until nothing new appears, then sent `SIGTERM`; survivors are frozen again and killed. Every signal follows a check of PID and start time. An unreadable or reused PID is never signalled and counts as a failure (the candidate is kept). `OrphanBusyLoopCleaned` is sent only when the whole tree is proven dead.
- **State:** `orphan_watchdog_state.json` feeds the Command tab; missing or over 15 minutes old reads unknown. `--no-cleanup` runs it without killing.
- **Prometheus rules** (installed by hand; the file replaces internet-pi's whole `alert.rules`, and a playbook run may replace it back): `PiCpuSustainedHigh` (total CPU over 22% for 30 minutes, about one of four cores) and `PiTempWarmSustained` (over 65 °C for 30 minutes). Back up `~/internet-monitoring/prometheus/alert.rules`, copy [`stack/internet-monitoring/prometheus/alert.rules`](../../deathstar-pi-hole-setup/stack/internet-monitoring/prometheus/alert.rules) over it, then `cd ~/internet-monitoring && docker compose kill -s HUP prometheus`.
- **Capture before rebooting** or killing: a reboot destroys the evidence.
- **Headless browser or screenshot jobs on the Pi** run under `timeout`, with a throwaway profile, and are checked to have exited. The watchdog is a backstop, not permission to leak.

### Image CVE monitoring

Optional (the scripts call it the Image CVE scan). [`bridge/image_monitor.py`](../../bridge/image_monitor.py) checks every image (running, cron, rollback, base, unused): age, upstream drift, re-pushed tags, ntop and Fing, Mozilla Firefox, and Syft/Grype CVEs (daily rescan, weekly new SBOMs). It never pulls, builds or restarts; for an unlabelled ntopng it creates a never-started container to read package versions.

**Never all-clear without proof:** a running or cron image with no scan row is unknown (in the Security tab, its row and the header totals; a second container sharing a scanned image is not covered, a renamed identical one is); a rebuilt image is unknown until rescanned; a row a fresher, trusted manifest no longer lists is unknown; totals are unknown, never zero, after a failed run or when scans are missing, partial, changed or orphaned; data older than 48 h is unknown. A run that cannot list Docker keeps the old reports and marks them `inventory_error`.

Reports go to `~/network-dashboard/` (`local_images_manifest.json`, `image_scan_summary.json`); state and `logs/monitor.log` to `~/image-scan/`.

**Deploy:** `ssh <user>@<pi> mkdir -p image-scan/bin`, `scp bridge/image_monitor.py <user>@<pi>:image-scan/`, then on the Pi:

```bash
cd "$(mktemp -d)"
for t in syft:1.58.0:3d9c44f7ce58599d3bd81461dfec1db79d0df5590485376831b079896448b1e2 \
         grype:0.124.0:aa47fcf12b17facbb55c7d620ce2eb819e2bc4a2fd3f1b5a67c416532cb5f145; do
    IFS=: read -r name ver sum <<<"$t"
    file="${name}_${ver}_linux_arm64.tar.gz"
    curl -fsSLO "https://github.com/anchore/${name}/releases/download/v${ver}/${file}" &&
        echo "${sum}  ${file}" | sha256sum -c - &&
        tar -xzf "${file}" -C ~/image-scan/bin "${name}"
done
/usr/bin/python3 ~/image-scan/image_monitor.py weekly      # first run; takes a while
```

Then `./update.sh` adds these when the tools, stack and Bridge folder exist. The first two are skipped if a job already runs the monitor. The third, the [Versions cache](#versions-cache) safety net, is skipped if a job already refreshes it, and needs a deployed `versions_tab.py` with `--refresh-if-stale`:

```text
23 5 * * 1-6 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '/home/<user>/image-scan/image_monitor.py' daily >>'/home/<user>/image-scan/logs/monitor.log' 2>&1
43 5 * * 0 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '/home/<user>/image-scan/image_monitor.py' weekly >>'/home/<user>/image-scan/logs/monitor.log' 2>&1
47 5,11,17,23 * * * flock -n '/home/<user>/network-dashboard/versions-refresh.lock' /usr/bin/python3 '/home/<user>/network-dashboard/versions_tab.py' --refresh-if-stale >>'/home/<user>/network-dashboard/versions-refresh.log' 2>&1
```

A run of `image_monitor.py daily` rescans and clears stale unknowns.

#### Known local builds

The production Pi builds its own `deathstar/speedtest-exporter` (tzockt 2.1.2; `2.1.2-local4` on `python:3.15.3-alpine` since 2026-12-30) and `deathstar/nmap` (7.993 from source) images, replacing the abandoned upstream ones. **Their build files are only on the Pi** (`~/internet-monitoring/speedtest-exporter/`, `~/netscan/nmap/`), not here; `setup.sh` still installs the [pinned](../../README.md#pinned-images) old speedtest image.

`lib/stack_versions.sh` declares the local builds by name, with any tag (`DS_LOCAL_BUILD_IMAGE_GLOBS`): `deathstar/speedtest-exporter:*`, `deathstar/speedtest-exporter-candidate:*`, `deathstar/nmap:*`, `ntopng-arm64:*` and `fing-agent-patched:*`.

- The `speedtest` service on `deathstar/speedtest-exporter:*` is current (`DS_LOCAL_SERVICE_IMAGES`): never pulled or repinned. `update.sh` keeps the image and does not rebuild it, so rebuild it by hand after changing its build files. (A `build:` section would make every update rebuild it.)
- The cleanups of `update.sh` and `remove.sh` keep all of them, even when no container uses them. Only [`remove_completely`](#the-removal-plan) deletes them.
- Any other image of your own, including this build under a registry prefix or on another service, is still reported as before. **Cleanups delete it when no container uses it**, unless it is a rollback image.

The monitor and Versions read these two and the [Fing derivative](#fing-agent) as **local** (no registry to compare; rebuild when their inputs change), and a `fing-agent-rollback` image as a local rollback. Another image with a registry digest is checked as usual, and a deleted or private repository reads unknown.

### Local AI

Optional, set up by hand.

- **Ollama** on `127.0.0.1:11434` **only** (no login, no firewall rule), own user and unit: `Nice=10`, idle I/O, `CPUQuota=300%`, `MemoryMax=6G`, one model, one request, 5 min keep-alive, `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem`.
- **Model** `qwen3:4b-instruct-2507-q4_K_M` (2.5 GB disk, about 3.5 GB RAM), two CPU threads.
  - *Reactor Core chat* cannot act. `/` inputs run only fixed read-only commands (`/status /audit /security /versions /containers /dns /devices /tailnet /gravity /help /clear`); `/audit` runs the Pi's `~/pi-audit.sh`. Limits: 1000 characters, 8 messages of history, 20 a minute, one at a time.
  - *Release-notes classifier* (Versions): patterns decide `high`; the model may only **upgrade**, with a word-for-word quote. Incomplete history reads `unknown`. It only flags.
- **The Eye:** camera frames (HTTPS) go to YOLO11n and Florence-2 on the Pi; nothing is stored unless you share. Its throttle readout includes the soft temperature limit bits, like the Overview.
- **Idle watchdog:** cron runs `eye_cleanup.py` each minute and unloads after about 2 idle minutes.
- **Files:** `eye-assets/yolo11n.onnx` and `eye-assets/florence2-base/` (ONNX files under `onnx/`, plus `tokenizer.json`, `config.json`, `added_tokens.json`). Python: `onnxruntime tokenizers numpy Pillow`.
- Inference can throttle the Pi; the quota and watchdog limit it.

**Rebuild:**

1. Bridge files, `local_config.json`, certificates and login files (from backup).
2. The Python packages above, `cryptography`, and `pychromecast` in `~/cast-venv`.
3. Ollama's arm64 release in `/usr/local`, the `ollama` user and unit, `sudo systemctl enable --now ollama`.
4. `ollama pull qwen3:4b-instruct-2507-q4_K_M`
5. The YOLO11n and Florence-2 ONNX files.
6. Crontab: `* * * * * /usr/bin/python3 /home/<user>/network-dashboard/eye_cleanup.py >>/home/<user>/network-dashboard/eye-cleanup.log 2>&1`
7. `./pi-audit.sh`.

### Tor and netscan

**Tor:** a client-only SOCKS proxy on localhost and the tailnet address, port 9050; not a relay or exit; never forward it on the router. From a tailnet device: `curl --socks5-hostname <pi-tailnet-address>:9050 https://check.torproject.org/api/ip`. Not an anonymity guarantee.

**netscan:** the owner's scripts in `~/netscan/`: nightly scan (03:00), Suricata rules (04:00) and rotation (every 6 h). On that Pi setup adds no Suricata jobs, and nothing sets up the scan.

### Bridge Known Gaps

Minor, accepted for now; fix on the live Pi first, then re-import.

- Watchdog: a command such as `grep firefox -headless` counts as a headless browser; Firefox content processes are only alerted; a future-dated state reads fresh on the Power card (the audit warns).
- Power: an unreadable CPU temperature with a working throttle check reads thermal green.
- Updates: an unreadable Pi EEPROM check does not stop green; after a failed Versions refresh the old cache is used until it is 48 h old.
- A cleanup size read that times out logs FAILED, and a partly unknown cleanup total is not marked.
- Cleanup can report success when a deletion step fails (journal, APT, caches), and the Docker size may leave out build cache. If Docker inspect fails, the Suricata logs are rotated as if it were stopped.
- The Security tab's CVE cards refresh when the Versions data is loaded, not on the tab's own 5 s poll, and are empty while there is no versions cache (the Command tab reads unknown).
- A failed Mozilla check drops Firefox from the Security queue; a failed Debian base check still reads ntopng current; the image monitor counts stopped containers as running.
- A `docker inspect` that answers for only some containers is accepted, so the others drop out until the next refresh.
- A `POST /api/cleanup` whose `category` is not a string closes the connection instead of answering.
- Cleanup follows a `~/.cache` that is a symlink and clears the target.
- Watchdog: earlier busy checks still count after a gap in its runs.
- A page open in a browser on the Pi itself could send the Bridge a request that skips login, since localhost is trusted.
- Command tab: a Fing device listed in `ignored_device_ips` is not recognised.

---

## The gatekeeper appliance (`gatekeeper/`)

A second Pi 5 (4 GB), **not the Death Star Pi**, built by hand. It serves the [unlock page](#the-unlock-page) and a [token API](#the-status-api) for the Bridge. Headless, SSH keys only, its firewall admits only LAN and tailnet, DNS via Pi-hole, unattended security updates, rpcbind and NFS units masked.

**Fence:** `gatekeeper/` is a byte-for-byte copy of the live files ([README](../../gatekeeper/README.md)). **No script here installs it**, `push_to_pi.sh` never sends it, and `setup.sh`, `update.sh` and `remove.sh` exit 1 before changing anything where `gatekeeper-api.service`, `gatekeeper-unlock.service` or `/usr/local/sbin/gatekeeper-maintenance` exists. `pi-audit.sh` never contacts it. Fix on the appliance first, then re-import.

### The unlock page

`https://unlock.empire:8443/` (a Pi-hole name for `gatekeeper.gate`; certificate signed by the Bridge CA). When the core, and so house DNS, is down, use the hosts entries on the PC and stormtrooper, or the appliance's LAN or tailnet address.

- **Who:** only devices enabled in `~/unlock/enrolled.db` (the owner's PC, phone and stormtrooper; DHCP-reserved; LAN or tailnet) and loopback; others get 403. A missing, unreadable or wrong-schema database refuses every device but loopback. 5 attempts per 10 minutes per device, one unlock at a time, refused unless the core is waiting.
- **Enrollment:** `python3 ~/unlock/enroll.py list | enroll <ip> <label> | disable <ip> | enable <ip> | revoke <ip>`, or the Command tab. Every change is preceded by a mode-600 `enrolled.db.bak-*` copy. `enroll.py` never creates the database ([setting one up](#setting-one-up-by-hand)); the `allowed_ips` key in `local_config.json` is no longer read. It accepts public addresses, which the Bridge refuses.
- **State:** UP, WAITING or DOWN. Tailnet nodes are authoritative; on the shared LAN address the SSH banner decides (dropbear = waiting, OpenSSH/Tailscale = up, unknown = waiting).
- **Unlock:** SSH with the appliance's own key and a pinned host key, running `cryptroot-unlock` with a forced terminal (`ssh -tt`). **Without the terminal `cryptroot-unlock` waits for ever**, which is why the first test reboot failed. The passphrase is sent at its prompt, the answer is judged as soon as it appears, and a route gets 60 s plus confirmation checks; a second route is not offered it once the core is up.
- **Outcomes:** unlocked; host-key (neither accepted nor rejected: check the pinned key); rejected; unknown (**check status before retrying**); unreachable. Only explicit success text or a verified "up" counts.
- **Passphrase:** typed each time (paste allowed; autofill and password managers off), cleared on submit and hide, no browser storage. In server memory only, in zeroed `bytearray`s; the body is parsed without ever making a `str` of it. The POST must be `application/json`. Never logged, stored, or put in arguments, environment or files. The journal records addresses (refused, failed TLS) and each route's outcome, whether it was sent and how long it took.
- **Headers:** `no-store`, CSP, `X-Frame-Options: DENY`, no referrer. Three.js is served locally.
- **Server limits:** per-connection TLS handshake (10 s), 30 s socket timeout, 32 connections, 6 per device (12 from the appliance itself).
- **Warp:** submitting, or finding the core already up (about 2.5 s), starts a warp, which goes to `https://bridge.empire:8443/` only on a verified-up core. Losing "up", or a status older than 7 s, cancels the redirect (an accepted unlock keeps warping and rechecks); after 180 s it gives up and says so.

**Core side:** the appliance's key is an extra line in the Pi's Dropbear `authorized_keys`, added by hand before rebuilding the initramfs.

### The trade-off

The SD card is **not encrypted** so the appliance boots unattended. It holds no passphrase, but it holds the unlock key, and **someone who takes or swaps the card could serve a look-alike page that captures the passphrase** (evil maid). The owner accepts this.

### The status API

`gatekeeper_api.py`, port 8787. **Source check:** loopback, `192.168.0.0/24` (edit for another LAN) and the tailnet ranges. **Then** `Authorization: Bearer <token>` against the `token` file beside it (a missing file refuses all). **Plain HTTP: on the LAN the token is unencrypted**; a tailnet `gatekeeper_url` is encrypted by Tailscale. It serves 16 connections at once (more get 503) and drops one that goes silent for 15 s. That limit is per read: a host the firewall admits can still hold every slot by sending a byte at a time, without a token.

| Route | What |
|-------|------|
| `GET /api/v1/status` (`/health`) | Vitals, Tailscale, software, services, pending updates, maintenance job. Never runs `apt update`; firewall state is the configured one (`ufw.conf` and unit), unknown if unproven; a failed apt check is unknown |
| `GET /api/v1/cleanup` | Cleanup inventory |
| `POST /api/v1/actions` | `{"action": ..., "category": ..., "dry_run": true}`: only the names below; every action has a dry run |
| `GET`/`POST /api/v1/enrolled` | The [enrolled devices](#the-unlock-page); `POST {"action": "enroll"\|"disable"\|"enable"\|"revoke", "ip": ..., "label": ...}` |

Ten wrong tokens in a minute from one source get 429. An action still running after the timeout answers 202 (never "failed"), a busy lock 409, a failure 502.

| Action (`category`) | Does |
|---------------------|------|
| `clean` (`apt_cache`, `journal`, `tmp`, `user_cache`, `autoremove`, `all`) | Package cache; vacuum journal to 50 MB and delete rotated `/var/log` archives; `/tmp` and `/var/tmp` over 6 h (same keep rule as the Bridge's [`tmp`](#cleanup)); `~/.cache`; `apt autoremove` (no purge); `all` is CLEAN EVERYTHING |
| `restart-unlock`, `restart-api`, `reboot` | Restart the page (checks 8443) or the API; reboot |
| `update-everything` | `apt-get update`, `full-upgrade` (`--force-confold`), `autoremove`, service check, `rpi-eeprom-update` **check only**. **Never reboots**; reports `reboot_required`, and the tab offers Reboot only on a click |

`update-everything` is what the Bridge's **UPDATE GATEKEEPER** button runs. It never stages an EEPROM update. To apply one by hand, run `sudo rpi-eeprom-update -a` on the appliance, then reboot it, but not while the core is waiting to be unlocked (done on 2026-12-30 for the 2 Dec 2026 bootloader; boot settings were unchanged).

No Docker category (there is no Docker). Cleanup follows no symlink and crosses no mount. **Always preserved:** all of `~/unlock`, API code, token and backups, SSH and host keys, Tailscale state, apt lists, existing conffiles.

An update stops if `apt-get update` fails to fetch, and then counts nothing as waiting; a failed EEPROM check reads unknown, and a job whose unit died reads unknown, not running.

**Three allowlist layers:** the Bridge module (`bridge/gatekeeper_tab.py`, `POST /api/gatekeeper/action`, `GET /api/gatekeeper/cleanup`, `POST /api/gatekeeper/enroll`, behind the Bridge's login), the API, and a root-owned helper with exact-command sudoers (21 `NOPASSWD` lines, no wildcards; each runs `systemd-run --wait --collect --pipe --quiet --unit=gatekeeper-maint-<arg> /usr/local/sbin/gatekeeper-maintenance <arg>`). The token stays on the Bridge, never in the browser. One changing action runs at a time (`/run/gatekeeper-maintenance.lock`). Job: `/var/lib/gatekeeper-maintenance/job.json`; logs: `/var/log/gatekeeper-maintenance/update-*.log` (newest 10).

**Bridge tab:** vitals with uptime, system, network, updates, job progress, cleanup and commands; refreshes every 5 s (2 s while an update runs); every button asks first and is disabled while busy. It reads **NOT CONFIGURED** (no or placeholder URL/token), **OFFLINE** or **STALE**.

**UPDATE GATEKEEPER** sits at the top of the tab and again on the updates card; both behave the same. They show the waiting count (or unknown) and the age of the apt lists, then elapsed time, the current step and the result; a needed reboot is offered separately. They are off while loading, offline, not configured, stale, running or busy. Your Bridge passkey session authorizes the press; there is no extra passkey prompt.

### Setting one up by hand

Use the user `gate-keeper`: units, helper and sudoers hard-code it and `/home/gate-keeper`. From `gatekeeper/`:

1. API: `mkdir -p ~/unlock` (the unit's `ReadWritePaths` needs it), put `gatekeeper_api.py` in `~/gatekeeper-api/` and make the token: `(umask 077; python3 -c 'import secrets; print(secrets.token_hex(32))' > ~/gatekeeper-api/token)`.
2. Helper and sudoers:
   ```bash
   sudo install -o root -g root -m 755 gatekeeper-maintenance /usr/local/sbin/gatekeeper-maintenance
   sudo visudo -cf gatekeeper-maintenance.sudoers &&
       sudo install -o root -g root -m 440 gatekeeper-maintenance.sudoers /etc/sudoers.d/gatekeeper-maintenance
   ```
3. Copy `gatekeeper-api.service` to `/etc/systemd/system/`; `sudo systemctl daemon-reload && sudo systemctl enable --now gatekeeper-api`. (It has `NoNewPrivileges=false` because the API must sudo the helper, plus `ProtectSystem=strict`, `ProtectHome=read-only`, `PrivateTmp`; the helper runs in its own transient unit.)
4. `sudo ufw allow from <your LAN> to any port 8787 proto tcp` and `sudo ufw allow in on tailscale0 to any port 8787 proto tcp`.
5. Put the address and token in the Bridge's [`local_config.json`](#local-configuration-local_configjson).
6. Unlock page: copy `unlock_server.py`, `enroll.py`, `index.html`, `three.min.js`, `local_config.example.json` to `~/unlock/`; copy the example to `local_config.json`, `chmod 600`, fill `initramfs_targets` and `core_targets` (missing or invalid: no targets). Then create the empty database and enroll your own devices (nothing ships an address list; when moving from an older install, enroll each old `allowed_ips` entry):
   ```bash
   cd ~/unlock
   (umask 077; python3 - <<'PY'
   import sqlite3
   db = sqlite3.connect("enrolled.db")
   db.execute("CREATE TABLE enrolled_devices (id INTEGER PRIMARY KEY, ip TEXT NOT NULL UNIQUE, label TEXT NOT NULL, "
              "enabled INTEGER NOT NULL, source TEXT, created_at TEXT, updated_at TEXT)")
   db.execute("PRAGMA user_version = 1")
   db.commit()
   PY
   )
   python3 enroll.py enroll <device-address> "<label>"
   ```
7. `ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_unlock -N ''`; add the public half to the Pi's Dropbear `authorized_keys`, rebuild its initramfs, and save the initramfs host key as `~/unlock/initramfs_known_hosts`, taken from the Pi itself, not over the network.
8. Put `cert.pem` and `key.pem` in `~/unlock/` (make the request on the appliance so the CA key never leaves the core).
9. Install `gatekeeper-unlock.service` as in step 3 and allow TCP 8443 from LAN and `tailscale0`.
10. Mask rpcbind and NFS, which the appliance does not need. **Only if it mounts no NFS share** (`findmnt -t nfs,nfs4` and `grep nfs /etc/fstab` show none):
    ```bash
    sudo systemctl mask --now rpcbind.service rpcbind.socket nfs-common.service nfs-blkmap.service
    sudo ss -tuln 'sport = :111'     # must list no listener; check again after a reboot
    ```

Never commit `token`, `local_config.json`, `enrolled.db` or its backups, certificates, keys or the pinned host key.

### Tested status and known gaps

The page and API were built and run on the live appliance. **End to end is proven once:** on 2026-12-29 the owner restarted the Death Star Pi, this page unlocked it, and the Pi was verified healthy. The 2026-12-26 attempt had failed (no terminal for `cryptroot-unlock`, fixed with `ssh -tt`). One restart does not prove every reboot, power cut or enrolled device, so keep SSH to the initramfs working. The repository tests use only stand-ins; "CLEAN EVERYTHING" has not been run live.

On 2026-12-30 the appliance was updated, its apt cache emptied, rpcbind/NFS masked (no port 111 listener after a reboot) and the EEPROM updated. The unlock page, API, SSH, Tailscale and enrolled devices were checked afterwards; the core was not rebooted, so no new unlock was run.

Minor, accepted for now: with two silently unreachable routes the status probes can push an attempt past the page's 180 s (it then reports not verified up). Only a whole echo of the passphrase is removed from the SSH output, so if the far end echoed it in pieces, a passphrase containing a verdict phrase (such as `bad password`) could be misread; `cryptroot-unlock` reads with echo off.

---

## Where Everything Listens

| What | Address / port | Exposure |
|------|----------------|----------|
| SSH | 22 | UFW allows |
| Pi-hole | DNS 53; web `http://<pi>/admin` (80, 443) | Every interface (Docker). UFW rules for 53 and 80 only |
| Grafana | 3030 | Every interface |
| Prometheus | 9090 | Every interface, **no login** |
| Node and Pi-hole exporters | 9100, 9617 | `127.0.0.1` |
| `ping`, `speedtest` | 9115, 9798 | Not published |
| Shelly, Starlink (optional) | 9924, 9451 | Every interface, per internet-pi's templates (not verified on a Pi) |
| Alertmanager | 9093 | `127.0.0.1` |
| ntopng | 3000 | `127.0.0.1` |
| ntfy | 8085 | Tailnet address only |
| Unbound | 5335 | Docker network only |
| Bridge | 8443 HTTPS; 8080 HTTP | LAN; 8080 serves only the announcement. Rules are yours |
| Tor | 9050 | Localhost and tailnet |
| Ollama | 11434 | `127.0.0.1` |
| Fing | 44444 tcp/udp; API 49090 | Rules preserved; API checked locally |
| Dropbear (initramfs) | 22 on the unlock node | Only while waiting to unlock |
| Gatekeeper API (appliance) | 8787 | LAN and tailnet, token |
| Gatekeeper unlock (appliance) | 8443 | Enrolled devices |

**Docker-published ports bypass UFW** (see Docker's "Docker and ufw"). This repo adds no `DOCKER-USER` rules and no login in front of Prometheus; it relies on the router's NAT. Keep these ports on a network you trust.

## Secrets on the Pi

The repository is meant to hold no secrets; [what it does disclose](../../README.md#what-this-public-repository-discloses) is in the main README. Never commit these:

| Secret | Where |
|--------|-------|
| Pi-hole password | `~/pi-hole/.env` (600) |
| Shelly password | `~/shelly-plug-prometheus/.env` (600) |
| Grafana password | Hashed in Grafana; the first-start copy in `config.monitoring` and `config.yml` is deleted |
| ntopng password | Set at first login, in its data volume |
| Tailscale | Node state on the Pi (no auth key stored) |
| Fing API key | `~/network-dashboard/fing_api_key` (600) |
| Bridge passkeys, sessions, backdoor token, CA and server keys, ntopng password, `local_config.json`, backup record, watchdog state and captures | `~/network-dashboard/` |
| Gatekeeper token; unlock config, `enrolled.db` (device addresses) and backups, certificate, keys, pinned host key | `~/gatekeeper-api/`, `~/unlock/`, `~/.ssh/` on the appliance. The passphrase is stored nowhere |

A random password you accepted is shown once at its prompt (Pi-hole's is also in `.env`). Handy:

```bash
grep PIHOLE_PASSWORD ~/pi-hole/.env
docker exec -it internet-monitoring-grafana-1 grafana cli admin reset-admin-password 'NewPassword'
```

Stack hardening also sets Pi-hole's listening mode to "all" (for Tailscale clients) and keeps the Pi-hole scrape job and `pihole_enable: false` in internet-pi's `config.yml`.

---

## Configuration, Logs and Libraries

**`lib/config.json`** (needs `jq`; `setup.sh` does not install it: `sudo apt update && sudo apt install -y jq`): hostname `deathstar-core` (original `raspberrypi`), domain `deathstar.core`, paths, ports Pi-hole 80, Grafana 3030, Prometheus 9090 (used for checks and UFW, not for what containers publish), log settings. Without `jq` or the file, the four action scripts stop with exit 1 (even `setup.sh --help`; `status.sh --help` works); `./push_to_pi.sh` restores a missing file. `hardware.pi5_optimizations`, `repositories.internet_pi.local_path` and `system.paths.home_dir` do nothing.

**Logs** in `lib/`: `deathstar-pi.log` (rotated at 50 MB, 5 kept; setup also rotates it over 10 MB, keeping 3), `-errors.log`, `-performance.log`, `-debug.log` (only with `enable_debug`). Only the main log rotates. Containers: `docker logs <name>`; system: `journalctl -u <service>`.

**Rich output:** `status.sh` and `remove.sh` at start, `setup.sh` and `update.sh` after their guard, install or upgrade Rich. If it cannot be installed, scripts use plain text, except **`setup.sh`, which stops**.

### Libraries

| `lib/` file | Does |
|-------------|------|
| `config_loader.sh` | Loads `config.json`; `ds_refuse_on_gatekeeper` |
| `log_handler.sh` | Logging |
| `rich_helper.py`, `rich_installer.sh` | Formatted output |
| `stack_versions.sh` | Pinned images and PADD, the [Ansible floor](#ansible-version) and its version checks |
| `boot_unlock.sh` | Unlock checks and guard (also used by the audit) |
| `stack_hardening.sh` | Passwords into `.env`, exporter containment, safe compose rewrites |
| `stack_migration.sh` | [Known-old shape migration](#what-the-migration-changes) |
| `security_stack.sh` | Security services, Unbound move, ntopng build, playbook guard |
| `system_hardening.sh` | Journal, SSH X11, UFW, cron jobs, Docker logs, autologin |

## Common System Requirements

- Debian 13 aarch64 on a Pi 5; a normal user with `sudo`.
- `setup.sh` installs its tools; you install `jq`. Jobs need `cron`. The audit skips checks whose tool is missing.
- Internet and working DNS: package repositories, Docker, GitHub, registries, `packages.ntop.org`, Emerging Threats.
- SSH from your computer. Plan disk for images, Suricata, ntopng and Prometheus history.
- Suricata and ntopng watch `DS_CAPTURE_IFACE`; change it in `~/internet-monitoring/.env`.

---

## Troubleshooting

Start with `./status.sh`, then `./pi-audit.sh`.

**Nothing resolves** (the Pi is the house DNS):

1. Encrypted Pi rebooted or lost power? [Unlock it](#encrypted-root-and-remote-unlock).
2. `docker ps --format '{{.Names}}: {{.Status}}'` (pihole and unbound healthy?), then `docker restart pihole`.
3. Unbound broken? Point Pi-hole at public resolvers ([commands](#switching-pi-hole-to-unbound), or `unbound/ROLLBACK.txt`).
4. Still down? Restore your router's original DNS settings ([router step](../../README.md#point-your-router-at-the-pi)).

Reboots and power cuts are DNS outages; reboot when nobody needs the internet.

| Symptom | Do |
|---------|----|
| A script says configuration was not loaded | Install `jq`, or `./push_to_pi.sh` again |
| `setup.sh` says a library is missing | Push again |
| Cannot access Docker | `sudo usermod -aG docker $USER`, log in again |
| `update.sh` lists items | Read them; each says what was left and why ([migration](#pinned-images-and-the-migration)) |
| A run stops on an encrypted root | Read the message; do not reboot until the audit's disk section passes |
| `remove.sh` incomplete | Fix what it names, run again, reselect |
| ntopng will not start | Build likely failed; `./integrity-check.sh --urls` |
| Exit node `[FAIL]` | [Declined at setup](#notes) |
| Connection or deploy problems | [Host documentation](../host/README.md) |
