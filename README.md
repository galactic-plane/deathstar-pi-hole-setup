# Death Star Pi-hole Setup

![Death Star Pi-hole Setup](pihole.png)

A themed Raspberry Pi management system for deploying and managing Pi-hole, Grafana, Prometheus, internet monitoring, and a local security stack (Unbound, Suricata, ntopng, Alertmanager and ntfy). It has two halves: scripts that run on your own computer to deploy and check, and scripts that run on the Pi to install, audit, update and remove.

## What Has Been Tested

This is the house DNS server, so the honest status comes first.

| What | Evidence |
|------|----------|
| The stack these scripts describe | Runs in production on a Raspberry Pi 5 (16 GB RAM, 1 TB NVMe, Debian 13 "trixie", aarch64). After the encryption migration of 2026-12-21, the read-only `./pi-audit.sh` passed there: 73 passed, 0 warnings, 0 failed, on 2026-12-22 from its deployed location. On 2026-12-23, after that day's deploy of the merged scripts, it reported 72 passed, 1 warning (throttling history since boot, not current) and 0 failed, and the same on 2026-12-24 with the deployed scripts still those of that deploy. Later on 2026-12-24, with the [image CVE monitoring](#image-cve-monitoring) live and the Pi's audit reading it, the audit there reported **74 passed, 15 warnings and 0 failed**: the warnings include the monitoring's open findings (its first scan found 19 fixable critical and 348 fixable high CVEs and 1 known-exploited one, in the Fing agent image; ntopng, Suricata and Unbound had none at high or above) |
| That Pi's [encrypted root](#encrypted-root-and-remote-unlock) (LUKS2, manual remote unlock) | Migrated on 2026-12-21 **by hand, in a rehearsed operation that no script here performs**, and proven through several real boots, including an unlock from the owner's phone |
| What the scripts do about the encryption: the audit's checks, the guard in `update.sh`, `setup.sh` and `remove.sh`, what `remove.sh` leaves alone | Unit-tested with fake commands and a fake boot partition; the image inspection was also run against a real initramfs built by trixie's `initramfs-tools` in a container, with stand-in Tailscale files. The audit, its disk encryption section included, has run on the encrypted Pi: every disk encryption check passed on 2026-12-22 and again on 2026-12-23. **No run of the guard on the Pi is recorded**, and its restore path has only been exercised with fakes, never against a real kernel update |
| **Script changes after the 2026-12-23 deploy**: the integrity report and `remove.sh` exit status of PR #10, the local-AI, Tor (`%include` followed), netscan, gravity and Suricata-rule ages (all compared to the second), image CVE scan (a failed monitor run included), Cleanup and Gatekeeper tab audit checks, the check that keeps `setup.sh`, `update.sh` and `remove.sh` off the [gatekeeper appliance](docs/pi/README.md#the-gatekeeper-appliance-gatekeeper) (either of its units), the audit's rule that an image scan counts only for the image it scanned, the Bridge firewall port-list fix, `remove.sh`'s [exit contract](#what-removesh-leaves-behind) (dangling Ansible links included), rollback images kept by the Docker cleanup, the image scan's cron jobs and Suricata rotation every 6 hours (a small `DS_SURICATA_KEEP` no longer deletes the newest archive) | Unit-tested with fake commands. They are **not on the Pi**: merged is not deployed (the Pi's own audit is a separate file whose image-scan section was aligned with this repository's on 2026-12-24; it has a failed-run warning and reports a local build as unknown, and lacks the other checks listed here). Merged code goes to the Pi only after it passes a full run of the main scripts (setup, remove, status, update, audit) on a throwaway Debian 13 replica, which has not happened yet |
| **The Bridge source in `bridge/`**, the image monitor, Cleanup and the 2026-12-24 and 2026-12-25 changes included | Made and checked on the live Pi first, where the owner confirmed them working (the Cast configuration move on 2026-12-23; on 2026-12-24 the fixes, one CLEAN EVERYTHING run, the Cleanup corrections for Pi-hole history and Suricata archives, the review-thread fixes and then the Fluent UI, the image monitoring and the release-paging, rotation and announcement fixes, the monitoring gaps, the two-thread model calls and the TLS handshake fix, the Bridge reached from outside the home network too, and then the Fing, stale-manifest and label-less ntopng fixes; on 2026-12-25 the fixes for verdicts from a failed run or a saved Versions result and then for the two gaps they left, the Gatekeeper tab, the core vitals, and a visual pass over all nine tabs with a Cast tab that opens silently, which the owner checked in a browser, and then the fixes that make a failed registry check, a manifest without the container, an image changed since its scan, a failed apt check, an unproven firewall and an unconfigured gatekeeper read as unknown or not configured; [image monitoring gaps](docs/pi/README.md#image-cve-monitoring) and [gatekeeper gaps](docs/pi/README.md#the-gatekeeper-appliance-gatekeeper) are left), then copied here byte for byte. From this repository its Python files are compile-checked, its shell scripts syntax-checked, and `cleanup.py`, `gatekeeper_tab.py` and parts of `versions_tab.py`, `app.py`, `image_monitor.py`, `reactor.py` and `index.html` (its Versions and Gatekeeper rendering run with node) unit-tested (the page's layout is not: no suite runs a browser); nothing in `bridge/` has been deployed from this repository |
| **The gatekeeper appliance** (`gatekeeper/`: the unlock page and the status API) | Built by hand on a second Pi 5 on 2026-12-25, where the owner confirmed both working, then copied here byte for byte. From this repository both are compile-checked and unit-tested with stand-ins (the page's warp logic run with node). **No script here installs it**, and nothing in `gatekeeper/` has been deployed from this repository. **A deliberate reboot of the Death Star Pi unlocked from the page has not been done yet** |
| The migration `update.sh` runs on existing compose files | Run against copies of that Pi's real compose files, taken before the 2026-12-23 Pi-hole, Grafana and ntfy updates: with the list of that time they were recognised as current and left byte-identical (today's list would move those three images). The newer tags, and that move, have been run through the test fixtures only |
| The logic of the Pi-side changes, and `integrity-check.sh` itself | Sixteen unit suites in `tests/` with fake system commands, run by `./integrity-check.sh` (see [Tests](#tests)). They cover the migration, the checked Unbound move, the firewall, the hardening, setup's state and reboot flow, the audit's newer checks, status reporting, the unlock guard, removal safety, `remove.sh`'s exit status, the Bridge's Cleanup, the Versions tab, image monitoring rules, model calls, announcement, Cast and HTTPS handshake behaviour, the gatekeeper API with the Bridge's tab for it, and the gatekeeper's unlock page. **No suite covers** the host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh`, `config_loader.sh`) or most of the rest of the Bridge source, and most of `setup.sh`, `update.sh`, `remove.sh` and `pi-audit.sh` is untested too |
| `./setup.sh` from scratch on blank media | **Not rehearsed end to end.** Its pieces are unit-tested; nobody has watched one clean install run from a fresh image to the finished summary |
| `./update.sh` on a real, older install | Exercised through the unit suites and old-layout fixtures; no run on a real older install is recorded |
| Other Pi models, other OS releases | Untested. The Pi 5 steps are skipped on other boards |

## Features

### Host Development Environment
- **Deployment** - `./push_to_pi.sh` copies the Pi-side scripts to the Pi with rsync over SSH, and sets up SSH key login on the way if you have none. `--quick` skips the preview and the confirmations
- **Drift detection** - `./push_to_pi.sh` compares the Pi's copy of the scripts with this repo before it overwrites anything; `./integrity-check.sh --drift` runs the same check read-only
- **SSH connection** - `./connect_to_pi.sh` opens a session in the deployed folder, or runs one command you give it
- **Integrity check** - `./integrity-check.sh` checks the syntax and structure of the scripts listed in `config.json` (and compile-checks the listed Python files, the Bridge's and the gatekeeper's API and unlock server among them), runs ShellCheck over every `*.sh` file, and checks the shipped Unbound and compose files, the pinned versions, the secret-file rules, the deploy set and the unit tests. It exits 1 when a check fails
- **Rich terminal output** - optional, through the Python Rich library; plain coloured text without it
- **Configuration** - `config.json` for settings, and a git-ignored `.env` for your Pi's address and user

### Raspberry Pi Target Environment
- **Pi-hole in Docker** - Network-wide ad blocking DNS server, deployed by the [internet-pi](https://github.com/geerlingguy/internet-pi) playbook
- **Monitoring stack** - Grafana + Prometheus for system and network monitoring, with the node, ping, speedtest and Pi-hole exporters (and, if you want them, Shelly, AirGradient and Starlink)
- **Security stack** - Unbound (local recursive resolver), Suricata (intrusion detection), ntopng (traffic view), Alertmanager and ntfy (alert push), installed next to Prometheus and Grafana
- **Pinned, contained containers** - the twelve services in the version list (Pi-hole, the monitoring stack and the five security services) are pinned from one list, their logs are capped at 3 files of 10 MB each, and the exporters stay off the network: `ping` and `speedtest` publish nothing, and `nodeexp` and `pihole-exporter` bind `127.0.0.1`. The Fing agent and the optional Shelly, Starlink and AirGradient pieces are **not** in that list (see [Pinned images](#pinned-images))
- **Resumable installation** - `./setup.sh` records its progress, so a reboot or an interruption resumes where it stopped
- **System hardening** - persistent journal, SSH, UFW, Suricata upkeep, Docker log defaults and an offer to remove the console autologin (see [System Hardening](#system-hardening))
- **Status and audit** - `./status.sh` checks the whole setup, and `./pi-audit.sh` is the read-only audit it uses for the security stack, the Fing agent, the Bridge, the optional local AI, Tor and netscan, the hardening and the disk encryption
- **Update that migrates** - `./update.sh` updates everything and brings an older install forward to the pinned images, contained ports and log limits without breaking DNS (see [Updating and the Migration](#updating-and-the-migration))
- **Encrypted root aware** - an encrypted root with remote unlock, set up by hand (no script here creates or changes it), is audited, guarded during setup, updates and removal, and never changed by them (see [Encrypted Root and Remote Unlock](#encrypted-root-and-remote-unlock))
- **Removal that asks first, and says what it left** - `./remove.sh` writes a plan, only carries it out after you edit it and type a confirmation phrase, and exits 0 only when everything selected is really gone or restored
- **Set-up-by-hand extras, audited and left alone** - the Death Star Bridge (its source is in `bridge/`), the [image CVE monitoring](#image-cve-monitoring), the local AI (Ollama and The Eye), Tor and netscan; no script installs them (`setup.sh` and `update.sh` only schedule the image scan once you have deployed it; see [Outside this repo](#outside-this-repo-fing-the-death-star-bridge-tor-local-ai-and-netscan))
- **A gatekeeper appliance, left to itself** - a second Pi that serves the unlock page for the encrypted root and a read-only status API the Bridge's Gatekeeper tab shows (both sources are in `gatekeeper/`); it was built by hand, no script installs it, and `setup.sh`, `update.sh` and `remove.sh` refuse to run on it

### Under the Hood
- **Backup, validate, restore** - a compose file or system file the scripts rewrite is usually copied first, checked (`docker compose config -q`, `sshd -t`, JSON parsing, `promtool`) and put back when the check rejects it. The exceptions are listed under [System Hardening](#system-hardening): the three `sshd_config` edits are saved but not checked, and the fail2ban and sysctl files are replaced without a backup
- **Logging** - multi-level logging with timers, written to files under `lib/` on the Pi (see [Logs](#logs))
- **Modular libraries** - `setup.sh`, `update.sh`, `status.sh` and `remove.sh` share the libraries in `lib/`, listed in the project structure below. `pi-audit.sh` uses only one of them, `lib/boot_unlock.sh`, for its disk encryption section, so a standalone copy of the audit is [two files](#security-audit); copied on its own or piped into a shell it still runs, and says that section was not checked

## Project Structure

```
deathstar-pi-hole-setup/                 # this repository
├── HOST ENVIRONMENT (development tools; none of it is deployed to the Pi except LICENSE)
│   ├── connect_to_pi.sh      # SSH session in the deployed folder (tests ping and key login first)
│   ├── push_to_pi.sh         # Deploy scripts to Pi via rsync (drift-aware)
│   ├── drift_check.sh        # Library: compares the Pi's scripts with this repo
│   ├── integrity-check.sh    # Pre-deployment validation (also runs the unit tests)
│   ├── config.json           # Master configuration file (also lists the deploy set)
│   ├── config_loader.sh      # Configuration loading system
│   ├── .env.example          # Template for your private Pi address and user
│   ├── .gitattributes        # Checks scripts out with LF line endings, even on Windows; *.mp4 goes to Git LFS
│   ├── .gitignore            # Keeps .env, keys, logs and the like out of the repo
│   ├── .shellcheckrc         # The ShellCheck options integrity-check.sh matches
│   ├── README.md             # This file
│   ├── tests/                # Unit test suites (run by integrity-check.sh)
│   │   ├── audit-tests.sh        # pi-audit.sh
│   │   ├── bridge-tests.sh       # the Bridge's Versions tab, image monitor, model calls, announcements and HTTPS
│   │   ├── cleanup-tests.sh      # the Bridge's Cleanup (bridge/cleanup.py)
│   │   ├── firewall-tests.sh     # UFW preservation and the stale port 3000 rule
│   │   ├── gatekeeper-tests.sh   # the gatekeeper API, the Bridge's tab for it, and the appliance check
│   │   ├── gatekeeper-unlock-tests.sh  # the appliance's unlock page (server and page)
│   │   ├── integrity-tests.sh    # integrity-check.sh itself (needs a non-root user)
│   │   ├── login-tests.sh        # the console autologin guard
│   │   ├── migration-tests.sh    # the compose migration and the fresh-install render
│   │   ├── remove-tests.sh       # the parts of remove.sh that changed
│   │   ├── setup-tests.sh        # the parts of setup.sh that changed
│   │   ├── suricata-tests.sh     # Suricata cron jobs and log rotation
│   │   ├── swap-tests.sh         # the checked Unbound swap and the playbook guard
│   │   ├── status-tests.sh       # status.sh diagnostics and verdicts
│   │   ├── system-tests.sh       # journal, SSH X11, Docker log defaults, ModemManager, diagnostic tools, image scan cron jobs
│   │   ├── unlock-tests.sh       # the guard around the package operations of update, setup and remove; pinned Ansible and PADD
│   │   ├── lib/harness.sh        # the shared assertions and fake-command helpers
│   │   ├── lib/page.js           # runs a web page's functions under node, without a browser
│   │   ├── lib/unlock.sh         # a made-up encrypted Pi for the audit, unlock and remove suites
│   │   └── fixtures/             # fake-commands.sh, and compose/ with the compose files the suites run on:
│   │                             #   internet-pi-fresh, pihole-fresh (new installs), monitoring-old (before the
│   │                             #   upgrades), monitoring-current and pihole-current (the live Pi's structure),
│   │                             #   monitoring-custom (shapes nothing may touch), monitoring-layout (the override layout)
│   ├── docs/                 # README.md (index), host/README.md, pi/README.md
│   ├── pihole.png            # The banner above
│   ├── dev.png               # A screenshot (not referenced by any script or page)
│   ├── deathstar-core.mp4    # A video kept in Git LFS (not used by any script)
│   └── LICENSE
│
├── BRIDGE SOURCE (bridge/: the Death Star Bridge as it ran on the live Pi on 2026-12-25; no script installs or deploys it)
│   ├── README.md             # What is here, what stays on the Pi, and how a change is deployed
│   ├── app.py                # The server: page, API, passkey login, Cast, admin actions
│   ├── index.html            # The page
│   ├── versions_tab.py       # Versions tab and the release-notes security classifier
│   ├── reactor.py            # Reactor Core
│   ├── gatekeeper_tab.py     # Gatekeeper tab: pulls the appliance's status API server-side
│   ├── eye.py                # The Eye
│   ├── cleanup.py            # Cleanup (the Overview tab): a fixed list of things it can clear
│   ├── model_idle.py         # Model idle tracking and unload
│   ├── eye_cleanup.py        # The idle watchdog run by cron
│   ├── image_monitor.py      # Image CVE scan and upstream checks (deployed to ~/image-scan/, run by cron)
│   ├── restart.sh            # Restarts the Bridge
│   ├── cast-volume.sh        # Sets the Office speaker's volume (cron)
│   └── local_config.example.json  # Placeholders for local_config.json (the real one is never committed)
│
├── GATEKEEPER APPLIANCE (gatekeeper/: a second Pi's unlock page and status API as they ran on 2026-12-25; no script installs them)
│   ├── README.md             # What it is, what is never committed, how it is tested
│   ├── gatekeeper_api.py     # Read-only status API (bearer token, LAN and tailnet sources only)
│   ├── gatekeeper-api.service  # Its systemd unit
│   └── unlock/
│       ├── unlock_server.py  # The unlock page's HTTPS server (enrolled devices, rate limit, memory-only passphrase)
│       ├── index.html        # The page: hologram Death Star, passkey box, warp to the Bridge
│       ├── three.min.js      # Three.js r160 (MIT), served by the appliance
│       ├── local_config.example.json  # Placeholders (the real one is never committed)
│       └── gatekeeper-unlock.service  # Its systemd unit
│
└── PI ENVIRONMENT (Target Scripts: the deathstar-pi-hole-setup/ folder, deployed to ~/Repo/deathstar-pi-hole-setup/)
    ├── setup.sh              # Main installation script (resumable)
    ├── status.sh             # System status and diagnostics
    ├── update.sh             # Update all services; brings an older install forward
    ├── remove.sh             # Plan-based removal
    ├── pi-audit.sh           # Read-only audit (status.sh uses it)
    ├── stack/internet-monitoring/   # Files for the five security services
    │   ├── docker-compose.security.yml  # Unbound, Suricata, ntopng, Alertmanager, ntfy
    │   ├── unbound/
    │   │   ├── custom.conf.d/deathstar.conf  # Unbound's settings (mounted into the container)
    │   │   └── ROLLBACK.txt                  # The way back to the old image, and emergency DNS
    │   ├── suricata/rotate-suricata-logs.sh  # Log rotation (cron, every 6 hours)
    │   ├── ntopng/
    │   │   ├── Dockerfile    # Built on the Pi from ntop's packages
    │   │   └── entrypoint.sh
    │   ├── alertmanager/alertmanager.yml
    │   └── ntfy/server.yml
    └── lib/                  # Shared library components
        ├── config.json       # Pi-side configuration
        ├── config_loader.sh  # Configuration system (and the gatekeeper appliance check)
        ├── log_handler.sh    # Advanced logging system
        ├── rich_helper.py    # Enhanced terminal output
        ├── rich_installer.sh # Rich library installation
        ├── pi.png            # An image deployed with the libraries (no script reads it)
        ├── stack_versions.sh # The one list of pinned container images (and Ansible and PADD)
        ├── boot_unlock.sh    # The remote unlock of an encrypted root: checks and guards (changes no encryption)
        ├── stack_migration.sh # Brings known-old compose definitions forward
        ├── security_stack.sh # Installs and updates the five security services
        ├── stack_hardening.sh # Keeps passwords in .env files, hardens Pi-hole and Grafana
        └── system_hardening.sh # Journal, SSH, UFW, Suricata upkeep, Docker log defaults, autologin
```

## Quick Start

### Prerequisites

**Host System Requirements** (your own computer):
- A Unix-like shell with **Bash 4.4 or newer** (`integrity-check.sh` uses `mapfile -d`, which arrived in 4.4). The owner's machines are an Omarchy (Arch Linux) box and a Windows 11 machine. On Windows the scripts need a Bash environment that has the tools below; this README does not claim which one, and `.gitattributes` keeps the line endings right in a Windows checkout
- `jq`, to read `config.json`. Without it the host scripts print an error and run on built-in defaults plus your `.env`, and `integrity-check.sh` reports that it could not compare the configuration lists (some unit suites need it too and skip what they cannot check, see [Tests](#tests)). The Pi needs `jq` as well, and there setup, update, status and removal stop without it (see [Pi side](#pi-side-deathstar-pi-hole-setuplibconfigjson))
- `ssh`, `ssh-keygen`, `ssh-copy-id`, `rsync` and `ping`
- `sha256sum` (or `shasum`) for the drift check
- Python 3, which the unit tests use
- Optional: `rich` for Python (formatted output), ShellCheck, `git`, `openssl` (the Bridge suite's HTTPS check), and Docker with the Compose plugin (`integrity-check.sh` skips with a warning the checks that need a tool it does not find, and never installs anything)

**Raspberry Pi Requirements:**
- A Raspberry Pi 5 running Debian 13 (trixie), aarch64: what it is built for and run on. Other boards and releases are untested
- SSH access enabled, and a normal user with `sudo` (the Pi scripts, apart from `pi-audit.sh`, refuse to run as root and ask for your password when `sudo` needs it)
- `jq`: `./setup.sh`, `./update.sh`, `./status.sh` and `./remove.sh` stop without it, and none of them installs it
- Internet connection (packages, Docker, GitHub, container registries, and `packages.ntop.org` for the ntopng packages when its image is built)

### 1. Initial Setup

Clone the repository:
```bash
git clone https://github.com/galactic-plane/deathstar-pi-hole-setup.git
cd deathstar-pi-hole-setup
```

### 2. Configure Connection

Keep your Pi's address and username out of the public repo by putting them in a
git-ignored `.env` file:
```bash
cp .env.example .env
# then set DEATHSTAR_PI_HOST (LAN IP, hostname, or Tailscale name) and DEATHSTAR_PI_USER
```
`.env` is the only place the Pi's **username** can be saved: neither script reads one from `config.json`, so without `DEATHSTAR_PI_USER` they ask for it each time. The **address** can also come from `config.json` (`DEATHSTAR_PI_HOST` in `.env` wins over it). The `config.json` in this repository ships with the owner's own lab address in that field, so **put yours in `.env`**: without it, the prompt offers that address as the default and pressing Enter would aim the scripts at it.
```jsonc
{
  "network": {
    "pi": {
      "default_ip": "<your-pi-ip>"  // used when DEATHSTAR_PI_HOST is not set
    }
  }
}
```
(The `//` comment and the placeholder are only for this page; `config.json` itself must stay plain JSON, and a real address in it fails `./integrity-check.sh`.)

### 3. Deploy to Raspberry Pi

**SSH key setup is part of the deployment.** `./push_to_pi.sh` and `./connect_to_pi.sh` require key login and stop without it (the push modes `--quick`, `--ssh`, `--status` and `--check-drift` skip that check, so `ssh` may ask for the password); nothing in this repo switches password login off on the Pi, that stays your decision. When key login is not working yet they create an `ed25519` key **with no passphrase** if you have none (make your own first if you want one), run `ssh-copy-id` (which installs your agent's keys, else your newest `~/.ssh/id*.pub`; you may be asked for the Pi's password twice, and it is tried up to three times) and walk you through a changed host key.

#### Simple Deployment Process
Validate and deploy in one step:
```bash
# Run integrity check first (recommended)
./integrity-check.sh

# Deploy scripts to Pi (if it had to set up your SSH key first, run it again to deploy)
./push_to_pi.sh

# Connect to Pi for installation - uses established SSH connection
./connect_to_pi.sh
```

**What the scripts do for you:**
- Generate an SSH key and install it on the Pi (if key login is not working yet)
- Create the project folder on the Pi (`~/Repo/deathstar-pi-hole-setup/`)
- Copy the Pi-side files over rsync/SSH, set their permissions and verify them
- A drift check before anything on the Pi is overwritten (see below)
- Ping and SSH tests before anything runs. Both scripts ask for the Pi's address and user every time (Enter accepts the default, which comes from `.env`, else from `config.json` for the address; see [Configure Connection](#2-configure-connection)). They stop if no address is configured or the username ends up blank
- `./connect_to_pi.sh` asks whether you have pushed yet (anything but `y` stops it) and stops with a message if the project folder is missing on the Pi: push first

**Tip:** Both scripts ask for the Pi's address and user every time. With `DEATHSTAR_PI_HOST` and `DEATHSTAR_PI_USER` in `.env` those are the defaults, so you can just press Enter.

#### Drift Check

The Pi runs the scripts that `./push_to_pi.sh` copied there, so a hand edit on the Pi, or a Pi that is behind this repo, would otherwise go unnoticed. Before every push, `./push_to_pi.sh` compares the Pi's copy with this repo:

- **Behind / missing / retired files** (the repo is ahead) are expected and are simply updated or removed.
- **Changed on the Pi, different with no push record, or an extra file only on the Pi** blocks the push. You are asked to confirm, or you pass `--force` (quick mode stops instead of asking). If you go ahead, the files the push replaces or deletes are first saved under `backups/<UTC time>/` in the Pi directory.
- After a verified push it writes `MANIFEST.sha256` on the Pi. This is the record the next push compares against. Check it on the Pi with `cd ~/Repo/deathstar-pi-hole-setup && sha256sum -c --quiet MANIFEST.sha256`.
- Secrets and caches are never pushed, compared or deleted: `.env`, `*.key`, `*.pem`, `fing_api_key`, `*.log`, `__pycache__` and similar. They are skipped on the Pi before anything is hashed, so a file the SSH user cannot read (a root-owned `.env` with mode 600, say) never blocks a push, `--force` included.
- A symlink is compared like a file. One in this repo that points to no file stops the check with an error naming it; a broken one on the Pi is reported in a warning, counts as different, and a confirmed push (or `--force`) replaces it.

The first push to a Pi that was set up before this feature has no push record, so files that differ show as "differs" and need one confirmation (or `--force`). Later pushes are quiet when nothing drifted.

```bash
./push_to_pi.sh --check-drift   # report only; exit 0 in sync, 1 differs or nothing deployed, 2 cannot check
./integrity-check.sh --drift    # the same check as one category of the integrity report
```

### 4. Install on Raspberry Pi

`./connect_to_pi.sh` leaves you in the project folder on the Pi. Run the installer as your normal user (it refuses to run as root, and asks for your `sudo` password where it needs it):
```bash
cd ~/Repo/deathstar-pi-hole-setup   # only if you are not there already
sudo apt update && sudo apt install -y jq   # the scripts read their configuration with it
./setup.sh
```

After installing Docker and Ansible it asks a few questions (the Pi-hole admin password, and which monitoring pieces you want), and offers a reboot when Docker group access, Pi 5 memory cgroups or the hostname need activation. Setup checks after each relevant change and calls the guarded reboot path; if the reboot command fails, setup fails. A failed internet-pi playbook is not recorded as complete before its reboot attempt, so the next run retries it.

The installation is **resumable**: progress is recorded in `~/.deathstar_setup_state`, so after a reboot or an interruption you simply run `./setup.sh` again and it continues where it left off. `./setup.sh --status` shows where it is, and `./setup.sh --reset` forgets the progress and starts over.

The security services (see [Security Stack](#security-stack)) are installed after the monitoring stack is up. They are checked and completed on **every** `./setup.sh` run, not only the first, so re-running it never removes them and a Pi installed before they existed gets them on its next run. Docker's default log limits and the autologin offer also run every time, even when setup is otherwise complete. The rest of the system hardening follows once ([System Hardening](#system-hardening)).

## Available Commands

### Host Environment Commands

Run these from the repository root on your own computer.

| Command | Description |
|---------|-------------|
| `./push_to_pi.sh` | Deploy the Pi-side scripts (checks for drift first, asks before pushing) |
| `./push_to_pi.sh --quick` (`-q`) | Push without the preview and the confirmations. It still asks for the Pi's address and user (Enter takes the `.env` values). Stops on drift unless you add `--force` |
| `./push_to_pi.sh --force` | Replace files that were changed on the Pi without asking; the Pi's copies are kept under `backups/`. Combines with any mode |
| `./push_to_pi.sh --check-drift` | Compare the Pi's scripts with this repo and change nothing. Exit 0 in sync, 1 differs or nothing deployed, 2 could not check |
| `./push_to_pi.sh --status` | Show what is deployed on the Pi and the drift summary |
| `./push_to_pi.sh --ssh` (`-s`) | SSH straight into the deployed folder, no push |
| `./push_to_pi.sh --help` (`-h`) | Show the options. Any other `-` option is refused with exit 64. The first mode option wins |
| `./connect_to_pi.sh` | SSH into the deployed folder on the Pi after testing ping and key login |
| `./connect_to_pi.sh "<command>"` | Run one command in that folder, for example `./connect_to_pi.sh "./status.sh"` |
| `./connect_to_pi.sh --info` (`-i`) | Show the connection details and make no connection (it still asks for the Pi's address and user; Enter accepts the `.env` values). `--help` (`-h`) shows the usage |
| `./integrity-check.sh` | Check the scripts, configs, security-stack files, container versions and the unit tests before deployment (offline) |
| `./integrity-check.sh --skip-tests` | The same checks without the unit tests in `tests/`. Those take a few minutes (about five to six on a two-core machine, mostly the `swap` suite, which runs real Docker Compose when it is installed) |
| `./integrity-check.sh --drift` | Also compare the Pi's scripts with this repo (read-only, over SSH) |
| `./integrity-check.sh --urls` | Also check that the pinned ntopng package URLs resolve |
| `./integrity-check.sh --online` | `--drift` and `--urls` together |

`./integrity-check.sh` exits 0 when no check failed (warnings do not fail it), 1 when one did, and 64 for an unknown option. Its banner follows that status and what was left out: `NEEDS ATTENTION` when anything failed, `GOOD` when nothing failed but a warning (a check that could not run here, no ShellCheck for example) or `--skip-tests` means not everything was verified, and `EXCELLENT` only for a run with no failure and nothing skipped. It refuses to run as root and must be run from the repository root. `./connect_to_pi.sh` also refuses root.

### Pi Environment Commands

Run these on the Pi, in `~/Repo/deathstar-pi-hole-setup/`, as your normal user. `./setup.sh`, `./update.sh`, `./status.sh` and `./remove.sh` refuse to run as root, including `remove.sh`'s first run that only writes a plan. `./setup.sh`, `./update.sh` and `./remove.sh` also refuse to run on the [gatekeeper appliance](docs/pi/README.md#the-gatekeeper-appliance-gatekeeper) (they look for its API unit) and change nothing there. `./pi-audit.sh` does not: it reads what it can directly and calls `sudo -n` for the rest (it never waits for a password), so it also works from root's cron or under `sudo`. As root it looks for the Bridge and the Fing key under `/root`, unless `DS_AUDIT_BRIDGE_DIR` names your user's `network-dashboard` folder, and for netscan there too (`DS_AUDIT_NETSCAN_DIR`); it reads root's crontab, so run it as your user when the local AI and netscan checks matter.

| Command | Description |
|---------|-------------|
| `./setup.sh` | Install everything (resumable; every run also converges the security services and offers the console autologin removal). On an [encrypted root](#encrypted-root-and-remote-unlock) the whole run is guarded like `update.sh`'s, and no reboot happens before the boot files are verified |
| `./setup.sh --status` | Show the recorded setup state and the log file paths |
| `./setup.sh --reset` | Delete the state file (`~/.deathstar_setup_state`, which also holds the facts `remove.sh` reads: Raspberry Pi Connect and the previous boot target) and the saved answers (`~/.deathstar_config`), so the next run starts over (with `DRY_RUN=1` it only says what it would delete). Installed software is not removed. If the Pi-hole compose file already exists, setup tells the playbook not to enable Pi-hole, so a reset does not rewrite or silently re-enable that stack. On a Pi whose compose file defines the security services by hand, the next run still **skips** the playbook ([Security Stack](#security-stack) says why) |
| `./setup.sh --debug` | Show the debug messages on screen (the same as `DEBUG=true`; the debug *log file* is a separate switch, see [Logs](#logs)). Only one option is read per run; an unknown one is reported and ignored |
| `./setup.sh --help` | Show the options and the environment variables below |
| `./status.sh` | Check system status and health, including the security services. It reports and recommends and changes no service or configuration, but like `setup.sh`, `update.sh` and `remove.sh` it runs the Rich installer (see [Enhanced Terminal Output](#enhanced-terminal-output)). `-h` / `--help` shows the usage; any other option exits 1 |
| `./pi-audit.sh` | The read-only audit: vitals, containers, Pi-hole, monitoring, the security stack, the Fing agent, the Bridge, the optional local AI, Tor, netscan and image CVE scan, system hardening, disk encryption, Tailscale and OS updates |
| `./pi-audit.sh --security` | Only the security services, the Fing agent, the Bridge, the local AI, Tor, netscan and the image scan, the hardening and the disk encryption checks (what `./status.sh` runs). `--no-color` gives plain output. Exit 0 all passed, 1 warnings, 2 failures, 64 unknown option |
| `./update.sh` | Update everything and bring an older install forward. A menu: 1 Docker Compose method, 2 Ansible playbook method, 3 Cancel (see [Updating and the Migration](#updating-and-the-migration)). On an encrypted root it guards the initramfs |
| `./remove.sh` | Remove components: writes a plan file, and only acts on it after a confirmation phrase (see [What `remove.sh` Leaves Behind](#what-removesh-leaves-behind)). Exit 0 when everything selected was removed or restored, 1 when something was not (the run lists it). It never touches the disk encryption, and on an encrypted root its removal run is guarded like `update.sh`'s |

**Environment variables** (set them in front of the command, for example `DS_ENABLE_RPI_CONNECT=yes ./setup.sh`):

| Variable | Used by | Effect |
|----------|---------|--------|
| `DEBUG=true`, `VERBOSE=true` | `setup.sh` | Show the debug messages on screen (`--debug` sets `DEBUG`) |
| `DRY_RUN=1` | `setup.sh` | Previews the steps that check it (Docker log defaults, Pi 5 tuning, Connect, stack hardening, the security stack, Tailscale, the system hardening, the autologin offer, the mandatory reboots and `--reset`; the offer of a final reboot is skipped) and **records nothing** in the state file, so a real run afterwards starts from the same place and does what was only previewed. It is **not** a full dry run: the system update, packages, Docker and Ansible, the hostname, the playbook, the container deployment, PADD and the cleanup really run, it still asks its questions, and your answers are saved (`~/.deathstar_config`, and the Pi-hole password in `~/pi-hole/.env`). A failed playbook is not recorded as complete before the reboot attempt |
| `DS_ENABLE_RPI_CONNECT=yes\|no` | `setup.sh` | Raspberry Pi Connect stays off unless you say `yes`; `no` skips the question |
| `DS_REMOVE_AUTOLOGIN=yes\|no` | `setup.sh` | Answers the console autologin offer ahead of time |
| `DS_AUDIT_TAILNET_IGNORE` | `pi-audit.sh` | Comma-separated tailnet device names that may be offline without a warning, instead of the script's own list (`stormtrooper`) (on an encrypted root, offline devices tagged `tag:initramfs`, the unlock node, are expected anyway) |

`DEATHSTAR_PI_HOST` and `DEATHSTAR_PI_USER` are **not** set in front of the command. The host scripts read them from the git-ignored `.env` (see [Configure Connection](#2-configure-connection)): the address only from there, so `DEATHSTAR_PI_HOST=<address> ./push_to_pi.sh` changes nothing, while an exported `DEATHSTAR_PI_USER` is used when `.env` has no such line.

`NTFY_BIND_ADDRESS` is not an environment variable: it is a setting in `~/internet-monitoring/.env` (see [Security Stack](#security-stack)).

## Detailed Documentation

This README is the overview. What each script does step by step, what it needs, its exit statuses and how to undo what it did live in `docs/`. Where a document and a script ever disagree, the script is right and the document has a bug.

### Documentation Structure

| Environment | Scripts Covered | Documentation Link |
|-------------|-----------------|-------------------|
| **Host Environment** | Development & deployment tools | [`docs/host/README.md`](docs/host/README.md) |
| **Pi Environment** | Installation & management scripts | [`docs/pi/README.md`](docs/pi/README.md) |
| **Documentation Index** | Overview & navigation | [`docs/README.md`](docs/README.md) |

### Quick Links by Use Case

| Need Help With... | Go To Documentation |
|-------------------|-------------------|
| **Deploying the scripts to the Pi** | [Host Scripts: push_to_pi.sh](docs/host/README.md#push_to_pish) |
| **SSH connection issues** | [Host Scripts: connect_to_pi.sh](docs/host/README.md#connect_to_pish) |
| **Pre-deployment validation** | [Host Scripts: integrity-check.sh](docs/host/README.md#integrity-checksh) |
| **Pi-hole installation process** | [Pi Scripts: setup.sh](docs/pi/README.md#setupsh) |
| **System health monitoring** | [Pi Scripts: status.sh](docs/pi/README.md#statussh) and [pi-audit.sh](docs/pi/README.md#pi-auditsh) |
| **Updating services** | [Pi Scripts: update.sh](docs/pi/README.md#updatesh) |
| **Pinned images and the migration** | [Pi Scripts: Pinned images and the migration](docs/pi/README.md#pinned-images-and-the-migration) |
| **What the hardening changes, and how to undo it** | [Pi Scripts: System hardening](docs/pi/README.md#system-hardening) |
| **Removing installation** | [Pi Scripts: remove.sh](docs/pi/README.md#removesh) |
| **Configuration management** | [Host Scripts: config_loader.sh](docs/host/README.md#config_loadersh) |

**Tip**: Start with the [Documentation Index](docs/README.md) for an overview, then dive into environment-specific guides as needed.

## Configuration

### Host side: `config.json`

`config.json` in the repository root is read by the host scripts through `config_loader.sh`. It needs `jq`; without it the scripts fall back to built-in defaults. **Only some of its keys are read.** These are, and they are all that change what a script does:

| Keys | Effect |
|------|--------|
| `network.pi.default_ip` | The Pi's address, unless `DEATHSTAR_PI_HOST` is set in `.env` |
| `network.pi.ssh.connect_timeout` | How long the ping and the SSH connection attempts wait, in seconds |
| `directories.remote.base_path` | Where the scripts live on the Pi (`{user}` becomes the Pi user); default `/home/{user}/Repo/deathstar-pi-hole-setup/`; keep the trailing `/` |
| `deployment.rsync.options` | The rsync options `./push_to_pi.sh` uses |
| `security.file_permissions.script_permissions` | The mode `./push_to_pi.sh` gives the scripts on the Pi (`755`) |
| `display.colors.*`, `display.banners.*` | Terminal colours, and the titles and subtitles of the push and connect banners |
| `deployment.validation.host_scripts`, `deployment.validation.pi_scripts` | The script lists `./integrity-check.sh` checks (the Bridge's Python and shell files are in `pi_scripts`) |
| `deployment.rsync.files_to_sync`, `deployment.validation.required_files` | Only compared with the real deploy set by `./integrity-check.sh` (see below) |

The other keys in the file (`features.*`, `integrity_check.*`, `logging.*`, `dependencies.*`, `environment.*`, `network.pi.default_user`, `deployment.rsync.exclude_patterns`, and so on) are read by no script today, so changing them does nothing. They are still in the file; trust this table, not the file's own descriptions.

**The deploy set is computed from the tree, not read from the list.** `./push_to_pi.sh` and the drift check use everything under `deathstar-pi-hole-setup/` (apart from caches, logs, `.env` files and keys) plus `LICENSE`, including `pi-audit.sh`, `lib/security_stack.sh` and the security-stack assets under `stack/internet-monitoring/`. A new Pi-side file is therefore deployed without being listed anywhere. `bridge/` is not part of it: the Bridge is deployed by hand. `./integrity-check.sh` compares `files_to_sync` and `required_files` with that set: a real file nobody listed is a warning, and a listed file that does not exist is a failure.

### Pi side: `deathstar-pi-hole-setup/lib/config.json`

The Pi scripts read their own `deathstar-pi-hole-setup/lib/config.json` through `lib/config_loader.sh`: the hostname (`deathstar-core` by default; `remove.sh` renames the Pi back to `original_hostname`, `raspberrypi`), the paths below `$HOME` (the internet-pi clone is `~/Repo/internet-pi`), the ports `./status.sh` probes (Pi-hole 80, Grafana 3030, Prometheus 9090) and the log settings (see [Logs](#logs)). What you answer during `./setup.sh` (which components, the Shelly host and user; never a password) is kept in `~/.deathstar_config`, mode 600. Three keys in that file change nothing: `hardware.pi5_optimizations` (the Pi 5 tuning runs when `/proc/cpuinfo` says Raspberry Pi 5, whatever the switch says), `repositories.internet_pi.local_path` and `system.paths.home_dir`. The Pi scripts need `jq` and this file. Without either one, `./setup.sh`, `./update.sh`, `./status.sh` and `./remove.sh` say what is missing and stop with exit 1 before doing anything, so no script runs with empty paths and ports (`./status.sh --help` still shows the usage). None of them installs `jq` (`sudo apt install jq`), and `./push_to_pi.sh` puts a missing `lib/config.json` back. `pi-audit.sh` needs neither.

## Enhanced Terminal Output

Headers, section titles, status lines, check results, summaries and the disclaimers of `update.sh` and `remove.sh` are drawn by Python's [Rich](https://github.com/Textualize/rich) library through `deathstar-pi-hole-setup/lib/rich_helper.py` (the host scripts use that same file). Where Rich is missing, the scripts print the same information as plain coloured text, so nothing depends on it (with one exception on the Pi, below).

- **On your computer** the host scripts use Rich only if `python3 -c "import rich"` already works. They never install it.
- **On the Pi** `setup.sh`, `status.sh`, `update.sh` and `remove.sh` run a small installer (`lib/rich_installer.sh`): `status.sh` and `remove.sh` as they start, `setup.sh` and `update.sh` once their [unlock guard](#encrypted-root-and-remote-unlock) is in place (`update.sh` after its disclaimer). It installs Python 3 and pip with `sudo apt` when they are missing (on an encrypted root only under that guard), then installs or **upgrades** Rich with `pip3 install --break-system-packages`, on every run. If a Rich that is already installed cannot be upgraded, the script goes on with it. If Rich is missing and cannot be installed (no network, say), `status.sh`, `update.sh` and `remove.sh` carry on in plain text, but **`setup.sh` stops right there**: it runs with `set -e` and does not guard that call. The upgrade on every run is the one thing `./status.sh` does besides reading. `pi-audit.sh` does not use Rich.
- `rich_helper.py` also has table and progress-bar commands, but no script calls them today.


## Installation Components

`./setup.sh` installs and configures the following. Pi-hole and the monitoring stack come from the [internet-pi](https://github.com/geerlingguy/internet-pi) Ansible playbook, which setup clones to `~/Repo/internet-pi` and runs for you.

### Core Services (`~/pi-hole`)
- **Pi-hole** - Network-wide ad blocking DNS server, in Docker. Its web interface is `http://<pi-address>/admin` (port 80; 443 is published too), and DNS is on port 53
- **Pi-hole exporter** - Pi-hole metrics for Prometheus. It is defined in the Pi-hole stack, not the monitoring one, and is published on `127.0.0.1:9617` only
- **PADD** - Pi-hole's text dashboard: the release pinned in `lib/stack_versions.sh`, downloaded into the Pi-hole container and checked against its SHA-256 before it replaces the installed copy, with the `padd` and `padd-simple` aliases added to `~/.bashrc`. `./update.sh` (Docker Compose method) reinstalls the pinned release

The admin password is kept only in `~/pi-hole/.env` (mode 600); the compose file reads it from there.

### Monitoring Stack (`~/internet-monitoring`)
- **Grafana** - Web-based analytics and monitoring dashboards (port 3030)
- **Prometheus** - Time-series database and monitoring system (port 9090)
- **Node Exporter** (`nodeexp`) - System metrics collection, bound to `127.0.0.1:9100`
- **Blackbox and speedtest exporters** (`ping`, `speedtest`) - Ping and internet speed measurements; they publish nothing
- **Shelly plug, Starlink and AirGradient** - only if you choose them during setup, and set up by the internet-pi playbook rather than by this repo. The Shelly and Starlink exporters each get a folder of their own (`~/shelly-plug-prometheus`, `~/starlink-exporter`). For AirGradient, internet-pi's current playbook only adds a Prometheus scrape job and Grafana dashboards for your sensor and runs no container, although `./update.sh` still updates a `~/airgradient-prometheus` folder if one exists. **This repo does not pin any of them**: they are not in the version list, `./integrity-check.sh` does not look at them, and `./update.sh` runs `docker compose pull` and `up -d` in each folder that exists, so whatever that folder defines is what moves (internet-pi's Shelly image has a floating tag, its Starlink one a fixed tag). Nor are they contained like the services above: internet-pi's templates publish the Shelly exporter on port 9924 and the Starlink exporter on port 9451 on every interface. That comes from internet-pi's templates, not from a Pi that has them enabled; check yours with `docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'`

### Security Stack (added to the monitoring stack)
- **Unbound, Suricata, ntopng, Alertmanager and ntfy** - see [Security Stack](#security-stack)

### System Enhancements
- **Raspberry Pi 5 tuning** (Pi 5 only; applied after a reboot) - `cgroup_memory=1 cgroup_enable=memory` is appended to `cmdline.txt`, `gpu_mem=16` is set in `config.txt`, and the console (`multi-user.target`) becomes the boot target. Both boot files get a timestamped `.backup.<time>` copy first, and `./update.sh` makes one too before it adds a missing setting back. `./remove.sh` restores the copies made before setup (see [What `remove.sh` Leaves Behind](#what-removesh-leaves-behind)) and the previous boot target when known; otherwise it leaves the target unchanged. On an [encrypted root](#encrypted-root-and-remote-unlock) the copies are not put back, only setup's own settings are taken out
- **Hardening** - unattended security upgrades, fail2ban, a UFW firewall, SSH settings, sysctl settings, a persistent journal, Docker's default log limits, and an offer to remove the console autologin. All of it, with how to undo each piece, is under [System Hardening](#system-hardening)
- **Raspberry Pi Connect is opt-in** - a fresh install neither installs nor enables it (`DS_ENABLE_RPI_CONNECT=yes`, or a `y` at the prompt, turns it on); `./pi-audit.sh` reports its state
- **Tailscale** (optional) - see [Tailscale](#tailscale-optional)

## Security Stack

Five security services run in the `internet-monitoring` stack, next to Prometheus and Grafana. `./setup.sh` installs them, `./update.sh` keeps them current, `./status.sh` checks them (through `./pi-audit.sh`), and `./remove.sh` removes them together with the stack.

| Service | Role | Listens on |
|---|---|---|
| Unbound (distroless image: no shell in it) | Local recursive DNS resolver with DNSSEC | No host port (Docker network only; Pi-hole reaches it at `unbound#5335`) |
| Suricata (host network) | Intrusion detection (IDS only, never inline) | No port |
| ntopng (built on the Pi) | Traffic and flow view | `127.0.0.1:3000` |
| Alertmanager | Routes Prometheus alerts | `127.0.0.1:9093` |
| ntfy | Push notifications, topic `deathstar-alerts` | The Pi's tailnet address, port `8085` (no login; see below) |

### Pinned images

The twelve services in the table below are pinned, and the versions are written down **once**: in [`deathstar-pi-hole-setup/lib/stack_versions.sh`](deathstar-pi-hole-setup/lib/stack_versions.sh). The Pi scripts read that list, and `./integrity-check.sh` fails when the compose template or this table disagrees with it. The table below is a copy of the list, generated from it. After a version bump, regenerate it with `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table` and paste the output between the two markers. The same file pins the two tools installed outside the compose stacks: Ansible (`DS_ANSIBLE_VERSION`, installed into its virtual environment; its collections are the ones it bundles) and PADD (`DS_PADD_VERSION` and its SHA-256), and `./integrity-check.sh` fails when a Pi script installs either another way. **Not pinned by this repo:** Docker Engine and Tailscale (their own install scripts), the `debian:trixie-slim` base of the ntopng build, the Fing agent (`fing/fing-agent:latest`: this repo does not install it, and only pulls its image on update), the optional Shelly, Starlink and AirGradient pieces, Fastfetch (the latest release), Rich and pip (the newest from PyPI) and the internet-pi clone (`git pull`). The migration and `./integrity-check.sh` leave the containers among these alone, and `./update.sh` (Docker Compose method) pulls and restarts the optional exporters whose folder exists (see [Monitoring Stack](#monitoring-stack-internet-monitoring) for where they listen).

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
| `ntfy` | `binwiederhier/ntfy:v2.39.0` |
| `unbound` | `klutchell/unbound:1.26.3` |
| `suricata` | `jasonish/suricata:8.0.9` |
| `speedtest` | `miguelndecarvalho/speedtest-exporter:latest@sha256:f1064d49124c7fc45faabb87c6c876a2fd04e92b3dc14d4b871301217ba30fed` |
| `ntopng` | `ntopng-arm64:7.1` |

<!-- stack-versions:end -->

`ntopng` is an image built on the Pi, not pulled. The speedtest exporter is abandoned upstream; its tag stays `latest` but is pinned by digest so it cannot change under the house, and swapping it for its maintained successor (which renames the metrics the Grafana panels use) is a separate decision.

The twelve services in the table carry a log cap of 3 files of 10 MB. The exporters are contained: `ping` and `speedtest` publish nothing, `nodeexp` and `pihole-exporter` bind `127.0.0.1`. Prometheus (9090), Grafana (3030) and Pi-hole (53, 80, 443) are left published on every interface. `./update.sh` brings an older install forward to these versions and layouts. That includes a compose file still on the pins this table replaced on 2026-12-23 (Pi-hole, Grafana and ntfy): they are listed in `DS_RETIRED_IMAGES`, so an image written exactly that way is moved, even if you chose it yourself. Any other exact tag its migration finds in a compose file is kept: the run reports it as not a tag this repo knows, and you change that `image:` line yourself. A security service declared only in the generated override follows the list (Unbound only by its checked move). See [Updating and the Migration](#updating-and-the-migration).

How it works:
- **Added next to the playbook's file, never inside it.** internet-pi rewrites `~/internet-monitoring/docker-compose.yml` on every playbook run, so a security service that file lacks is described in `~/internet-monitoring/docker-compose.override.yml` (it starts with a `Generated by deathstar-pi-hole-setup` marker; a file without that marker is never touched). A service the main file already defines is never added to the override or replaced there. The one exception is the migration, which moves a *known-old* definition forward ([what it changes](#what-the-migration-changes)) and nothing else: anything that matches no known pattern is reported and left alone, volumes are never renamed, and Unbound's own definition is only edited inside its checked move. The live Pi's main file defines all ten monitoring services by hand and has no override at all; that layout is recognised as it is. Because the playbook would replace such a file with its own template (which has none of these services) and the override would then be rebuilt from this repo's template, with ntfy on a new volume name, **the playbook is refused** when the main file defines Unbound, Suricata, ntopng, Alertmanager or ntfy by hand, cannot be read, or cannot be read well enough to tell (Docker Compose cannot render it and it uses quoted names, one-line `services:` or `include:`): the `./update.sh` method menu asks again, and `./setup.sh` skips that step and carries on. Use the Docker Compose method, which updates the same stack in place. See [Updating and the Migration](#updating-and-the-migration).
- **Safe to re-run, with four narrow exceptions.** Config files (`unbound/custom.conf.d/deathstar.conf` with its `ROLLBACK.txt`, `alertmanager/alertmanager.yml`, `ntfy/server.yml`, the ntopng `Dockerfile` and `entrypoint.sh`, and `suricata/rotate-suricata-logs.sh`) are only created when missing and otherwise kept, so your edits survive. The exceptions: the old `mvance`-era `unbound/ROLLBACK.txt` is replaced by the notes for the new image (the old text stays as `ROLLBACK.txt.pre-klutchell`); a service the base compose file defines by hand is rewritten when, and only when, it is in a known-old shape (the migration and the Unbound move below, each with a backup); a Suricata rotation script that is byte for byte an earlier shipped version is replaced by the current one (after a backup); and a Suricata rotation script of yours that leaves out `stats.log` gets it added (after a `.bak.<timestamp>` copy, and not at all if the result fails `bash -n`) and is made executable. Running `./setup.sh` again only adds what is missing; a second `./update.sh` is **not** a no-op (see [Updating and the Migration](#updating-and-the-migration)).
- **ntopng is built, never pulled.** There is no registry image. The build downloads pinned ntopng packages for Debian 13 (trixie, arm64) from `https://packages.ntop.org/apt/trixie_pi`. A `.deb` already in `~/internet-monitoring/ntopng/`, or committed under `deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/`, is used instead of downloading. Check that the pinned URLs resolve with `./integrity-check.sh --urls`. An update rebuilds it only when what it is built from changed (the files in `~/internet-monitoring/ntopng/`, its `build:` definition or the base image at the registry, recorded in `~/internet-monitoring/ntopng.build-inputs`) or its image is gone. Only a build that fetched the base image anew (an update's) is recorded, so the update after setup's first build builds it once more. A definition built any other way (another `context` or `dockerfile`, or more build settings) is built on every update, because what changed in it cannot be told.
- **Unbound** replaces the abandoned `mvance/unbound-rpi` image. Its settings are `unbound/custom.conf.d/deathstar.conf`, mounted at `/etc/unbound/custom.conf.d` (the image's own config supplies the root hints and the DNSSEC trust anchor). It ships with `tcp-idle-timeout: 300000` and `incoming-num-tcp: 100`; Unbound caps the idle timeout at 120000 ms (2 minutes), so 120000 is what applies, and that is the value the audit wants. Unbound publishes no port on the Pi: ask it from inside its container, `docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 cloudflare.com A` (the port goes before the server). `./update.sh` runs the image's `unbound-checkconf` directly (there is no shell) before it restarts or recreates Unbound, and leaves Unbound as it is when that cannot run: an `unbound-checkconf` on the Pi itself can find fault but never stands in for it.
- **ntfy has no login, so it is published on the Pi's tailnet address only** (`NTFY_BIND_ADDRESS` in `~/internet-monitoring/.env`). Setup offers Tailscale before installing the security stack, so an opted-in Tailscale address is available when the ntfy address is written. If Tailscale has no address, it falls back to `127.0.0.1` with a warning; setup never overwrites an address you set. Details: [docs/pi/README.md](docs/pi/README.md#alerts-prometheus-alertmanager-and-ntfy).
- **Pi-hole is not switched to Unbound for you.** Pi-hole looks an upstream's hostname up once, when it starts, so a recreated Unbound could leave it pointing at a stale address. To opt in: `docker exec pihole pihole-FTL --config dns.upstreams '["unbound#5335"]'`, and run `docker restart pihole` whenever Unbound is recreated (`./update.sh` does that itself when it moves Unbound to the new image). Until you do, `./status.sh` shows a warning for it.
- **ntopng sees only what reaches the Pi** (traffic to and from it, plus broadcasts). It is not a whole-network view, and this project does not set up port mirroring or make the Pi your gateway. Its web UI listens on the Pi only: `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`, then open `http://127.0.0.1:3000` and set the admin password at first login. No firewall rule is created for port 3000, and `./update.sh` removes a stale one that opens only that port (a list or range that still opens it is left alone and reported as a problem).
- **Suricata is kept up by two cron jobs**, installed by `./setup.sh` and `./update.sh` when you have none: rule updates (`suricata-update`, then a rule reload) at 04:00 and log rotation every 6 hours (`30 */6 * * *`: `eve.json`, `fast.log`, `suricata.log` and `stats.log`, 28 gzipped archives of each, a week). The daily rotation job an earlier version installed is moved to the new schedule. A job of your own wins and is never duplicated. [docs/pi/README.md](docs/pi/README.md#suricata-upkeep) has the details. The live Pi's Suricata was also re-pulled on 2026-12-24 when `8.0.9` was re-published under the same tag (the old image kept under a rollback tag, same configuration, 53,820 rules); the pin here is unchanged

### Outside this repo: Fing, the Death Star Bridge, Tor, local AI and netscan

These run on the live Pi, and **no script in this repo installs, configures or owns them**, with one exception: once you have deployed the [image CVE monitoring](#image-cve-monitoring) by hand, `./setup.sh` and `./update.sh` schedule its two cron jobs (and `./remove.sh` takes those out with the monitoring stack). They show up here because `./pi-audit.sh` (and so `./status.sh`) checks them read-only, because the firewall reset in `./setup.sh` must not take their ports away, and because removal and updates must not touch them. The details, with a rebuild outline for the local AI, are in [docs/pi/README.md](docs/pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan).

- **Fing agent** - container `FingAgent`, image `fing/fing-agent:latest`, local API on `127.0.0.1:49090`. This repo holds no `docker run` for it. `./update.sh` pulls a newer image and tells you to recreate the container yourself; `./remove.sh` leaves it alone (only its "remove Docker completely" option takes every container with it). The agent's registration with your Fing account and its API key are yours: the key sits in `~/network-dashboard/fing_api_key` (keep it mode 600), and the audit only ever sends it on stdin to the local API to count devices, so it is in no command line, no process list and no output.
- **Death Star Bridge** - the Pi's own control panel, in `~/network-dashboard/app.py`, with tabs for devices, Cast, traffic, security, versions (which flags high-priority security updates), Reactor Core (a chat with the local model, plus fixed read-only commands) and The Eye (camera object detection), and a [Cleanup](docs/pi/README.md#cleanup) card on the Overview tab that clears logs and caches after you confirm. Cleanup keeps Pi-hole's query history, recent Suricata archives and the folders of live ssh and tmux sessions. The separate *Flush Pi-hole logs* admin button does delete the last 24 hours of queries, and says so. It uses passkey login over HTTPS on port 8443 with a private CA (the CA key stays on the Pi); a passkey store it cannot read keeps enrollment closed. Each connection does its TLS handshake on its own, within 10 seconds, so one stalled client cannot lock the others out. Plain HTTP on the LAN (port 8080) serves only the announcement MP3 the speakers fetch and answers 403 for everything else; localhost skips the login, because the Pi's own scripts and speaker routines use it there. **Its source is in [`bridge/`](bridge/README.md)**, byte for byte as it ran on 2026-12-25. Its look is a Fluent dark theme in pitch black with red buttons, Death Star icons and favicon, and a Sith-red Reactor Core and Eye; the Overview shows a DNS Health panel and the Pi's vitals (memory and free disk, CPU clock, and whether it is throttled right now), a Gatekeeper tab shows the appliance below (**NOT CONFIGURED** until you give it an address and token), and the Security tab lists image CVEs as cards. Opening the Cast tab or picking a speaker connects to nothing, so no speaker chimes until you press a control. The owner's LAN addresses and Cast device UUID are not in it: they are read from [`local_config.json`](docs/pi/README.md#local-configuration-local_configjson), which stays on the Pi (the repository has only a placeholder example). There is no installer: a change is deployed by copying reviewed files by hand, with a dated backup to roll back to. `./remove.sh` leaves it alone. What `./pi-audit.sh` checks: that it answers, that exactly one copy runs and was started by its full path (the cron watchdog cannot see a relative-path copy and starts another), the certificate's expiry, that plain HTTP blocks the UI on the LAN but serves the announcement, that the login redirects to the passkey page, enrollment is closed and the passkey store is readable, the CA key's mode, the Cleanup files and the firewall rule. It never reads the Bridge's tokens, credentials or sessions, and never calls Cleanup.
- **Tor SOCKS proxy** (port 9050) - a client only, reachable from the Pi itself and the tailnet, never port-forwarded. It is set up separately; the only things this repo does for it are keep its firewall rule across the reset and check that it is running, bound only to those two and not a relay (`torrc` and everything it `%include`s).
- **Local AI** (optional) - Ollama on `127.0.0.1:11434` only, with one model (`qwen3:4b-instruct-2507-q4_K_M`) for Reactor Core's chat and the security classifier (which may only upgrade a pattern result, with a quoted sentence), The Eye's YOLO11n and Florence-2 model files, and a cron watchdog that unloads idle models after about 2 minutes. Both model calls use two CPU threads (a warm chat answer in about 4 seconds on the live Pi). The audit checks all of it that is there.
- **netscan** (optional) - the owner's scripts in `~/netscan/`: a nightly network scan, Suricata rule updates and log rotation, run from cron. The audit checks that the scan is scheduled and that its last result is at most 2 days old.
- **Gatekeeper appliance** (optional) - a second Pi 5, **not this one**, built by hand. It serves the [unlock page](docs/pi/README.md#the-unlock-page) for this Pi's encrypted root at `https://unlock.empire:8443/`: a hologram Death Star, a passkey field that is never autofilled or stored, the core's UP, WAITING or DOWN state, a hyperspace warp on to the Bridge once it is up, and a Death Star favicon; only the owner's enrolled devices are answered, 5 attempts per 10 minutes. It also serves a read-only status API on port 8787 (bearer token, LAN and tailnet sources only, it never acts) that the Bridge's Gatekeeper tab reads. Both sources are in [`gatekeeper/`](gatekeeper/README.md). No script here installs it; the audit checks only the tab and its module on this Pi, never the appliance. A deliberate test reboot unlocked from the page is still to be done. [How it works, the SD card trade-off and its gaps](docs/pi/README.md#the-gatekeeper-appliance-gatekeeper).
- <a id="image-cve-monitoring"></a>**Image CVE monitoring** (optional) - [`bridge/image_monitor.py`](bridge/image_monitor.py), copied by hand to `~/image-scan/` with Syft 1.58.0 and Grype 0.124.0 (checksum-verified) in `~/image-scan/bin/`. Monday to Saturday at 05:23 it rescans, and on Sunday at 05:43 it rebuilds the image inventories (SBOMs), for every running, cron, rollback, base and unused image, and checks upstream. It pulls, builds and restarts nothing (for an ntopng without version labels it creates a temporary, never-started container to read its package versions, then removes it). Its two reports in the Bridge's folder feed the Versions and Security tabs and the audit, where anything unproven (a missing or old scan, a re-pushed tag, a failed registry check, a browser behind Mozilla) is **unknown**, never all-clear; a scan counts only for the image it scanned, so a rebuilt image and the Versions header's totals read unknown until a rescan; a run that cannot list Docker keeps the earlier reports and marks them (the Bridge has [known gaps](docs/pi/README.md#image-cve-monitoring) here). Its state stays on the Pi and is git-ignored. [Deploying and checking it](docs/pi/README.md#image-cve-monitoring).
- **Firewall rules for them.** When `./setup.sh` rebuilds the firewall it puts back, exactly as written, the rules that exist for the Bridge (8443 and 8080), Tor (9050) and the Fing agent (44444), and it never creates one: a fresh Pi gets none of these ports opened. A rule is kept only when every port it names is one of those four. A range (`8000:8100`) or a rule that mixes one of them with other ports is not replayed; the end-of-run report names the kept port it reaches (an allow *opened* it, a deny *blocked* it), with the command to add the rule back. A kept rule that `ufw` refuses to take back is reported once, saved in `~/.deathstar-backups/ufw-pending.txt` and tried again by the next `./setup.sh`; until it goes in (or you delete its line from that file to give it up) setup stops at the firewall step with exit 1 instead of recording the hardening as done.

Also yours, and not set up by any script: **passwordless sudo** (no script here creates or edits a sudoers rule; if you want one, make it by hand - see [Passwordless sudo](docs/pi/README.md#passwordless-sudo) for the reasoning and the autologin caveat) and **disk encryption** (nothing here sets it up or changes it; an encrypted root you set up by hand is [audited and protected](#encrypted-root-and-remote-unlock)). The audit only reports on both: it reads the sudoers files, when it can, to say whether such a rule exists, and it fails when a console autologin is on.

## Router Configuration (Final Setup Step)

**Important**: After the Pi-hole installation, once `./status.sh` shows it answering, point your router at it. Until you do, nothing on the network uses the Pi-hole and nothing is blocked. Router menus differ from model to model: the steps below are generic guidance, not something this repo tests or automates (no script touches your router).

**And remember what that makes the Pi: the house's DNS server.** While it is off, rebooting or mid-update, a device that only knows the Pi cannot resolve names. `./update.sh` waits for Pi-hole to answer DNS again after updating it and says so when it does not, and the Unbound move puts the old resolver back if DNS does not come up. But the reboot a run offers at the end, and any power cut, are still a gap: do those when nobody needs the internet, and keep the way back (see [If internet stops working](#troubleshooting-router-configuration)) at hand. On a Pi with an [encrypted root](#encrypted-root-and-remote-unlock) every reboot and power cut also waits for you to unlock it, and DNS is down until you do.

### Required Router Settings

To enable network-wide ad blocking, configure your router's DNS settings to point to your Pi-hole:

#### Primary DNS Configuration
1. **Router DNS Settings**: Set your router's DNS servers to your Pi-hole IP address
   ```
   Primary DNS: <your-pi-ip>    (Your Pi's IP address)
   Secondary DNS: <your-pi-ip>  (The same address again: a public secondary would answer some of the time, and those queries skip Pi-hole's blocking)
   ```

#### DHCP DNS Configuration
2. **DHCP DNS Settings**: Configure DHCP to distribute the Pi-hole IP as the DNS server to all network devices
   ```
   Primary DHCP DNS: <your-pi-ip>    (Your Pi's IP address)
   Secondary DHCP DNS: <your-pi-ip>  (Your Pi's IP address)
   ```

### Configuration Steps by Router Type

#### Most Home Routers
1. Access your router's admin panel (usually `192.168.1.1` or `192.168.0.1`)
2. Navigate to **Network Settings** > **DNS** or **Internet Settings**
3. Change **Primary DNS** to your Pi-hole IP address
4. Navigate to **DHCP Settings** or **LAN Settings**
5. Set **DHCP DNS Server** to your Pi-hole IP address
6. **Save/Apply** settings and **restart** your router

#### Advanced Router Features
These are generic notes; whether they apply depends on your router.
- **DNS over HTTPS (DoH) on the router or on a device**: turn it off, because it sends queries straight to a public resolver and skips Pi-hole
- **DNS rebind protection**: some routers drop answers that point at private addresses, which breaks local names; if that happens, add an exception for your local domain or turn it off
- **Custom DNS per device**: Some routers allow per-device DNS configuration

### Verification Steps

After configuring your router, verify the setup is working:

#### 1. Check DNS Resolution
```bash
# From any device on your network
nslookup doubleclick.net
# A blocked name answers 0.0.0.0 or similar (if it is on your blocklists)

nslookup google.com
# Should return actual IP address (allowed)
```

#### 2. Verify Pi-hole Usage
- On the Pi, `./status.sh` checks that Pi-hole answers DNS on the Pi itself (`nslookup google.com localhost`)
- In the Pi-hole admin (`http://<your-pi-ip>/admin`), open **Query Log**: queries from your devices should appear, with their addresses

#### 3. Test Device Connectivity
- Browse the web from different devices
- Check that ads are blocked on websites
- Verify internet connectivity is maintained

### Important Notes

- **Backup Current Settings**: Before making changes, note your current router DNS settings; they are your way back
- **Pi-hole's own upstream**: Pi-hole forwards the queries it does not block to its upstream, which you choose in its admin (Settings > DNS). No script here sets it, and none switches it to the Unbound this repo installs (see [Security Stack](#security-stack))
- **Consistent Ad Blocking**: Using Pi-hole for both primary and secondary sends every query through the filter; the price is no DNS while the Pi is down
- **Device-Specific DNS**: Some devices may have manual DNS settings that override DHCP
- **When devices notice**: They take a new DNS server when their DHCP lease renews. To switch one now, reconnect it (Wi-Fi off and on) or renew its lease; some routers also need a restart before they hand the new setting out

### Troubleshooting Router Configuration

**If ad blocking isn't working:**
1. Verify Pi-hole is running: `./status.sh`
2. Check if devices are using Pi-hole: Pi-hole admin > Query Log
3. Confirm router DNS settings are saved and applied
4. Restart router and wait for full boot
5. Check individual device DNS settings (a manual DNS entry, a DoH or "Private DNS" setting, or an IPv6 DNS server handed out by the router can each skip Pi-hole)

**If internet stops working:**
1. Verify Pi-hole services are running: `./status.sh` (or `docker ps` on the Pi). An [encrypted](#encrypted-root-and-remote-unlock) Pi that rebooted or lost power runs nothing until you unlock it
2. Check Pi-hole's upstream in the admin panel (Settings > DNS). If it points at Unbound and Unbound is down (`./pi-audit.sh` says), point it back at a public resolver while you fix Unbound
3. Temporarily set router DNS back to ISP defaults (this is why you noted them)
4. Ensure Pi has stable network connection

## Monitoring and Diagnostics

### Status Monitoring

`./status.sh` reports on the Pi and recommends fixes. It changes no service or configuration (apart from the Rich installer, see [Enhanced Terminal Output](#enhanced-terminal-output)), and its exit status says nothing about health (it exits `1` only for an unknown option, when run as root, or when its configuration cannot be loaded: no `jq` or `lib/config.json`); for a status you can script, use `./pi-audit.sh` below.

The verdict uses the real Grafana and Prometheus container names and setup's `inventory` path. It reports `FULLY OPERATIONAL` only when all expected components are present and no issue was found.

```bash
./status.sh
```

**What it reports, in order:**
- Installed tools (Git, Curl, Wget, DNS utilities, Python 3, pip, and Htop and Iotop on a Pi 5)
- System configuration (hostname, Pi 5 cgroups and GPU memory, Docker group, the PADD alias, the Ansible configs)
- Docker services (whether Pi-hole, Grafana, Prometheus and the exporters run, whether the first three answer, and Pi-hole's image)
- System health (hardware, RAM, load, memory, disk, CPU temperature, internet access, DNS resolution)
- Network services (the Pi-hole, Grafana and Prometheus ports and web pages, and DNS through the local Pi-hole)
- Passwords, Pi-hole configuration and Tailscale (the read-only stack-hardening checks)
- **The security stack, the Fing agent, the Death Star Bridge, local AI, Tor, netscan, the image CVE scan, system hardening and disk encryption**, taken from `./pi-audit.sh --security`
- Log analysis (journal errors in the last hour, and error counts for the Pi-hole, Grafana and Prometheus containers)
- Where to reach everything, and recommendations

### Security Audit

`status.sh` gets the security-stack, Fing, Bridge, local AI, Tor, netscan, image-scan, hardening and encryption results from `pi-audit.sh`. That script is **read-only**: it restarts nothing and changes no configuration, firewall or file. The only thing it writes is a temporary, private unpack of the boot initramfs on an encrypted root, removed before the check ends. Run it on its own when you want just those checks, or from cron:

```bash
./pi-audit.sh               # everything: Pi vitals (temperature, throttling, disk, memory, load, NVMe,
                            # EEPROM), containers, Pi-hole, Prometheus/Grafana, security services,
                            # Fing agent, Bridge, local AI, Tor, netscan, image CVE scan, system
                            # hardening, disk encryption, Tailscale, OS updates
./pi-audit.sh --security    # only the security services, the Fing agent, the Bridge, local AI, Tor,
                            # netscan, the image CVE scan, the system-hardening and disk encryption checks
./pi-audit.sh --no-color    # either of the above without colour (what ./status.sh asks for)
```

Each line is `[PASS]`, `[WARN]`, `[FAIL]` or `[INFO]`, and a `[FIX]` line names the command that resolves the line above it (every failure has one; a few warnings do not, see [Troubleshooting](#troubleshooting)). The exit status is `0` when everything passed, `1` for warnings, `2` for failures and `64` for bad usage; `-h` or `--help` prints the usage. The system-hardening checks cover the persistent journal, console autologin (a **failure** when present, louder next to a passwordless sudo rule), Raspberry Pi Connect's state, a stale firewall rule for port 3000, SSH X11 forwarding and ModemManager. The disk encryption checks are listed under [Encrypted Root and Remote Unlock](#encrypted-root-and-remote-unlock); on a machine without an encrypted root they are one note. A Prometheus target that is down is a failure; if none of them has ever been scraped, that is only a note while Prometheus has been up for under ten minutes (it has just started) and a warning after that, so a Prometheus that never begins scraping does not stay quiet. The EEPROM check only reports whether an update is available; applying one is yours to do. The local-AI, Tor, netscan and image-scan parts are optional: what is not there is one `[INFO]` line (`... not found - optional, so its absence is not a problem`) and counts for nothing, what is there is judged ([what is checked](docs/pi/README.md#what-it-checks)). The Bridge's firewall check accepts port 8443 on its own, in a list (`8443,8080/tcp`) or in a range. Pi-hole blocking is shown as information only: it is your own switch. The repo's copy lives in `~/Repo/deathstar-pi-hole-setup/`. None of the scripts touches a `~/pi-audit.sh` you already run from cron, so that one stays as it is.

**A standalone copy of the audit is two files.** To run it from somewhere else, copy `pi-audit.sh` and also `lib/boot_unlock.sh`, into a `lib/` folder next to the script (`./push_to_pi.sh` deploys both). The script alone still runs, but skips the disk encryption checks: a warning when `/etc/crypttab` has entries, otherwise one note. On an encrypted root a full run then also warns that the unlock node is offline: without the library it cannot recognise that node.

### Where Everything Listens

| What | Address | Published on |
|---|---|---|
| Pi-hole admin | `http://<pi-address>/admin` (port 80; 443 is published too) | every interface |
| Pi-hole DNS | port 53, TCP and UDP | every interface |
| Grafana | `http://<pi-address>:3030` | every interface |
| Prometheus | `http://<pi-address>:9090` | every interface |
| Alertmanager | `http://127.0.0.1:9093` | the Pi only |
| ntopng | `http://127.0.0.1:3000` (from your computer: `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`) | the Pi only |
| ntfy | `http://<the Pi's tailnet address>:8085`, topic `deathstar-alerts` | the tailnet address only (`127.0.0.1` when the Pi has no tailnet address) |
| pihole-exporter, node exporter | `127.0.0.1:9617`, `127.0.0.1:9100` | the Pi only |
| Shelly and Starlink exporters (optional, set up by internet-pi, not by this repo) | ports `9924` and `9451`, from internet-pi's templates (not checked on a Pi that has them) | every interface, per those templates |
| Unbound | `unbound#5335`, inside Docker | no host port |
| Death Star Bridge (set up by hand) | `https://<pi-address>:8443` (private CA); plain `http://<pi-address>:8080` serves the LAN only the Cast announcement | not managed here |
| Gatekeeper status API (set up by hand, on the gatekeeper appliance, not this Pi) | port 8787, bearer token | the LAN and the tailnet |
| Gatekeeper unlock page (set up by hand, on the gatekeeper appliance) | `https://unlock.empire:8443/` (the Bridge's CA; the appliance's address when the core is down) | enrolled devices only, over the LAN or the tailnet |
| Ollama (optional, set up by hand) | `127.0.0.1:11434` | the Pi only |
| Tor SOCKS proxy (optional, set up by hand) | port 9050 on `127.0.0.1` and the tailnet address | the Pi and the tailnet only |
| Dropbear in the initramfs ([encrypted root](#encrypted-root-and-remote-unlock), set up by hand) | SSH, port 22, on the unlock node's tailnet address | only while the Pi waits to be unlocked |

"Every interface" is how Docker publishes those ports (`9090:9090`, `3030:3000`, `80:80`, ...); this repo leaves them that way. Docker opens a published port through its own firewall rules, ahead of the chains UFW uses, so UFW does not filter the Docker-published ports in this table, which is every row except ntopng's (host networking), the Bridge's, the gatekeeper appliance's two, Ollama's, Tor's and Dropbear's (not Docker) and Unbound's (no host port) (Docker's documentation, "Docker and ufw", says the same): the rules `setup.sh` creates matter for SSH and for anything Docker does not publish. This repo adds no `DOCKER-USER` rules and no login in front of Prometheus; it relies on the Pi sitting behind your router's NAT.

## Secrets and Private Settings

This is a public repository, so it is meant to hold no secrets and none of your own network's details. Know what it does hold: `config.json` ships the owner's own lab address as the Pi's default (`network.pi.default_ip`), and the ntfy template (`docker-compose.security.yml`, and the docs that describe it) carries the owner's tailnet address as the fallback for `NTFY_BIND_ADDRESS`, which only applies when that setting is missing from the Pi's `.env` (`./setup.sh` fills it in). Neither is a secret, but both are real addresses: **do not add yours**, keep them in `.env` or on the Pi. The Bridge source in `bridge/` also writes down the live Pi's local host names (`*.empire`, `deathstar.core`), its user (`r2-d2`), its printer model, the room its default speaker is in and its owner's first name; it holds no secret, and its LAN addresses, Cast device UUID and the gatekeeper API's URL and token stay in the untracked `local_config.json`. The gatekeeper API's unit and the unlock page's in `gatekeeper/` name the user they run as on that appliance, and the unlock page names the Bridge address it goes on to; the docs name its DNS names (`unlock.empire`, `gatekeeper.gate`); the machines' addresses stay in the appliance's untracked `local_config.json`. On the Pi, passwords are kept out of the config files, with one short exception (Grafana's first-start password, below):

| Service | Where its password lives | Notes |
|---|---|---|
| Pi-hole and pihole-exporter | `~/pi-hole/.env` (mode 600) | Compose file reads `${PIHOLE_PASSWORD}` |
| Grafana | Grafana's own database (hashed) | Written to `config.monitoring` and `config.yml` for its first start only, then deleted from both |
| Shelly plug exporter | `~/shelly-plug-prometheus/.env` (mode 600) | Compose file reads `${SHELLY_HTTP_PASSWORD}` |
| ntopng | Its own data volume | You set the admin password at first login; nothing is stored in this repo |
| Prometheus, node exporter, blackbox, speedtest, AirGradient, Starlink, Unbound, Suricata, Alertmanager, ntfy | - | No credentials |
| Tailscale | Tailscale's own node state on the Pi, and the admin console | Browser login; the scripts never ask for or store an auth key |

| Other private item | Where it lives | Committed? |
|---|---|---|
| internet-pi `config.yml` | `~/Repo/internet-pi/` on the Pi (mode 600; no passwords apart from Grafana's first-start one, which is removed after Grafana has started) | Never |
| Your Pi's address and username | `.env` in this repo folder (git-ignored, see `.env.example`) | Never |
| Fing API key | `~/network-dashboard/fing_api_key` on the Pi (mode 600) | Never. It is git-ignored, flagged by `./integrity-check.sh`, and never pushed by `./push_to_pi.sh` |
| Death Star Bridge CA key | `~/network-dashboard/ca/ca.key` on the Pi (mode 600) | Never. It does not leave the Pi, and `*.key` and `*.pem` are git-ignored and never pushed |
| Death Star Bridge login, server key and ntopng password | `~/network-dashboard/` on the Pi: passkey credentials, sessions, the backdoor token, the server certificate and key, `ntopng_password` | Never. `bridge/` is git-ignored except its source files, its README and the example config |
| Death Star Bridge LAN addresses, Cast device UUID, gatekeeper API URL and token | `~/network-dashboard/local_config.json` on the Pi (mode 600) | Never. `bridge/local_config.json` is git-ignored, and `./integrity-check.sh` fails if it is committed anyway |
| Gatekeeper API token | `~/gatekeeper-api/token` on the appliance (mode 600) | Never. `gatekeeper/` is git-ignored except its source and README, and `./integrity-check.sh` fails if a `gatekeeper/token` file is committed anyway |
| Gatekeeper unlock page's machine addresses, TLS certificate and key, SSH unlock key and pinned initramfs host key | `~/unlock/` and `~/.ssh/` on the appliance | Never. Git-ignored, and `./integrity-check.sh` fails if such a file is committed anyway. The unlock passphrase is stored nowhere: the page holds it in memory only |
| Image scan state (manifest, scan summary, SBOMs, Grype database, syft and grype binaries) | `~/network-dashboard/` and `~/image-scan/` on the Pi | Never. git-ignored |

`./setup.sh` (right after the playbook) and `./update.sh` also keep the Pi-hole
stack hardened: DNS listening mode `all` (so devices on a VPN such as Tailscale can
use it), no DHCP port, pihole-exporter's port bound to `127.0.0.1` (Prometheus reads
it over the Docker network), and `pihole_enable: false` in internet-pi's `config.yml`
so `update.sh`'s playbook run does not overwrite `~/pi-hole/docker-compose.yml` (a
`./setup.sh` after `--reset` can). The Pi-hole
scrape job is kept in `prometheus_extra_scrape_configs` so Pi-hole metrics
survive a playbook run, and the template basic-auth password that the playbook
copies into Grafana's provisioned datasource is removed again. `./status.sh`
reports these without changing them, the DHCP port excepted.

No script in this repo creates or edits a sudoers rule, or asks for a password to be piped anywhere. If you want passwordless sudo, create the rule yourself; [docs/pi/README.md](docs/pi/README.md#passwordless-sudo) explains the manual step and the revoke command.

Handy commands on the Pi:
```bash
# Show the Pi-hole password
grep PIHOLE_PASSWORD ~/pi-hole/.env

# Reset the Grafana admin password
docker exec -it internet-monitoring-grafana-1 grafana cli admin reset-admin-password 'NewPassword'
```

## Tailscale (Optional)

`./setup.sh` can install Tailscale and join the Pi to your tailnet, so your devices can use Pi-hole and reach your home network from anywhere. It asks `Set up Tailscale on this Pi? (y/N)`. The default is to skip, and setup remembers the answer (`./setup.sh --reset` forgets it, together with the rest of setup's state). With `DRY_RUN=1` it still asks, only says what it would do for a yes, and does not remember the answer, so the next real run asks again. If you say yes it:

- installs Tailscale with its own install script (`curl -fsSL https://tailscale.com/install.sh | sh`) when the `tailscale` command is missing
- joins with `--accept-dns=false` (the Pi *is* the DNS server, so it must not point at itself) and `--hostname=<the Pi's hostname>`
- asks whether to enable **Tailscale SSH** (default yes), whether to advertise your **home subnet**, detected from the default route (default yes), and whether to offer the Pi as an **exit node** (default no). For the SSH and subnet prompts, `n` and `no` (case-insensitive, with surrounding whitespace ignored) both decline. Enter still means yes at the console-autologin prompt.
- when it advertises a subnet or an exit node, writes `/etc/sysctl.d/99-tailscale.conf` to switch on IPv4 and IPv6 forwarding
- runs `tailscale up` for a new node (open the login link it prints), or `tailscale set` when the Pi is already connected, then turns on Tailscale's auto-update on a best-effort basis
- allows `in on tailscale0` and `41641/udp` when UFW is active

It then prints what is left to do in the Tailscale admin console: disable key expiry (or tag the Pi), approve the routes or the exit node, add the Pi's `100.x` address as a custom nameserver with **Override DNS servers** on, and add your local domain as a search domain. An exit node also needs `autogroup:internet` in your access controls.

The scripts never ask for or store an auth key, they write nothing about your tailnet into this repo (the one tailnet address already in it is the ntfy template's fallback, see [Secrets and Private Settings](#secrets-and-private-settings)), and `./remove.sh` leaves Tailscale alone. `./status.sh` checks that it is connected, that DNS is off on the Pi, that forwarding is on for advertised routes and that UFW allows `tailscale0`. A full `./pi-audit.sh` checks the connection and offline tailnet devices, and expects the Pi to offer itself as an exit node, because the live Pi does, so a Pi that declined that offer sees one `[FAIL]` line there.

## System Hardening

`./setup.sh` hardens the Pi in one step. If the firewall does not end up active, or a rule it meant to keep could not be put back, setup stops there and the next run resumes at that step. `DRY_RUN=1` previews the hardening and records nothing, so a real run afterwards does all of it. `./update.sh` re-applies the parts that need no question (rows marked *also `update.sh`*), and `./pi-audit.sh` checks the journal, console autologin, Raspberry Pi Connect, the port 3000 rule, SSH X11 forwarding and ModemManager. Most changes are saved first or validated and undone when their validator rejects them (not fail2ban's `jail.local` or the sysctl file). The detail for every piece is in [docs/pi/README.md](docs/pi/README.md#system-hardening).

| Piece | What it does | How to undo it |
|---|---|---|
| **Firewall (UFW)** | Default deny incoming, allow outgoing; allows SSH (`22/tcp`), DNS (`53`), the Pi-hole web interface (`80/tcp`), Grafana's port when monitoring is on, and `tailscale0` plus `41641/udp` when Tailscale is installed. The reset keeps the Bridge, Tor and Fing rules it finds ([what that means](#outside-this-repo-fing-the-death-star-bridge-tor-local-ai-and-netscan)). If the rules cannot be read, nothing is reset; a rule UFW refuses is reported and the rest still go in (a refused Bridge, Tor or Fing rule is also saved in `~/.deathstar-backups/ufw-pending.txt` and retried by the next run, which stops at this step with exit 1 until the rule is in or you delete its line from that file), and the firewall is switched on last, unless the SSH or DNS rule itself failed (then it stays off, the commands to finish the job are printed and setup stops there). *Also `update.sh`: removes a stale rule that opens only port 3000; a list or range that still opens 3000 is left alone and counted as a problem, so the run cannot end as "up to date".* | The rules are saved to `~/.deathstar-backups/` first, and whatever the reset dropped is reported with the command to add it back |
| **SSH** | `PermitRootLogin no`, `PubkeyAuthentication yes` and `AuthorizedKeysFile .ssh/authorized_keys` in `/etc/ssh/sshd_config` (the last rewrites whatever that line said, commented out or not, so keys that sshd read from any other file, a central key directory for example, are no longer read; these three edits are not checked with `sshd -t`), and the drop-in `/etc/ssh/sshd_config.d/99-hardening.conf` (`X11Forwarding no`, checked with `sshd -t`). Password authentication stays as you set it (setup never turns it off), so a password login keeps working unless you switched passwords off yourself and keep your keys somewhere other than `.ssh/authorized_keys`. *Also `update.sh`: the drop-in.* | `/etc/ssh/sshd_config.backup.<timestamp>` is the copy from before (copy it back and run `sudo systemctl restart ssh` to undo the three edits); delete the drop-in |
| **fail2ban** | `/etc/fail2ban/jail.local`: the `sshd` jail, a one-hour ban after 3 failures in 10 minutes. It **replaces** a `jail.local` you already had, without a backup | Delete the file and restart fail2ban |
| **Kernel settings** | `/etc/sysctl.d/99-custom-hardening.conf`: reverse-path filtering, ignored ICMP broadcasts and bogus ICMP errors, no source routing, SYN cookies. It **replaces** a file of that name you already had, without a backup | Delete the file (the values revert at the next boot) |
| **Automatic updates** | `unattended-upgrades` and `apt-listchanges` installed and switched on | `sudo dpkg-reconfigure unattended-upgrades` and answer No |
| **Unused services** | `triggerhappy`, `bluetooth` and ModemManager (there is no modem) disabled. avahi, CUPS, wpa_supplicant and exim4 stay on purpose. *Also `update.sh`: ModemManager.* | `sudo systemctl enable --now <name>` |
| **Persistent journal** | The drop-in `/etc/systemd/journald.conf.d/99-persistent.conf` (`Storage=persistent`, 500M, 30 days). A `clean.conf` that an earlier setup wrote would override it, so it is moved aside to `clean.conf.bak.<timestamp>`. *Also `update.sh`.* | Delete the drop-in and move the `clean.conf.bak.<timestamp>` back; the run prints the exact command |
| **Diagnostic tools** | `nvme-cli`, `smartmontools`, `raspi-utils` and `rpi-eeprom`, so the audit can read NVMe, throttling and the EEPROM version. The EEPROM is only ever *reported*; no script applies an update. *Also `update.sh`.* | `sudo apt remove <package>` |
| **Docker log defaults** | `/etc/docker/daemon.json` is *merged* with `log-driver: json-file`, `max-size: 10m`, `max-file: 3`; a value you set differently is kept, and a file that is not valid JSON is left alone. Docker is **not** restarted, so it applies at the next daemon start (and to a container such as the Fing agent when it is recreated). Runs on every `./setup.sh` and `./update.sh` | `daemon.json.bak.<timestamp>` is the copy from before |
| **Suricata upkeep** | Two cron jobs under a `# deathstar-pi-hole-setup: Suricata` marker: rule updates at 04:00 and log rotation (including `stats.log`) every 6 hours. Added when missing by `./setup.sh` and `./update.sh`, which also move setup's earlier daily rotation job; a job or rotation script of your own wins (a rotation script that leaves out `stats.log` gets it added and is made executable) | `crontab -e`; `./remove.sh` takes them out with the monitoring directory |
| **Image CVE scan jobs** | Only where the [image monitoring](#image-cve-monitoring) has been deployed (the monitor, syft and grype in `~/image-scan/`, the monitoring stack and the Bridge's folder): the daily (05:23, Monday to Saturday) and weekly (Sunday 05:43) cron jobs, at low priority. Added when no job runs the monitor yet by `./setup.sh` and `./update.sh` | `crontab -e`; `./remove.sh` takes setup's two out with the monitoring directory (or Docker itself) and keeps `~/image-scan/` |
| **Console autologin** | Offered on **every** `./setup.sh` run until it is gone, not only the first: it is removed only once your user has a usable password and an SSH key login is shown to work, and it lands at the next boot. `DS_REMOVE_AUTOLOGIN=yes` removes it without the question (the checks still apply), `no` keeps it. At the prompt only Enter, `y` or `yes` agree; any other answer, and the end of input, keeps the autologin until the next offer. `./update.sh` never changes login behaviour | The run prints the command that moves the backup of the drop-in back |
| **Raspberry Pi Connect** | Off unless you opt in: `DS_ENABLE_RPI_CONNECT=yes`, or `y` at the prompt (shown only on a terminal; `no` skips it). Opting in installs `rpi-connect-lite`. If Connect is already installed and **running**, setup warns and leaves it running: switching off a remote way in you may be using is your call, not the installer's. `./update.sh` never turns it off | `rpi-connect off` |

Per-container log limits (3 files of 10 MB) are part of the monitoring stack and described under [Security Stack](#security-stack). **Not done by any script, on purpose:** no sudoers rule is created or edited (see [docs/pi/README.md](docs/pi/README.md#passwordless-sudo)), SSH password login is not disabled, an EEPROM update is not applied, Pi-hole blocking is never switched on or off, and no disk encryption is set up or changed (an encrypted root set up by hand is [audited and protected](#encrypted-root-and-remote-unlock)).

## Encrypted Root and Remote Unlock

The production Pi has an encrypted root, set up by hand in a one-off, rehearsed migration. **No script in this repo creates, re-keys, resizes or removes a LUKS container, changes a passphrase or edits the initramfs hooks.** The scripts only check the layout and keep updates and removal from breaking it. On a Pi without it, everything below is skipped.

**The layout**

- The root file system is ext4 on `/dev/mapper/cryptroot`, a LUKS2 container (aes-xts-plain64, Argon2id, no discard) on the NVMe's second partition. The boot partition is not encrypted, as it cannot be.
- `/etc/crypttab` has one entry: `cryptroot UUID=<the LUKS UUID> none luks,initramfs`.
- Two keyslots are in use: the unlock passphrase and a different recovery passphrase.
- Unlocking is remote and manual. The initramfs joins the owner's tailnet as a separate, tagged node that only answers TCP 22 and starts no connection itself; Dropbear there accepts only the owner's keys, and the owner runs `cryptroot-unlock` and types the passphrase (by SSH, or on the [gatekeeper appliance's unlock page](docs/pi/README.md#the-unlock-page), whose own key is one of them). Dropbear's settings are in `/etc/dropbear/initramfs/`, and two hooks (`/etc/initramfs-tools/hooks/tailscale` and `pi-encryption-modules`) put Tailscale and the encryption modules into the initramfs.

**The tradeoff.** There is deliberately no Tang, Clevis, keyfile or automatic unlock. After every reboot or power cut the Pi waits for its owner, so **the house has no DNS until someone unlocks it** (the [router troubleshooting](#troubleshooting-router-configuration) steps get the internet back meanwhile).

**What `./pi-audit.sh` checks** (the Disk encryption section; on a machine without an encrypted root, one informational line):

- `/` is on a dm-crypt mapping that `/etc/crypttab` names, with a source (UUID, label, partition or path) that names the container `/` is opened from, and the `initramfs` option
- the container is LUKS2 with aes-xts-plain64 and Argon2id, with at least two keyslots in use (one slot is a failure: no recovery)
- both hooks exist and are executable
- `config.txt` does not make the firmware load other files than the ones checked here: an `include`, `os_prefix`, `ramfsfile` or `boot_ramdisk=1`, two initramfs files, a kernel, initramfs or `cmdline` setting under a filter that cannot be decided from the file, or an `autoboot.txt` that switches partitions is a failure
- the initramfs the firmware actually loads holds Dropbear, the Tailscale daemon and state, cryptsetup, at least one authorized key, the crypttab entry and the modules of the kernel the firmware loads, whatever `config.txt` calls the initramfs (read with `lsinitramfs` and `unmkinitramfs`; only the number of keys is printed), and the kernel on the boot partition is a copy of an installed one (a warning otherwise: a copy cut short would not boot)
- the image's crypttab source can be compared with the container: one that cannot (a `LABEL=` when the container has no label, or `/` not being on the mapping now) is a warning
- the `root=` of the kernel command line (`cmdline.txt`) selects the encrypted root, by its path, UUID or label
- the EEPROM `BOOT_ORDER` is `0xf146` (NVMe first); a network-first order left from a maintenance window is a warning
- the `pi-backup` user (another machine pulls a weekly backup with it), if present, is locked and its keys keep a forced `command=` and a `from=` that does not allow every address (`*`, `0.0.0.0/0`, `::/0` or a network wider than /8, /7 for IPv6, is a failure)

The LUKS header, the EEPROM configuration and the backup account need root: the audit uses `sudo -n`, so where `sudo` asks for a password, run it with `sudo ./pi-audit.sh`.

**What `./update.sh` protects** (and `./setup.sh`, which also installs and upgrades packages). Before anything can rebuild the initramfs it checks both hooks, the boot settings, the current boot image and the kernel command line, and stops if any is wrong or cannot be told. It copies the boot partition's kernel, initramfs, device trees, `config.txt`, `cmdline.txt` and `autoboot.txt` to `/var/backups/deathstar-initramfs/` (root only, the last three kept); files that change while they are checked and copied stop the run. After the package upgrade, again before it reports success and again right before a reboot, changed boot files get the same checks as the audit's; ones that cannot be read or could not unlock or boot the Pi (a half-copied kernel included) are replaced by the saved files, an `autoboot.txt` or `kernel_2712.img` that was not there before is removed, and the run stops with the command that rebuilds kernel and initramfs together (`sudo dpkg-reconfigure linux-image-<version>`). `./setup.sh` starts the same guard before its first package step, the Python packages for its Rich output included, and checks again after its upgrades, before every reboot, before it records itself complete and whenever it ends, a failed step included. `./remove.sh` guards its removal run the same way, its reboot and its success message included. Neither `status.sh` nor `remove.sh` installs Python or pip for the Rich output on an encrypted root. An encrypted root on a board without a Raspberry Pi boot partition makes the run stop before changing anything.

**What it does not cover:** `unattended-upgrades` (which setup enables) and anything you install by hand can rebuild the initramfs outside this guard. Run `./pi-audit.sh` after such a change, and before a planned reboot. The image check looks for the unlock programs, state, keys and the boot kernel's module tree, not each boot script or driver, and device-tree overlays are neither saved nor checked.

**Removal** never touches the encryption layer: see [What `remove.sh` Leaves Behind](#what-removesh-leaves-behind).

## Updating and the Migration

`./update.sh` is meant to be run again and again. Its **migration** is a no-op on a compose file that is already current (nothing changes, the file stays byte-identical and no backup is written), but a second run is not a no-op as a whole: every run full-upgrades the OS packages, pulls images, refreshes Pi-hole's blocklists (gravity), pulls the Fing agent's image, reinstalls the pinned PADD release (Docker Compose method) and refreshes Rich (ntopng is rebuilt only when what it is built from changed). After a disclaimer, and on an [encrypted root](#encrypted-root-and-remote-unlock) after checking the remote unlock, it updates the OS (`apt update` and `full-upgrade`), checks Docker, keeps Ansible at its pinned version, finds which components are installed and asks how to update them:

| Choice | What happens |
|---|---|
| **1. Docker Compose** (recommended) | Brings the stack forward (migration below), updates Pi-hole and refreshes the blocklists once DNS answers, updates the monitoring stack and optional services (ntopng is never pulled; Unbound's settings are validated before any restart), removes unused images except rollback copies (Unbound's replaced image and anything tagged `rollback`), pulls the Fing agent image and installs the pinned PADD release |
| **2. Ansible playbook** | Re-runs internet-pi's playbook, then re-applies the hardening and the migration to what the playbook just rewrote. **Refused** when `~/internet-monitoring/docker-compose.yml` defines Unbound, Suricata, ntopng, Alertmanager or ntfy by hand, or cannot be read (at all, or well enough to tell): the playbook replaces that file with its own template, and those services would come back from this repo's template with *its* volume names (`ntfy_cache`, where a hand-built install has `ntfy_data`), which starts ntfy on an empty volume. The menu asks again; choose 1. `./setup.sh` has the same guard and skips its playbook step, carrying on with the rest |
| 3. Cancel | Exits |

Either way it then applies the [system hardening](#system-hardening) that needs no question, checks the services, lists anything that needs your attention and offers a reboot when a boot-time change was made. It exits `1` when run as root, when its configuration cannot be loaded or a library it needs is missing, without Docker access, with nothing installed to update, when the playbook fails or when the unlock guard stops it, and `0` otherwise (declining the disclaimer, which needs a full `yes`, and choosing Cancel included), **even when it lists items for your attention**: read that list. A failed Pi-hole or optional-stack pull, or Pi-hole not answering DNS, is only printed where it happens, not listed. Without Docker it runs only the other updates, and exits `2` when an EEPROM update is available or `1` when one of those checks fails.

### What the migration changes

The base `docker-compose.yml` files are not this repo's: internet-pi rewrites the monitoring one on every playbook run, and a Pi like the live one defines every service by hand. So the migration (`lib/stack_migration.sh`) changes a service only when its definition matches a **known old shape**. Anything else is reported and left alone; nothing is guessed.

- a floating image tag (`:latest`, or none) of a service in `lib/stack_versions.sh`, or a tag in its `DS_RETIRED_IMAGES` (Suricata's `8.0`, and the earlier pins Pi-hole `2026.11.0`, Grafana `13.4.0` and ntfy `v2.38.4`), becomes the pinned tag
- ping and speedtest ports published on every interface become `expose` only
- node exporter (9100) and pihole-exporter (9617) published on every interface are bound to `127.0.0.1`, whether they are written bare, as `0.0.0.0:...`, with `/tcp` or with a trailing comment; node exporter also drops `privileged: true` and the deprecated mount flag
- Prometheus's `--web.console.*` flags are removed: they point at console files Prometheus 3 no longer ships. Where they sit in a form that cannot be edited safely, the service is **held**: its image is neither moved nor pulled, and the run says so
- a service with no log limits gets the 3 × 10 MB cap (`logging: *logging`, plus the `x-logging` anchor it points at). Block-style and flow-style options are both understood, so the live Pi's own definitions count as current
- the retired `mvance/unbound-rpi` goes through the checked move below

It **never** renames or removes a volume, edits the published ports of Pi-hole (53/80/443), Prometheus (9090) or Grafana (3030), touches Unbound outside that move, or edits a service this repo does not manage. ntopng is built locally and never pulled, so its image is never judged, although it does get the log cap. Every rewrite saves `<file>.bak.<timestamp>` first, is checked with `docker compose config -q`, and is put back if Compose rejects it.

**"Never pulled" holds for the start as well as for the pull.** `docker compose up` fetches an image that is missing, so a held service and ntopng (a local build, or on a Pi that defines it by an image alone, still one) are started on their own under `--pull never`: a missing image of theirs is a failed start with a command to look into it, not a download. The other services start as usual, so on a fresh install their images still arrive with the start. The two groups are started with `--no-deps`, so a free service that depends on a held one does not start it again.

### Unbound: the checked move

`mvance/unbound-rpi` is abandoned (its newest tag was 23 months old on 2026-12-19); the maintained, distroless `klutchell/unbound` replaces it (the tag is in [Pinned images](#pinned-images)). Pi-hole sends every query to Unbound, so the move checks before and after and can undo itself:

1. Nothing stops until the new image is pulled and the settings pass its own `unbound-checkconf` (the image has no shell, so the binary runs directly).
2. The compose file is saved and the definition rewritten; the settings are checked again inside the service as Compose now defines it, with its mounts, and only then is Unbound recreated. A check that fails, or cannot run, puts the file back: a pass by an `unbound-checkconf` on the Pi itself does not count. (A definition that gives Unbound a static address, which the running one holds, is checked without a network, with the same image and mounts.)
3. Once its healthcheck passes, Pi-hole is restarted (it looks Unbound up only at start) and three things are verified: Unbound answers, DNSSEC fails closed (`dnssec-failed.org` is `SERVFAIL`) and Pi-hole answers.
4. If any of that fails, the saved file goes back, the previous Unbound is started again and DNS is re-checked. If even the rollback fails, the run says so and points at `~/internet-monitoring/unbound/ROLLBACK.txt`, which also shows how to answer DNS from a public resolver meanwhile. For the rest of that run Unbound is left alone: it is not pulled or started by any other step. A new run does not remember the failure, so sort Unbound out with `ROLLBACK.txt` before running `./update.sh` or `./setup.sh` again.

The image the move replaced is recorded in `~/internet-monitoring/unbound/replaced-image`, and the Docker cleanup keeps it (with any image tagged `rollback`) so a rollback has something to start. A move that cannot go ahead (a definition of a shape the migration does not know, a failed pull, settings that do not validate) stops nothing, and while it is blocked or rolled back the rendered override does not declare the new image either, so a reboot cannot bring up a resolver nobody has checked. That holds when the override is rendered again later, too: if nothing is declared yet, a resolver that is *running* but was never declared (for example after `./setup.sh --reset` on a Pi where the move was blocked) is not replaced on paper by a klutchell one either, because setup's playbook resume renders the override before the checked move can run. A klutchell definition that cannot work in a distroless image (a shell healthcheck, the drill arguments in the wrong order, port 5335 published, no `custom.conf.d` mount) is replaced by the same move when its tag floats, and only reported when it is pinned. The detail is in [docs/pi/README.md](docs/pi/README.md#pinned-images-and-the-migration).

## What `remove.sh` Leaves Behind

`./remove.sh` writes a removal plan to `~/deathstar_removal_config.json` on its first run and removes nothing. Set `"enabled": true` for what you want gone, run it again, review the per-category confirmation list and type `EXECUTE REMOVAL PLAN` to confirm. A parent item removes its children, with exceptions that matter: enabling the whole `infrastructure` category does **not** include `docker` → `remove_completely` (removing Docker itself, and with it every container, the Fing agent included; switch that child on on purpose), and the `docker` entry on its own does nothing. A Docker child on its own does not run either: the infrastructure step only starts when `infrastructure`, `docker`, `ansible` or `internet_pi_repo` is switched on, so turn on `docker` together with `cleanup_resources` or `remove_completely`. Removing `internet_monitoring` removes the **whole** monitoring stack, including Unbound, Suricata, ntopng, Alertmanager and ntfy (and takes the Suricata cron jobs out with its directory, and the image scan's two with them). If Pi-hole uses Unbound as its upstream, point it elsewhere first. The `containers`, `configuration` and `data` sub-items under a service are never read: switching one on alone does nothing, and `"data": false` keeps no data. The cleanup step removes compose and `.env` files only for stacks selected for removal; kept stacks retain those files. The item-by-item table is in [docs/pi/README.md](docs/pi/README.md#the-removal-plan).

`REMOVE_ALL=true` at the top of the script is the one switch that does include `remove_completely`: on the first run it writes the plan with every item enabled (still removing nothing), and on the second it rewrites your plan file with every item enabled, whatever you had edited, and runs it **without** the `EXECUTE REMOVAL PLAN` question. Leave it `false` unless you mean a complete removal.

**Exit status: `0` only when everything selected was removed or restored.** When anything is left (a service directory, container or volume; a failed Docker, Ansible or package removal, or one of setup's Ansible links still in `/usr/local/bin`, which are removed and checked even when the `ansible` command is already gone; PADD in a stopped Pi-hole container; Suricata or image scan cron jobs that could not be removed; a boot file, boot target, hostname or Connect package that was not restored; a cleanup file or a reboot that failed; or a check that could not be made because Docker is not reachable), the run carries out the rest of the plan, lists what is left, says the removal is **incomplete** instead of successful, and exits `1`. Fix what it names and run `./remove.sh` again, selecting those items: "remove Docker completely" still clears Docker's directories and packages when an earlier run already removed the `docker` command. The full list is in [docs/pi/README.md](docs/pi/README.md#exit-codes-2).

It deliberately leaves in place:

- **The disk encryption** of an [encrypted root](#encrypted-root-and-remote-unlock): the LUKS container, `/etc/crypttab`, the initramfs hooks, Dropbear's initramfs config, the `pi-backup` user and the EEPROM boot order. No item of the plan reaches them. On such a Pi it also does not put setup's old `cmdline.txt` and `config.txt` back (they predate the encryption and would leave it unbootable; it only takes out setup's own settings, after a `.pre-remove` copy) and does not run `apt autoremove`. The run that executes the plan is guarded as `update.sh` is: it refuses to start when the remote unlock is already broken, and checks the boot files before its reboot and when it ends
- **The later boot-file copies** in `/boot/firmware`. Setup, and `update.sh` when it adds a missing setting, copy `cmdline.txt` and `config.txt` (`.backup.<time>`) before changing them, so the newer copies (after a `--reset` run, say) can hold the tuning. Removal restores only the oldest copy it has not used before, the one made before setup, deletes it once it is back (a failed restore keeps it) and lists all the copies in `cmdline.txt.restored-backups` and `config.txt.restored-backups`. No copy on those lists is ever restored, so running the removal again cannot put the tuning back; a later fresh setup makes new copies that are not listed. A list is replaced whole: the new one is written beside it and renamed over it, and if that fails the old list stays as it was and the restored copy is kept. If a list is there but cannot be read (or `sudo` fails while looking for it), nothing is restored into that file, it is left as it is, the run says the removal is incomplete and exits `1` when it ends (the rest of the plan is still carried out): fix the cause and run `./remove.sh` again. With nothing left to restore, removal takes out setup's own settings instead (a `gpu_mem=16` or memory cgroup flag you had set yourself goes with them), except from a file that an earlier removal already restored, which it leaves as it is. When only one file has a copy left and the other still holds setup's setting, the run reports that as incomplete, and the next run takes it out. On an encrypted root no boot-file copy is restored, because setup's copies predate encryption, and setup's settings are always taken out.
- **The Death Star Bridge, the Fing agent (`FingAgent`) and `pi-audit.sh`**. Even "Docker cleanup" keeps the Fing agent (and leaves stopped containers and networks alone while it is stopped); only "remove Docker completely" takes it
- **The image scan's state** in `~/image-scan/`, and, through "Docker cleanup", **rollback images** (tagged `rollback`, and Unbound's replaced one). "Remove Docker completely" deletes every image, those included
- **The local AI, Tor and netscan**: Ollama and its models, The Eye's model files, the idle watchdog's and netscan's cron lines, `~/netscan/` and Tor's configuration. Selected items can still take away what they use: `dnsutils` (the Bridge uses `dig`), the `docker` group (the Bridge asks Docker), and the monitoring stack's Suricata container
- **The hardening**: the firewall rules, fail2ban, the SSH and sysctl settings, automatic updates, the persistent journal, Docker's log defaults and the disabled services (removing Docker completely deletes `/etc/docker`, those log defaults included). The summary prints a note saying so
- **Tailscale** and anything you set up outside this repo
- Git, curl, wget and python3-pip (it removes `vim`, `htop`, `iotop`, `unzip`, `net-tools` and `dnsutils`, on trixie the `bind9-dnsutils` package, only when you enable that item)
- Raspberry Pi Connect, unless setup is what installed it. With no record of your answer (say, after an earlier `cleanup_files` removed the state file), the `rpi_connect` item removes `rpi-connect-lite` whoever installed it

## Development and Maintenance

### Development Workflow

1. **Edit scripts** on the host
2. **Validate** with `./integrity-check.sh` (it runs the [unit tests](#tests) as well)
3. **Deploy** with `./push_to_pi.sh` (it compares the Pi's copy first, see [Drift Check](#drift-check))
4. **Test remotely** via `./connect_to_pi.sh`

### Maintenance Tasks

```bash
./update.sh      # update everything and bring an older install forward
./status.sh      # report the system and the security services; changes no service or configuration
./pi-audit.sh    # the read-only audit
./remove.sh      # write a removal plan; nothing is removed until you confirm it
```

What `./update.sh` does, the migration and its rollback are in [Updating and the Migration](#updating-and-the-migration). What `./remove.sh` keeps is in [What `remove.sh` Leaves Behind](#what-removesh-leaves-behind).

## Tests

`tests/` holds sixteen suites, one per area of risk. Run one from the repository root:

```bash
bash tests/migration-tests.sh        # prints "migration: N passed, M failed" and exits non-zero on a failure

# all sixteen, one after the other (a few minutes, about half of it `swap` when Docker Compose is installed). It names a failing suite and exits non-zero, which a plain "| tail" would hide
(set -o pipefail; rc=0; for s in tests/*-tests.sh; do bash "$s" | tail -n 1 || { echo "FAILED: $s"; rc=1; }; done; exit "$rc")
```

| Suite | What it pins down |
|---|---|
| `migration` | The compose migration against copies of real files (a stock internet-pi base, the Pi's base before the upgrades, the live Pi's current files) and the fresh-install render |
| `swap` | The checked Unbound move and its rollback, that after a failed rollback nothing else in the run pulls or starts Unbound, the update around it, that settings which cannot be checked in the image are never taken as passing, that the playbook is refused over hand-defined or unreadable security services, that a setup resumed after a blocked move does not declare a resolver nobody verified, that held and local-build services are started under `--pull never` while the others still may pull, that the image cleanup keeps rollback images, and that ntopng is rebuilt only when its inputs changed since the last build that fetched its base image (always, for a definition of its own) |
| `firewall` | Which UFW rules survive the reset, how ranges are read, that a failing rule never leaves the firewall off or reset blind, that a refused rule is reported once and kept for the next run, and what the update does about a stale rule for port 3000 |
| `setup` | The parts of `setup.sh` that matter most: state (resuming an interrupted run's state file included), reset/Pi-hole preservation, yes/no prompts, reboot ordering and failure state, Tailscale/ntfy ordering, Docker log defaults, hardening, and that `DRY_RUN=1` records nothing. Also that `setup.sh`, `update.sh`, `status.sh` and `remove.sh` stop before doing any work without `jq` or `lib/config.json` |
| `system` | The journal, the SSH X11 drop-in, `daemon.json`, ModemManager, the diagnostic tools and the image scan's cron jobs (only where deployed, never duplicated, an unreadable crontab left alone) |
| `login` | The console autologin guard (password, SSH key, no recent key login), the offer's prompt (Enter, `y` and `yes` agree; anything else keeps the autologin) and what `update.sh` is allowed to touch |
| `suricata` | The two cron jobs, the rotation script (run with stand-ins for Docker and Suricata, 28 archives and their order included, and `DS_SURICATA_KEEP=1` over several rotations a day), the move of setup's earlier daily job and the rule that a setup of your own wins |
| `audit` | The checks `pi-audit.sh` gained: vitals, Unbound TCP/UDP publication, UFW port-list parsing (the Bridge's port in lists and ranges, too) and unavailable-rule reporting, the Bridge, its Cleanup and its Gatekeeper tab, the local AI, Tor (`%include` included) and netscan (absent, healthy and broken), the image CVE scan (absent, clean, findings, stale, failed, empty and unreadable reports, an image changed since its scan, local builds never compared with upstream, and reports marked by a failed monitor run), the netscan, gravity, Suricata-rule and scan age limits to the second, hardening, disk encryption, and Prometheus target health |
| `cleanup` | `bridge/cleanup.py` with every system command stubbed (the Pi-hole and Suricata shell scripts run on scratch copies): a category not on its list is refused, a dry run deletes nothing, and each category runs only its own commands and removes only its own files; Suricata keeps recent archives, numbered or date-named, compresses only after a proven reopen, keeps a log it cannot compress and never overwrites one, `/tmp` keeps ssh, tmux and socket folders and reports what it could not remove, Pi-hole keeps its query history, the version and scan reports stay, and the Suricata, Pi-hole, Docker and journal sizes count only what Clean removes. It skips without `python3` |
| `bridge` | `bridge/versions_tab.py`, `app.py`, `image_monitor.py` and `reactor.py` with GitHub, Ollama, Docker and the Cast device as stand-ins: a failed Docker inventory keeps the old cache and the monitor's old reports (marked, never an empty all-clear), an unfixable known-exploited CVE, a failed Grype database update and a failed run reach the Security tab, ntopng drift ages and escalates, Fing is identified by layers and digest (a container recreated from the current latest included), an older manifest never replaces a fresher proven verdict, a stale or error-marked one does not read current, not from a saved Versions result (a Fing `current` filled in from the manifest included) and not in Reactor Core's `/versions`, Reactor Core's `/security` says unknown instead of all-clear (the [known gaps](docs/pi/README.md#image-cve-monitoring) are not covered), throttled means now (not since boot) on the Overview, opening the Cast tab connects to no speaker until a control does, speedtest values outlast their hourly scrape, the page keeps its nine tabs' icons and labels, a label-less ntopng is read from its dpkg status in a container that is never started, the model's busy marker is set and cleared under its lock, both model calls ask for two threads, release notes are read to the end of the list (a backport or the page cap never reads as normal), a model verdict is cached per release notes, a missing scan, a repush and a browser update are never fine, each announcement gets its own file, and the server as started answers HTTPS while 20 clients stall in the handshake. Also: a failed registry check is unknown on the Security tab and in Reactor Core, a fresh manifest without the container keeps no manifest-derived `current`, a CVE scan counts only for the image it scanned (rows, Security and header together, rollback images aside), and, with node, the page's Versions header and update badge. It skips without `python3`, the HTTPS check without `openssl` and the page checks without `node` |
| `gatekeeper` | `gatekeeper/gatekeeper_api.py` with stand-ins for the commands it runs: only the right bearer token, only LAN, tailnet and loopback sources, nothing to post to and only commands that read; throttled means now; every field the Bridge's Gatekeeper tab reads is in the answer; `bridge/gatekeeper_tab.py` against it (not configured, cached, the token never passed on, the last data marked stale when a pull fails), placeholders only in the example config, and `setup.sh`, `update.sh` and `remove.sh` refusing on the appliance (either unit) before anything runs; the firewall and apt states read unknown when unproven, and the tab reads NOT CONFIGURED for placeholders (its page run with node). It skips without `python3`, the page checks without `node`, and the appliance check without `jq` |
| `remove` | Kept stack files, boot-target restoration, backup survival across reset/rerun (a second removal never restores a copy holding setup's tuning, and tuning that `update.sh` adds back is copied first, so it can be removed again), that an unreadable list of used copies restores nothing, that a failed write leaves the list and the pre-setup copy as they were, the exit contract (each kind of leftover or failed restore makes `remove.sh` list it and exit `1`, a complete run exits `0`, a retry after the `docker` command is gone still checks Docker's leftovers, dangling Ansible links are removed or reported, and a stopped Pi-hole or a failed delete leaves PADD reported), confirmation details and root refusal, crontab cleanup (Suricata's and the image scan's), rollback images kept by the Docker cleanup, and that removal never touches encryption |
| `status` | The actual Grafana and Prometheus container names, the `inventory` path, and verdicts when components are missing |
| `gatekeeper-unlock` | `gatekeeper/unlock/` with a stand-in core and `ssh`: only enrolled devices answered, a missing or invalid config fails closed, placeholders only in the example, refused when the core is up or not waiting or an unlock is running, 5 attempts per 10 minutes per device, the passphrase fed only to the SSH terminal (never in arguments, environment, files, logs or answers), nothing logged but refusals and attempts, no caching, autofill or browser storage, Three.js served locally with its MIT header, the favicon, the page's warp and clearing of the field (run with node; the [known gaps](docs/pi/README.md#tested-status-and-known-gaps) are not covered), and the secret files ignored by git. It skips without `python3` (and pseudo-terminals) or `node` |
| `unlock` | On an encrypted root, `update.sh`, `setup.sh` and `remove.sh` check the unlock, the boot settings and the kernel command line before a package operation, restore the boot files after a bad rebuild, and verify before every reboot and exit; the Rich installer adds no system package without that guard. Without an encrypted root they behave as before. Also the pinned Ansible and PADD |
| `integrity` | `integrity-check.sh` itself: failures appear in the per-script table (names with underscores and the `.py` file included, which is compiled as part of the syntax check), its exit status follows its results, a real `bridge/local_config.json`, a `gatekeeper/token` or the unlock page's pinned host key among the files git would add fails it, the gatekeeper API's source check may name the tailnet ranges and nothing else may, the banner reflects what was skipped, and it never installs ShellCheck |

Everything runs against fakes (`tests/fixtures/fake-commands.sh`) and scratch directories, so no suite touches a real firewall, container, service or `sudo`. That also means a green run says nothing about a real Pi: `./pi-audit.sh` does that. The host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh`, `config_loader.sh`) have no suite of their own, and of the Bridge source in `bridge/` only `cleanup.py`, `gatekeeper_tab.py` and parts of `versions_tab.py`, `app.py`, `image_monitor.py`, `reactor.py` and `index.html` are tested (`./integrity-check.sh` compile-checks the Bridge's Python files, the gatekeeper API and the unlock server, and syntax-checks `restart.sh` and `cast-volume.sh`), and most of `setup.sh`, `update.sh`, `remove.sh` and `pi-audit.sh` is only tested where this table says so. Needs: `jq` for `integrity`, `remove` and part of `setup` (without it `integrity` skips all its checks, and the other two skip the ones that need it); `node` for the web pages' checks in `bridge`, `gatekeeper` and `gatekeeper-unlock` (without it they are counted as skipped); Docker Compose is needed for compose-render checks (without it those are counted as skipped and named, not passed). The `integrity` suite refuses to run its real-script checks as root. A suite never reads your terminal: the harness points its standard input at `/dev/null`, so one cannot hang waiting for a keypress. `./integrity-check.sh` runs every suite (`--skip-tests` leaves them out). A new suite is a file `tests/<area>-tests.sh` built on `tests/lib/harness.sh`; never name one `test_*`, which `.gitignore` excludes.

## Logs

| What | Where |
|---|---|
| Script logs (`setup.sh`, `update.sh`, `status.sh`, `remove.sh`) | `deathstar-pi.log` in `lib/`, next to `log_handler.sh` (`~/Repo/deathstar-pi-hole-setup/lib/` on the Pi). Plain text, one line per event: `[timestamp] [session] [script] [pid] [LEVEL] [function] message`, not JSON. The logger rotates it at 50 MB and keeps 5; the end of a `./setup.sh` run also rotates it when it is over 10 MB (keeping 3) |
| Errors | `deathstar-pi-errors.log`, with a stack trace per error (`enable_error_trace`, on by default) |
| Timings | `deathstar-pi-performance.log` (`enable_performance`, on by default) |
| Debug detail | `deathstar-pi-debug.log`, written **only** when `enable_debug` is `true` in `lib/config.json`. `./setup.sh --debug` and `DEBUG=true` only show the debug messages on screen |
| What `setup.sh` has done | `./setup.sh --status` prints the saved state, whether a configuration exists and the log paths |
| Containers | `docker logs <container>`: `pihole`, `internet-monitoring-unbound-1`, and so on. The monitoring stack's containers each keep 3 files of 10 MB (their compose setting); the Docker default from [System Hardening](#system-hardening) is the same for any container without its own |
| System | `journalctl -u <service>`. The journal persists across reboots, capped at 500M and 30 days |

Only the main log rotates: the debug, error and performance logs grow until you trim them. `pi-audit.sh` writes none of these (it prints), and `remove.sh` leaves the logs where they are.

## Troubleshooting

Start with `./status.sh`, then `./pi-audit.sh` for the detail. Both only look, apart from `status.sh`'s Rich installer (see [Enhanced Terminal Output](#enhanced-terminal-output)). Every `[FAIL]` in the audit, and nearly every `[WARN]`, comes with a `[FIX]` line that says what to check or run. Five warnings have none: Alertmanager's active alerts could not be read, the Fing agent's API reports no devices, answers in an unexpected format, or answers with another HTTP status, and the Bridge answers while no Python process for it is found. For those the line itself is the whole message: look at that service directly.

### Common Issues

**Nothing on the network resolves.** The Pi is the house DNS server, so this comes before anything else. An [encrypted](#encrypted-root-and-remote-unlock) Pi that rebooted or lost power is waiting to be unlocked: do that first. Then:
```bash
docker ps --format '{{.Names}}: {{.Status}}'   # is pihole up, and internet-monitoring-unbound-1 healthy?
docker restart pihole                           # Pi-hole looks Unbound up only when it starts
```
If Unbound cannot be fixed quickly, the last section of `~/internet-monitoring/unbound/ROLLBACK.txt` has the commands that point Pi-hole at public resolvers meanwhile and back again, and its "Going back to the old image" section has the steps back on a Pi that was updated ([Updating and the Migration](#updating-and-the-migration)). Keep your router's old DNS settings written down: they are your way out ([Router Configuration](#router-configuration-final-setup-step)).

**Connection problems (from your computer):**
```bash
./connect_to_pi.sh            # pings the Pi, tests key login, then connects
./connect_to_pi.sh --info     # shows what it would use and connects to nothing
ssh -v <user>@<pi-address>    # the SSH side, in detail
```
The address comes from `DEATHSTAR_PI_HOST` in `.env` (or `network.pi.default_ip` in `config.json`, which ships with the owner's lab address: if the ping goes nowhere, check that you are not pressing Enter on it) and the user from `DEATHSTAR_PI_USER` in `.env` or a prompt. Both scripts need key login (see [Configure Connection](#2-configure-connection)). "You need to run './push_to_pi.sh' first" means the scripts are not on the Pi yet.

**Deployment problems:**
```bash
./integrity-check.sh                  # the repository checks itself
./push_to_pi.sh --check-drift         # does the Pi's copy still match this repo?
./push_to_pi.sh --status              # what is deployed
```
A `./setup.sh` that exits because a library is missing is telling you a file never reached the Pi: push again.

**A Pi script stops with `configuration was not loaded`.** `jq` is not installed (`sudo apt install jq`), or `lib/config.json` never reached the Pi (run `./push_to_pi.sh` again). It stopped before doing anything.

**On the Pi:**
```bash
./status.sh                           # includes the security services
./pi-audit.sh                         # the detail
docker logs -f pihole                 # Pi-hole runs in Docker
./setup.sh                            # safe to repeat; also completes the security services
./setup.sh --status                   # the saved progress and the log paths
./setup.sh --reset                    # forget the saved progress and answers; removes nothing
```
The Pi-hole admin page is `http://<pi-address>/admin` (HTTPS on 443 as well); the other ports are in [Where Everything Listens](#where-everything-listens).

**`./update.sh` ended with items for your attention.** It still exits 0: read the list. Each item says what was left as it was and why. A definition the migration does not know is never edited; an Unbound move that was blocked or rolled back left the old resolver running; the playbook is refused over hand-defined security services (choose the Docker Compose method). All of it is in [Updating and the Migration](#updating-and-the-migration).

**`./update.sh`, `./setup.sh` or `./remove.sh` stops on an encrypted root.** A hook is missing or not executable, the boot image could not unlock the Pi (or its crypttab source cannot be compared with the container), or `config.txt`, `cmdline.txt` or `autoboot.txt` would boot something else than what is checked. If the run's own changes caused it, the previous boot files are back. The message says which. Do not reboot until `./pi-audit.sh` passes its disk encryption section.

**`./remove.sh` says the removal is incomplete (exit 1).** It lists what was not removed or restored: containers or volumes still there (`docker rm -f`, `docker volume rm`), Docker not reachable, a failed apt or boot-file step, a crontab it could not change. Fix what the line names, run `./remove.sh` again and select those items; the first run only writes a fresh plan.

**`./update.sh` cannot access Docker.** Your user is not in the `docker` group yet, or the group has not taken effect: `sudo usermod -aG docker $USER`, then log out and back in (or reboot).

**A security service will not start.** `./status.sh` names it and prints a `[FIX]` line. For ntopng the usual cause is that its image could not be built because the `.deb` packages could not be downloaded; see the ntopng item under [Security Stack](#security-stack). `./integrity-check.sh --urls` checks that the pinned package URLs still resolve.

**The audit shows a `[FAIL]` for the exit node.** `pi-audit.sh` expects the Pi to offer itself as a Tailscale exit node, because the live Pi does. A Pi that declined that offer sees this line (see [Tailscale](#tailscale-optional)).

For where each script writes its logs, see [Logs](#logs). Router problems are under [Troubleshooting Router Configuration](#troubleshooting-router-configuration).

## Contributing

Contributions are welcome! Please:

1. Fork the repository
2. Create a feature branch
3. Run `./integrity-check.sh` before committing (it runs the [unit tests](#tests) too)
4. Submit a pull request that says what changed, how you tested it and, for anything that touches DNS, what happens when it goes wrong

### Code Standards

What `./integrity-check.sh` enforces, and what a review will look for:

- **ShellCheck clean** under `.shellcheckrc` (all optional checks, style severity). `./integrity-check.sh` fails on a ShellCheck error and warns on anything milder, and new or edited scripts are expected to have no findings at all (two older files in `lib/`, `config_loader.sh` and `log_handler.sh`, still have some). Run it per file: `shellcheck --enable=all --severity=style <file>`
- **Lines of at most 200 characters**; longer ones are flagged as possibly merged content
- **A test for new behaviour**: add it to the suite for that area in `tests/` (it should fail without your change), on the fakes in `tests/fixtures/`, never on a real firewall or container
- **One list of versions**: image tags live in `deathstar-pi-hole-setup/lib/stack_versions.sh`, the compose template must agree with it, and the pinned-images table above is generated from it with `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table`
- **New Pi-side files are listed** in `config.json` (`files_to_sync`, `required_files`, `pi_scripts`); the deploy set itself is computed from the tree by `drift_check.sh`. Python and shell files in `bridge/` go in `pi_scripts` only
- **Compose files you do not own** are changed only the way `lib/stack_hardening.sh` does it: a timestamped backup first, `docker compose config -q`, and a restore when Compose rejects the result
- **No secrets, and none of your own addresses in docs and examples** (use placeholders). `./integrity-check.sh` flags key, certificate and `.env` files and literal passwords
- **No script creates or edits a sudoers rule**, and nothing changes Pi-hole's blocking

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## Acknowledgments

- **Jeff Geerling** - For the [internet-pi](https://github.com/geerlingguy/internet-pi) project which is cloned and used as a core component for Pi-hole and monitoring setup
- **Pi-hole Team** - For the excellent ad-blocking solution
- **Rich Library** - For enhanced terminal output
- **Raspberry Pi Foundation** - For the amazing hardware platform
- **Open Source Community** - For the tools and inspiration

---

**May the force be with your network security!**