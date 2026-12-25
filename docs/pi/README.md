# Raspberry Pi Environment Scripts Documentation

This directory documents the scripts that run on your **Raspberry Pi**. Together they install, check, update and remove Pi-hole, the internet-monitoring stack (Grafana, Prometheus and exporters) and the local security stack (Unbound, Suricata, ntopng, Alertmanager and ntfy).

**Target:** Debian 13 (trixie), aarch64, Raspberry Pi 5. This is what the scripts are written for and run on: they run in production on a Pi 5 (16 GB, 1 TB NVMe), and after its root was encrypted on 2026-12-21 the read-only `pi-audit.sh`, disk encryption checks included, passed there: 73 passed, 0 warnings, 0 failed, on 2026-12-22. On 2026-12-23, with that day's deploy of the merged scripts, it reported 72 passed, 1 warning (throttling history since boot, not current) and 0 failed, and the same on 2026-12-24. Later on 2026-12-24, with the [image CVE monitoring](#image-cve-monitoring) live and the Pi's audit reading it, the audit there reported 74 passed, 15 warnings (the monitoring's open findings among them) and 0 failed. **Changes merged after that deploy are not on the Pi yet** (see [What Has Been Tested](../../README.md#what-has-been-tested)). The update guard's restore path has only been exercised with fakes. The scripts detect a Raspberry Pi 5 and apply its tuning; other boards and releases are untested and simply skip the Pi 5 steps. A `./setup.sh` run from scratch on blank media has not been rehearsed end to end: see [What Has Been Tested](../../README.md#what-has-been-tested) in the main README.

The scripts that run on your computer (`push_to_pi.sh`, `connect_to_pi.sh`, `integrity-check.sh`, `drift_check.sh`) are documented in [../host/README.md](../host/README.md). They put these scripts on the Pi under `~/Repo/deathstar-pi-hole-setup/`, which is where every command below is run from.

---

## Script Overview

| Script | Purpose | Changes the Pi? | Resumable |
|--------|---------|-----------------|-----------|
| [`setup.sh`](#setupsh) | Install Pi-hole, monitoring, the security stack and system hardening | Yes | Yes |
| [`status.sh`](#statussh) | Health check of the whole setup, including the security stack | Only the Rich library: it upgrades it each time it runs the checks, and can install Python and pip first (never on an encrypted root) | n/a |
| [`pi-audit.sh`](#pi-auditsh) | Read-only audit that `status.sh` uses for the security stack | No | n/a |
| [`update.sh`](#updatesh) | Update the OS, Pi-hole, the monitoring and security stack and the Fing agent image, and bring an older install forward to the current pinned images and system hardening | Yes | No |
| [`remove.sh`](#removesh) | Remove the setup from a two-step removal plan | Yes | No |

Other parts of this page: [Security Stack](#security-stack) (what the five security services are and how they are installed), [Pinned Images and the Migration](#pinned-images-and-the-migration) (one version list, and how an older install is brought forward), [System Hardening](#system-hardening) (what the scripts set on the system itself, and what they leave to you), [Library Scripts](#library-scripts), [Common System Requirements](#common-system-requirements) and [Important Notes](#important-notes). What the scripts check and protect on a Pi with an encrypted root is in the main README: [Encrypted Root and Remote Unlock](../../README.md#encrypted-root-and-remote-unlock). No script here sets the encryption up or changes it.

`setup.sh`, `update.sh`, `status.sh` and `remove.sh` refuse to run as root: run them as your normal user, and they use `sudo` where needed. `pi-audit.sh` is the exception: it accepts root. It only reads, and as a normal user it reads what only root can see (the firewall rules, sudoers, NVMe SMART) through `sudo -n`, which never asks for a password; a check it cannot do prints a note instead.

---

## setup.sh

### Purpose

Resumable installer. It turns a fresh Raspberry Pi into the full Death Star setup: Docker, Ansible, Pi-hole, Grafana and Prometheus, the optional Shelly, AirGradient and Starlink exporters, the five security services (Unbound, Suricata, ntopng, Alertmanager, ntfy), PADD, system hardening and, if you want it, Tailscale.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./setup.sh              # run the installation, or resume it from the last completed state
./setup.sh --status     # show the saved state, whether a configuration exists and where the logs are
./setup.sh --debug      # show the debug messages on screen (same as DEBUG=true)
./setup.sh --reset      # delete the saved state and configuration, then start over next run
./setup.sh --help
```

There is only one option per run. An unknown argument is reported and ignored.

Environment variables:

| Variable | Effect |
|----------|--------|
| `DEBUG=true` | Show the debug messages on screen (what `--debug` sets). The debug *log file* is a separate switch: `enable_debug` in `lib/config.json`, see [lib/log_handler.sh](#liblog_handlersh) |
| `VERBOSE=true` | Same as `DEBUG=true` |
| `DRY_RUN=1` | Previews the steps that check it (the Docker log defaults, the Pi 5 tuning, the optional RPi Connect step, stack hardening, the security stack, Tailscale, the system hardening, the autologin offer, the mandatory reboots and `--reset`; the offer of a final reboot is skipped): they print what they would do, and the preview **records nothing**, neither a state nor a saved fact, so a real run afterwards starts where the preview did and does what was only previewed. It is **not** a full dry run: the system update, packages, Docker, Ansible, the hostname change, the playbook, the container deployment, PADD and the cleanup really run, the questions are still asked and your answers are saved (`~/.deathstar_config`, and the Pi-hole password in `~/pi-hole/.env`), and a playbook error still reboots the Pi. Tailscale is still asked about: a yes is only previewed and the answer is not remembered |
| `DS_ENABLE_RPI_CONNECT=yes` | Opts in to Raspberry Pi Connect (`y`, `1` and `true` work too). Without it nothing is installed or enabled. `=no` skips the question |
| `DS_REMOVE_AUTOLOGIN=yes` or `no` | Answers the console-autologin question ahead of time. `yes` still runs the safety checks first (a password, SSH key login); `no` keeps the autologin. See [Console autologin](#console-autologin) |

### What It Does Exactly

Every step is tied to a state (see [Resumable Installation](#resumable-installation)).

#### Phase 1: System preparation

1. **System update** (`SYSTEM_UPDATE`): `apt update` and `apt upgrade -y`. On an encrypted root the whole run, from before this step on, is under the [unlock guard](#libboot_unlocksh): it stops setup instead of risking a boot image that cannot unlock the Pi, checks what this upgrade (and the one in the hardening step) rebuilt at once, and checks again before every reboot and whenever setup ends.
2. **Core packages** (`CORE_PACKAGES`): `git`, `curl`, `wget`, `dnsutils`, `python3-pip`, `net-tools`, `vim`, `unzip`, `htop`, plus `iotop` on a Pi 5.
3. **Fastfetch** (`FASTFETCH_INSTALL`).

#### Phase 2: Docker and Ansible

1. **Docker** (`DOCKER_INSTALL`, `DOCKER_VERIFY`): installed with Docker's convenience script from get.docker.com. Your user is added to the `docker` group. A failed verification is only a warning.
2. **Docker log defaults** (no state: it runs on every `./setup.sh`): the daemon-wide default log limits (json-file, `max-size` 10m, `max-file` 3) are *merged* into `/etc/docker/daemon.json`, so containers that are not in a compose file (the Fing agent) get capped logs whenever they are recreated. Only keys that are missing are added; any other setting in the file, and a value you chose yourself, stays. The JSON is checked before and after, and Docker is **not** restarted: the default applies at the next daemon start, and running containers keep their configuration until they are recreated.
3. **Ansible** (`ANSIBLE_INSTALL`, `ANSIBLE_VERIFY`): installed into the virtual environment `~/.local/venv-ansible`, so it does not clash with the system Python, at the version pinned in `lib/stack_versions.sh`.

#### Phase 3: Pi 5 tuning, console and hostname

1. **Pi 5 optimisations** (`PI5_OPTIMIZATIONS`): memory cgroups, 16 MB GPU memory and the console boot target. The boot files are backed up with a timestamp first.
2. **RPi Connect** (`RPI_CONNECT_CONSOLE`): **off by default.** Raspberry Pi Connect is a remote-access path through Raspberry Pi's cloud, so a fresh install does not grow one unless you ask for it. Without an opt-in nothing is installed or enabled; what was there before is recorded, and a Connect daemon that is already running is reported with the command to turn it off (`rpi-connect off`). To opt in, set `DS_ENABLE_RPI_CONNECT=yes` (the question that is asked on a terminal defaults to no): the desktop `rpi-connect` package is then replaced with `rpi-connect-lite` for console-only access, and you sign in with `rpi-connect on` and `rpi-connect signin`. The step runs once, so on a Pi that has already finished setup install it by hand (`sudo apt install rpi-connect-lite`) rather than re-running setup (`--reset` repeats every step). `remove.sh` restores what was installed before, but only when setup did the swap. `update.sh` never turns Connect on or off; the audit reports its state.
3. **Hostname** (`HOSTNAME_CHANGE`): changes the hostname to the configured one (`deathstar-core`, from `lib/config.json`) and updates `/etc/hosts`.
4. **Reboot** (`REBOOT_REQUIRED`): setup checks for Docker group access after Docker setup, memory-cgroup activation after Pi 5 tuning, and hostname activation after the hostname change. When one needs a reboot, it verifies the encrypted-root boot files where applicable, waits 10 seconds and calls `sudo reboot`; a failed reboot command fails setup.

#### Phase 4: internet-pi and your choices

1. **internet-pi** (`INTERNET_PI_CLONE`, `ANSIBLE_COLLECTIONS`): clones `geerlingguy/internet-pi` to `~/Repo/internet-pi` and installs the Ansible collections it needs.
2. **Your choices** (`CONFIG_GENERATION`). The questions, in order:
   - `Enable Pi-hole ad blocking? (Y/n)`, then the Pi-hole admin password. Leave it blank to get a random one: it is shown once, at that prompt, and saved in `~/pi-hole/.env` (mode 600).
   - A note that monitoring also installs the security services, then `Enable internet speed monitoring? (Y/n)` and the Grafana admin password (blank = random, shown once at the prompt).
   - Shelly plug (y/N), with its host name, HTTP user and password.
   - AirGradient (y/N) and Starlink (y/N).
   - A summary and `Is this configuration correct? (Y/n)`.

   The answers (without any password) are written to `~/.deathstar_config` (mode 600). If that file already exists it is loaded and these questions are not asked again (a password that is not stored yet can still be asked for, such as Grafana's while the Ansible configuration has not been generated).

#### Phase 5: Deployment

1. **Playbook** (`ANSIBLE_PLAYBOOK`): runs `ansible-playbook -i inventory main.yml` in `~/Repo/internet-pi`. internet-pi owns `~/internet-monitoring/docker-compose.yml` and `~/pi-hole/docker-compose.yml`. The security stack's compose override is set aside while the playbook runs and put back afterwards. **The playbook is skipped** when `~/internet-monitoring/docker-compose.yml` already defines Unbound, Suricata, ntopng, Alertmanager or ntfy by hand: setup says so and carries on (see [The playbook guard](#the-playbook-guard)). If Pi-hole's compose file already exists, setup passes `pihole_enable: false` so the playbook does not rewrite or re-enable the stack, including after `--reset`. If the playbook reports an error, setup shows the reboot notice and attempts `sudo reboot` five seconds later; it does not mark the playbook complete first. If the reboot command fails, setup exits with failure and the next run retries the playbook.
2. **Containers** (`CONTAINER_DEPLOYMENT`): restarts the stack only if `~/Repo/internet-pi` holds a `docker-compose.yml`. internet-pi ships none, so normally this does nothing: the playbook has started the stacks.
3. **Stack hardening** (`STACK_HARDENING`): moves passwords out of compose files into `.env` files (mode 600), removes Grafana's first-start password and the template's basic-auth password from Grafana's Prometheus datasource, puts Pi-hole's listening mode on "all", binds the Pi-hole exporter to localhost and stops the playbook from rewriting Pi-hole's compose file. It also brings the services of the stock internet-pi compose file to the pinned images, with log limits and contained ports (see [Pinned Images and the Migration](#pinned-images-and-the-migration)). A failure here stops the setup.

#### Phase 6: PADD and verification

1. **PADD** (`PADD_INSTALL`): installs the pinned PADD release (checked against its SHA-256) in the Pi-hole container and adds the `padd` and `padd-simple` aliases to `~/.bashrc`.
2. **Verification** (`VERIFICATION`): checks Docker access, the Pi-hole container and web interface, Grafana, Prometheus, each security container, free disk space (warns under 1 GB) and the Rich library. The security containers are only added after the Tailscale step, so on a first install they are reported as not installed yet; a later run warns about one that exists and is not running. The state is recorded only if nothing failed.

#### Phase 7: Hardening and final services

1. **System hardening** (`HARDENING`): unattended security upgrades, `fail2ban`, SSH and sysctl hardening, a persistent journal, ModemManager off, diagnostic tools and a UFW reset (incoming denied, outgoing allowed). Rules for SSH, Pi-hole, Grafana and installed Tailscale are added; existing rules for the Bridge (8443 and 8080), Tor (9050) and Fing (44444 tcp/udp) are preserved exactly, never created. No rule for port 3000 is created. **If the firewall does not end up active, or a preserved rule could not be restored, setup stops with exit status 1 and does not record this state.** `DRY_RUN=1` previews the step and records nothing.
2. The **console-autologin offer** is made on every run until autologin is gone, after the safety checks; Enter still means yes. See [Console autologin](#console-autologin).
3. **Tailscale** (`TAILSCALE_SETUP`): optional (`Set up Tailscale on this Pi? (y/N)`). It asks about Tailscale SSH, advertising your home subnet and acting as an exit node, and runs `tailscale up --accept-dns=false` because this Pi is the DNS server. `n` and `no` (trimmed and case-insensitive) decline the SSH and subnet-route prompts. With `DRY_RUN=1` it still asks, previews a yes and does not remember the answer.
4. **Security stack** (records no state of its own): installs and starts Unbound, Suricata, ntopng, Alertmanager and ntfy after Tailscale has been offered, so ntfy uses the final Tailscale address when available. If no address exists, the deliberate template fallback remains in effect. This step runs on every setup invocation, finds what is missing and adds only that; it does not remove a running service. A blocked or old Unbound is handled only by the checked migration described in [Pinned Images and the Migration](#pinned-images-and-the-migration). It installs Suricata's two cron jobs when needed, and the [image CVE scan](#image-cve-monitoring)'s two when it has been deployed. It is skipped when monitoring is disabled; problems are warnings.
5. **Cleanup** (`CLEANUP`): removes `get-docker.sh`, runs `apt autoremove` (not on an encrypted root) and `apt autoclean`, then rotates the setup log if it is over 10 MB.
6. **Summary** (`COMPLETE`): prints the URLs, the security services and what is left for you to do, then offers a reboot (Y/n; a `DRY_RUN=1` preview skips the offer). The Pi-hole password is not printed; the summary shows how to read it from `~/pi-hole/.env`.

### System Requirements

- Debian 13 (trixie) on a Raspberry Pi 5 (the target), aarch64
- A normal user with `sudo` (the script refuses root)
- Internet access: package repositories, Docker, GitHub (internet-pi), container registries, and `packages.ntop.org` for the ntopng packages
- Free disk space for the container images and the ntopng build (the verification warns when less than 1 GB is free)

### Resumable Installation

The state file `~/.deathstar_setup_state` holds the name of the last completed state on its first line. Below it can be a few `KEY=value` lines: facts a later step or `remove.sh` needs (what Raspberry Pi Connect packages were there before, whether you opted in, and the boot target from before). A new state keeps them. The states are, in order:

| # | State | # | State |
|---|-------|---|-------|
| 1 | `SYSTEM_UPDATE` | 13 | `ANSIBLE_COLLECTIONS` |
| 2 | `CORE_PACKAGES` | 14 | `CONFIG_GENERATION` |
| 3 | `FASTFETCH_INSTALL` | 15 | `ANSIBLE_PLAYBOOK` |
| 4 | `DOCKER_INSTALL` | 16 | `CONTAINER_DEPLOYMENT` |
| 5 | `DOCKER_VERIFY` | 17 | `STACK_HARDENING` |
| 6 | `ANSIBLE_INSTALL` | 18 | `SECURITY_STACK` (not written) |
| 7 | `ANSIBLE_VERIFY` | 19 | `PADD_INSTALL` |
| 8 | `PI5_OPTIMIZATIONS` | 20 | `VERIFICATION` |
| 9 | `RPI_CONNECT_CONSOLE` | 21 | `HARDENING` |
| 10 | `HOSTNAME_CHANGE` | 22 | `TAILSCALE_SETUP` |
| 11 | `REBOOT_REQUIRED` | 23 | `CLEANUP` |
| 12 | `INTERNET_PI_CLONE` | 24 | `COMPLETE` |

The order is what a state file means, so it does not change when a step moves. `SECURITY_STACK` keeps its old place although setup no longer writes it (the security stack now runs after Tailscale): a state file that an older setup left at it still means PADD, verification, hardening and Tailscale have to run.

A step is skipped when its state is at or before the saved one. If an install stops (error, reboot, Ctrl+C), run `./setup.sh` again and it resumes. A preview (`DRY_RUN=1`) never moves the state file or adds a fact to it, so it cannot make a later real run skip a step.

**The state file is not what keeps the security services alive.** The security stack step converges on every run (see Phase 7), so deleting the state file, or `./setup.sh --reset`, cannot wipe them. If `~/pi-hole/docker-compose.yml` already exists, reset does not let the playbook rewrite or re-enable Pi-hole. A reset does run the questions and the Ansible playbook again, except on a Pi whose compose file defines the security services by hand: there the [playbook guard](#the-playbook-guard) skips the playbook, because it would overwrite them. The security services come back from their own compose override.

### Files and Defaults

| What | Where |
|------|-------|
| State file | `~/.deathstar_setup_state` |
| Your choices (no passwords) | `~/.deathstar_config` (mode 600) |
| Backups of what the scripts change on the system | `~/.deathstar-backups/` holds the UFW rules, the crontab and `ufw-pending.txt` (firewall rules setup could not put back, which the next run tries again). A file under `/etc` (`daemon.json`, a journal or SSH drop-in, `sshd_config`, the autologin drop-in) is copied next to itself as `<file>.bak.<timestamp>` (`sshd_config.backup.<timestamp>` for `sshd_config`); compose files the same way, boot files as `<file>.backup.<timestamp>` |
| Pi-hole stack | `~/pi-hole/` (`docker-compose.yml`, `.env` with the admin password) |
| Monitoring stack | `~/internet-monitoring/` (the security services' files are here too) |
| Optional stacks | `~/shelly-plug-prometheus/` and `~/starlink-exporter/` (internet-pi creates them). `~/airgradient-prometheus/` is only looked at, never created by these scripts or by internet-pi's current playbook (AirGradient is a scrape job there); `update.sh` handles the folder if you have one |
| internet-pi clone | `~/Repo/internet-pi` |
| Ansible virtual environment | `~/.local/venv-ansible` |
| Logs | `lib/deathstar-pi.log`, `lib/deathstar-pi-debug.log`, `lib/deathstar-pi-errors.log`, `lib/deathstar-pi-performance.log` |

Defaults come from `lib/config.json` (read by `lib/config_loader.sh`): hostname `deathstar-core` (the original name `raspberrypi` is used by `remove.sh`), domain `deathstar.core`, Pi-hole on port 80, Grafana on **3030** and Prometheus on 9090. Pi-hole logs are in `docker logs pihole`.

### Exit Codes

- `0`: success, `--help`, `--status`, `--reset` or you declined a prompt
- `1`: refused to run as root or on the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper), a required library is missing (run `./push_to_pi.sh` again), `lib/config.json` cannot be read (no `jq` or no file; even `--help` stops then, see [config_loader](#libconfig_loadersh)), a step failed (stack hardening, verification, system hardening) or the unlock guard of an encrypted root stopped it. System hardening also stops setup with `1` when the firewall is not active afterwards or a rule that was kept could not be put back; run `./setup.sh` again to retry that step (not under `DRY_RUN=1`, which records nothing)
- other: the exit code of the command that failed

---

## status.sh

### Purpose

One run that checks the whole setup: installed tools, system configuration, containers, system health, network services, passwords and Tailscale, and the security stack. It ends with a verdict. It applies no fixes and changes no service or configuration: for many problems, in the network, security and log sections, it prints a `FIX:` line with the command for you to run (the status tables show the state only). It is **not** purely read-only, though: each time it runs the checks it first runs the Rich installer (`lib/rich_installer.sh`), which installs `python3` and `python3-pip` with `sudo apt` when they are missing (not on an encrypted root, where only `update.sh` and `setup.sh` install packages) and then installs or upgrades the Rich library with `pip3 install --break-system-packages --upgrade rich`. If that fails, the output is plain text.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./status.sh          # run every check
./status.sh --help
```

`--help` (`-h`) is the only option. Any other option prints the usage and exits with `1`. Both are handled before anything else, so they need neither `jq` nor `lib/config.json`; the checks need both. The script refuses to run as root.

### What It Checks

| Section | Checks |
|---------|--------|
| Installed tools | Git, Curl, Wget, DNS utilities, Python 3, pip3, and Htop and Iotop on a Pi 5 |
| System configuration | Hostname, memory cgroups and GPU memory (Pi 5), `docker` group membership, the PADD alias, Ansible configuration and the `inventory` file written by setup |
| Docker services | Pi-hole, Grafana, Prometheus and the exporters and monitors |
| System health | Hardware model, RAM, load, memory use, disk, CPU temperature, internet connection, DNS resolution |
| Network services | Ports 80, 3030 (Grafana) and 9090 (Prometheus); DNS through Pi-hole |
| Passwords, Pi-hole configuration and Tailscale | Passwords kept in `.env` files only, Pi-hole's DNS listening mode, the Pi-hole exporter's exposure, whether the internet-pi playbook would overwrite the Pi-hole stack; Tailscale connected, Tailscale DNS off on this DNS server, IP forwarding when routes are advertised, the UFW rule for `tailscale0` |
| Security services, Fing agent, Bridge, optional parts, system hardening and disk encryption | Unbound, Suricata, ntopng, Alertmanager, ntfy, the Fing agent, the Bridge, local AI, Tor, netscan and the image CVE scan when present, the system-hardening checks (journal, console autologin, Raspberry Pi Connect, stale firewall rule, SSH X11, ModemManager) and the disk encryption checks, from [`pi-audit.sh`](#pi-auditsh) |
| Logs | Journal errors from the last hour; error lines in `pihole`, `internet-monitoring-grafana-1` and `internet-monitoring-prometheus-1` |

It finishes with the access URLs and recommendations. The URLs are Pi-hole, Grafana (port 3030), Prometheus and, when they are listening, ntfy (on the address it is bound to, port 8085, with a warning if that is every interface because ntfy has no login), ntopng (`127.0.0.1:3000`, with the SSH tunnel command) and the Bridge (`https://<pi-ip>:8443`). A missing required component or any reported issue prevents the `FULLY OPERATIONAL` verdict.

### Security Services in status.sh

`status.sh` does not repeat the security checks. It runs `pi-audit.sh --security --no-color` and shows that output in its own format (`PASS`, `WARN`, `FAIL`, `INFO` and `FIX` lines). It looks for `pi-audit.sh` next to `status.sh` first and then in the deployed scripts directory, and gives the script at most 3 minutes. The vitals (NVMe, throttling, EEPROM), the container, Pi-hole, monitoring, Tailscale and OS-update checks are not part of `--security`: run `./pi-audit.sh` for them.

- If `pi-audit.sh` is missing, the section is a warning that tells you to run `./push_to_pi.sh` from your computer.
- If it does not finish in 3 minutes, or prints nothing, that is a warning too.
- Only the repo's copy is used. A separate `~/pi-audit.sh` that you may run from cron is never called by `status.sh`.

### Verdict and Exit Status

The last lines are one of:

- `Death Star Pi Status: FULLY OPERATIONAL`
- `Death Star Pi Status: OPERATIONAL WITH WARNINGS (N issues)`
- `Death Star Pi Status: CRITICAL ISSUES DETECTED (N critical, N total)`

If Docker or a required component is absent, it does not report `FULLY OPERATIONAL`; when Docker or Ansible is missing it also says what to run to finish the installation.

| Exit code | Meaning |
|-----------|---------|
| `0` | The checks ran, whatever the verdict (read the verdict, not the exit code), or `--help` |
| `1` | Refused to run as root, an unknown option, or `lib/config.json` cannot be read (no `jq` or no file, see [config_loader](#libconfig_loadersh)) |

---

## pi-audit.sh

### Purpose

A read-only audit of the Pi. `status.sh` uses it for the security stack, and you can run it on its own, for example from cron. **It changes nothing on the Pi:** no restarts and no configuration, firewall or file changes. The only thing it writes is a temporary, private unpack of the boot initramfs on an encrypted root, removed before the check ends.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./pi-audit.sh              # all checks
./pi-audit.sh --security   # the security services, the Fing agent, the Bridge, local AI, Tor, netscan, the image CVE scan, the system hardening and the disk encryption
./pi-audit.sh --no-color   # plain text, for logs and cron
./pi-audit.sh --help
```

It needs `bash`, `curl` and Docker. It also uses `dig`, `ss`, `openssl`, `python3`, `systemctl`, `crontab` and `sudo` when they are available, and skips the checks that need them when they are not. What only root can read (the UFW rules, the sudoers files, NVMe SMART data, the throttling flags: `/dev/vcio` is root-only on the Pi) is read directly when the audit runs as root, and otherwise with `sudo -n`, which never waits for a password: where that is not possible the check prints a note instead of a verdict. (This is the one Pi script that does not refuse root, so it also works from root's cron or under `sudo`; as root it looks for the Bridge and the Fing key under `/root` unless `DS_AUDIT_BRIDGE_DIR` is set.) The vitals use `vcgencmd` (`raspi-utils`), `smartctl` (`smartmontools`) or `nvme` (`nvme-cli`) and `rpi-eeprom-update` (`rpi-eeprom`), which setup and update install; a missing tool is a note, never a failure. The disk encryption section uses `findmnt`, `lsblk`, `cryptsetup`, `lsinitramfs`, `unmkinitramfs` and `rpi-eeprom-config`, and sources `lib/boot_unlock.sh` from a `lib/` folder next to the script, the only file it takes from there. **So a standalone copy of the audit is two files**, `pi-audit.sh` and `lib/boot_unlock.sh` (`push_to_pi.sh` deploys both). Without the library (the script copied on its own, or piped into `bash -s`) the section says it was not checked and warns when `/etc/crypttab` has entries, and on an encrypted root a full run also warns about the offline unlock node, which it cannot then tell from other offline devices.

### Output

```text
Death Star Pi audit (all checks) - <date and time>
== Unbound ==
[PASS] Unbound configuration is valid (unbound-checkconf)
[WARN] <what is wrong>
[FIX] <the command that resolves the line above>
Verdict: WARNINGS - passed: N, warnings: N, failed: N
```

Each check is one `[PASS]`, `[WARN]`, `[FAIL]` or `[INFO]` line, a `[FIX]` line gives the command that resolves the line above it, and sections start with `== Name ==`. `status.sh` reads this format. **Every `[FAIL]` comes with a `[FIX]` line, and so does nearly every `[WARN]`.** Five warnings have none, because the line itself is the whole message: Alertmanager's active alerts could not be read, the Fing agent's API reports no devices, answers in an unexpected format or answers with another HTTP status, and the Bridge answers while no Python process for it is found.

| Exit code | Meaning |
|-----------|---------|
| `0` | All checks passed |
| `1` | Warnings |
| `2` | Failures |
| `64` | Bad usage |

### What It Checks

**Security stack** (also with `--security`):

| Section | Checks |
|---------|--------|
| Unbound | `unbound-checkconf /etc/unbound/unbound.conf` (the image's own config, which includes `custom.conf.d/`) accepts the configuration; `tcp-idle-timeout` is read as the **effective** value (milliseconds; warns below one second; Unbound caps the configured 300000 at `120000`, which is accepted); `incoming-num-tcp` (warns below the tuned `100`); names resolve and the answer is DNSSEC-validated (`ad` flag), asked **inside the Unbound container** with `drill -p 5335 -D @127.0.0.1` because Unbound publishes no host port; no published port (TCP and UDP publications are judged together: a note when every published address is loopback, a warning when any is not, so loopback for TCP next to every interface for UDP is a warning); warnings in the last hour; whether Pi-hole uses Unbound as its upstream. Every `docker exec` runs a binary directly (`unbound-checkconf`, `drill`): the image is distroless and has no shell. A container that still runs the old mvance image is reported with the command that moves it. A note appears if the container still mounts the old audit shim, which this audit no longer needs |
| Suricata | Rules are loaded and at most 7 days old, compared to the second (exactly 7 days passes; older means the daily `suricata-update` is not running: see [Suricata upkeep](#suricata-upkeep)); the sizes of `eve.json`, `fast.log`, `suricata.log` and `stats.log` (a warning above 1024 MiB: nothing is rotating it; with rotation every 6 hours `eve.json` peaks near 400 MiB); `eve.json` is readable; alerts by severity from the current log, at most the last 24 hours and only since the last rotation, counted in its newest 16 MiB (a high-severity alert is a warning) |
| ntopng | The UI answers on `127.0.0.1:3000`; warns if it listens on more than localhost |
| Alertmanager | Healthy on `127.0.0.1:9093`; active alerts; Prometheus sends its alerts to it |
| ntfy | Healthy, checked on the address Docker publishes it on (read from the container with `docker port`, not assumed to be loopback); a warning if it is published on all interfaces (it has no login) or on no address at all |
| Fing agent | Container state (a missing container is a failure when the API key file exists, because the agent was set up here and is gone, and only a note when there is no key file); the local API on port 49090 answers; the API key file is not readable by others; device and online counts when the key can be read |
| Death Star Bridge | Answers on HTTPS port 8443; exactly one Bridge process runs, started by its full path (the crontab watchdog depends on that path); certificate expiry (warns under 30 days, fails when expired); the plain HTTP port 8080 answers locally and, from the Pi's LAN address, returns 403 for the UI and 200 or 404 for `/cast-announce.mp3`; an unauthenticated HTTPS request redirects to the passkey login; `/auth/status` must report a passkey enrolled and enrollment closed, and fails when the Bridge says it cannot read its passkey store; the CA key file has mode 600; [Cleanup](#cleanup) is whole (`cleanup.py`, the `/api/cleanup` route and the card, read from disk; all absent is a note); the Gatekeeper tab and `gatekeeper_tab.py` go together (read from disk; neither is a note), and the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper) itself is a separate machine the audit does not check; UFW has an inbound allow (or limit) rule that opens TCP port 8443, on its own, in a list such as `8443,8080/tcp` or in a range (a UDP-only, deny or outbound rule does not count). If firewall rules cannot be read with `sudo -n`, the audit reports that it could not check them rather than passing silently |

**Optional parts** (also with `--security`; described under [Outside This Repo](#outside-this-repo-the-bridge-local-ai-tor-and-netscan)). Each one that is not there is one `[INFO]` line, `... not found - optional, so its absence is not a problem`, and counts for nothing:

| Section | Checks |
|---------|--------|
| Local AI | Ollama: `ollama.service` active and enabled (else a warning), listening on localhost only (any other address is a **failure**; nothing listening is a warning), and the model `qwen3:4b-instruct-2507-q4_K_M` in its list, asked on `127.0.0.1:11434` (`/api/tags`). Missing Ollama is a warning only when the Bridge has Reactor Core. The Bridge's Reactor Core and Eye tabs, read from `index.html` and their modules on disk (a tab without its module, or a module without its tab, is a warning). The Eye's model files (a missing or empty one is named). The idle watchdog's `eye_cleanup.py` line in this user's crontab (a comment does not count; a crontab that cannot be read is a note) |
| Tor proxy | Running (`tor@default`, or `tor.service` where there is no such unit); SOCKS port 9050 listening on localhost and tailnet addresses only (any other address, `0.0.0.0` or `::` included, is a **failure**); `torrc`, and every file it `%include`s (folders and `*`/`?` patterns as Tor reads them), configures no `ORPort`, `DirPort` or `ExitRelay 1` (a relay is a **failure**; an included file that is missing, unreadable, relative or includes itself leaves the check unverified, a warning) |
| Network scan | `netscan/nightly-scan.sh` in this user's crontab (else a warning) and a `scans/scan-*.xml` in `~/netscan` (or `DS_AUDIT_NETSCAN_DIR`) at most 2 days old (compared to the second, so 2 days 23 hours is too old; none or older is a warning) |
| Image CVE scan | Only where the [image monitoring](#image-cve-monitoring) is present (its script in `~/image-scan` or `DS_AUDIT_IMAGE_SCAN_DIR`, one of its reports in the Bridge's folder, or its cron job); read from the two reports, nothing is run. A daily and a weekly `image_monitor.py` job in this user's crontab. The last scan at most 48 hours old, with an updated Grype database, covering at least one running or cron image. An image the manifest names with another `image_id` than the scan's (rebuilt or recreated since, or an ID missing) warns as unknown until a rescan, and its old findings are not reported. Each running or cron image with a fixable critical or high CVE, or a known-exploited (KEV) one, warns; a scan that failed for an image, upstream drift, a re-pushed tag, an upstream that could not be checked or was never compared, an old image and a browser behind Mozilla warn too ("never compared" includes a local build with no registry). A missing, unreadable, old or empty report is **unknown** (a warning), never an all-clear. So is a report marked because the monitor's last run failed (`inventory_error`): one warning with the error, the kept findings still warn, and the marked report is not passed |

The crontab is the one of the user who runs the audit, so run it as the Bridge's user, not through `sudo` or from root's cron, when these checks matter.

**System hardening** (also with `--security`; `status.sh` shows these lines too):

| Check | What the audit says |
|-------|---------------------|
| Journal | Persistent (`Storage=persistent`, `/var/log/journal` present) is a pass; a volatile journal means no log history before the current boot and is a warning. The **effective** limits are judged too, whichever file sets them: a `SystemMaxUse` below 500M or a `MaxRetentionSec` below 30 days (what `setup.sh` writes) is a warning that says how to find the file (the retired `clean.conf`, 100M and 7 days, sorts after `99-persistent.conf` and wins). A limit nobody sets is journald's own generous default and passes; `MaxRetentionSec=0` (no time limit) passes; a value the audit cannot read is a note |
| Console autologin and sudo | A tty1 autologin drop-in (`/etc/systemd/system/getty@tty1.service.d/*.conf`) is a **failure**, worded more strongly when any `NOPASSWD` sudoers rule exists too: anyone with a keyboard and a monitor is then one command from root. A `NOPASSWD` rule on its own is only a note (it is yours to keep, and it is what makes autologin dangerous); sudoers files the audit cannot read are a note |
| Raspberry Pi Connect | Reports its state: a running or enabled Connect is a warning (it holds an outbound cloud connection and is a remote-access path), installed-but-off or not installed is a pass. The audit looks at the `rpi-connectd` process (any user's) and at the links that enable it: the `rpi-connect*.service` and `rpi-connect-wayvnc-watcher.path` units under every user's `~/.config/systemd/user`, `/etc/systemd/user` and the system manager, because `rpi-connect status` can say "not running" while the daemon is connected. Other users' homes are read as root; without it the pass says they were not looked at |
| UFW port 3000 | A leftover allow rule for port 3000 (ntopng listens on `127.0.0.1` only) is a warning; `./update.sh` removes a rule for 3000 alone. A note when UFW is missing, inactive or unreadable without a password |
| SSH | X11 forwarding on is a warning (the setup writes `/etc/ssh/sshd_config.d/99-hardening.conf` with `X11Forwarding no`). That is the only SSH setting the audit looks at: the others `setup.sh` makes (root login, key login, `AuthorizedKeysFile`) are described under [System Hardening](#system-hardening) and are not audited |
| ModemManager | Enabled or active is a warning (there is no modem) |

**Disk encryption** (also with `--security`; see [Encrypted Root and Remote Unlock](../../README.md#encrypted-root-and-remote-unlock) for the layout). The machine counts as encrypted when `/` is on a dm-crypt mapping (directly or under a logical volume) or `/etc/crypttab` sets one up for `/` (the one `/etc/fstab` mounts `/` from, or, unless fstab names `/` by its partition or disk, one with the `initramfs` option). Otherwise the section is one `[INFO]` line. Everything expected is read from the machine itself and compared; nothing machine-specific is stored in the repo.

| Check | What the audit says |
|-------|---------------------|
| Root and crypttab | A **failure** when `/` is not on the mapping crypttab sets up, crypttab has no entry for the mapping, its source (UUID, PARTUUID, LABEL, PARTLABEL or path) is not the container `/` is opened from (a note when it cannot be compared), or it lacks the `initramfs` option |
| LUKS header (root) | A **failure** for LUKS1 or no header, a cipher other than `aes-xts-plain64`, a keyslot KDF other than Argon2id, or fewer than two keyslots in use (no recovery). Only the cipher, the KDF and the slot count leave `cryptsetup luksDump --dump-json-metadata` |
| Initramfs hooks | A **failure** when `/etc/initramfs-tools/hooks/tailscale` or `pi-encryption-modules` is missing or not executable: the next rebuild would drop part of the unlock |
| Boot settings | A **failure** for what makes the firmware load other files than the ones checked: `include` in `config.txt`, `os_prefix`, `ramfsfile`, `boot_ramdisk=1`, two initramfs files, `kernel`, `initramfs`, `auto_initramfs` or `cmdline` under a filter that cannot be decided from the file (serial number, EDID, GPIO, boot variable or a compute-module variant), or an `autoboot.txt` that picks the boot partition. The boot image and command line are then not checked |
| Boot image | The initramfs the firmware loads (from `config.txt`: an `initramfs` line, or `auto_initramfs=1` and the kernel's name). A **failure** when it lacks Dropbear, the Tailscale daemon or state, `cryptsetup`, a key in `authorized_keys`, the mapping in its `cryptroot/crypttab` (naming the right device) or the modules of the kernel the firmware loads, whatever the image is called (an image without any module tree included), or cannot be read. A **warning** when the source in its `cryptroot/crypttab` cannot be compared with the container (or `/` is not on the mapping now). Only the number of keys is printed. A **warning** when the boot partition's kernel is not byte for byte one of the installed `/boot/vmlinuz-*`, as raspi-firmware copies it (a copy cut short would not boot) |
| Kernel command line | A **failure** when the `root=` of the first line of `cmdline.txt` (or the file `config.txt` names) does not name the encrypted root by its path, UUID or label (a `PARTUUID` names a partition); a note when it cannot be told |
| EEPROM boot order | `BOOT_ORDER` `0xf146` passes on a Pi 5; a network-first order, another order or none is a warning. A note on other boards or when it cannot be read |
| `pi-backup` user | If present: **failures** when its password is not locked (`passwd -S` other than `L`) or a key lacks `command=` or a `from=` that keeps some address out (a wildcard-only pattern, `0.0.0.0/0`, `::/0`, a network wider than /8, /7 for IPv6, or exceptions alone restrict nothing); no key at all is a warning. Absent is a note |

**Rest of the Pi** (only in a full audit):

| Section | Checks |
|---------|--------|
| Pi vitals | CPU temperature; throttling and under-voltage from `vcgencmd get_throttled` (a warning for a flag that is set now or since boot, a note when `raspi-utils` is not installed or when the flags cannot be read: the device is root-only on the Pi, so the audit asks `sudo -n` when the plain call fails, and says so when that is not possible either); the NVMe drive's SMART data from `smartctl` or `nvme` (a **failure** for a critical warning, a health result other than PASSED or spare capacity below its threshold; a warning for media errors or 90% used or more, **and for a reading that lacks a value the verdict rests on**, which is never reported as healthy; a note when the tool is missing or root is needed); the EEPROM version, **check-only**: an available update is a note with the command to run yourself (`sudo rpi-eeprom-update -a`), and the audit never applies one; root filesystem use; available memory; 5-minute load |
| Containers | None stopped, restarting or unhealthy; the Docker restart count of every container (a warning for any that Docker has restarted more than 5 times since it was last started: one restart is not worth a warning on every run) |
| Pi-hole | Answers DNS on `127.0.0.1:53`; blocking is shown as an **information line** (on or off), never judged: turning it on and off is the owner's own switch, nothing re-enables it, and blocking being off alone still counts as healthy; the gravity database exists and is at most 10 days old, compared to the second (Pi-hole rebuilds it weekly, so 10 leaves room for a rebuild that is a few days late); the FTL log's "Connection prematurely closed" lines for today (a few dozen a day are background noise and pass, with the count shown; a warning above 100, a failure above 3000) |
| Prometheus, Grafana and the node exporter | Prometheus is ready and all targets are up (a failure when any is down; the message counts failed targets and names their jobs, so three failed ping targets are reported as three). Targets that have **not been scraped yet** are a note naming their jobs (the hourly speedtest shows as "unknown" until its first scrape after a restart). When **none** of the targets has been scraped, it is a note only while Prometheus has been up for under ten minutes (`PROM_FIRST_SCRAPE_GRACE=600`), and a warning with a `[FIX]` line after that, or when Prometheus's start time cannot be read, so scraping that never begins does not stay quiet. Grafana is healthy on port 3030; the node exporter answers on port 9100 |
| Tailscale | Connected; this Pi is offered as an exit node (a failure when it is not); no tailnet device is offline unexpectedly (every offline one is named, except the expected-offline devices described in the notes below, which are reported as expected). On an encrypted root an offline device tagged `tag:initramfs` (the node the initramfs joins as, offline while the Pi runs) is expected too |
| OS updates | A reboot is pending; package updates are waiting |

If Docker is not accessible the security checks fail with that reason. If no `internet-monitoring` container exists (also after `docker compose down`), the security services are skipped with a note.

### Secrets

The Fing API key is read from its key file (`~/network-dashboard/fing_api_key`), handed to `curl` on standard input and never printed or put on a command line. The Bridge's CA key is never read; only its file mode is looked at. Nothing of the Bridge's login is read either (its backdoor token, credential and session files): the audit only asks `/auth/status` whether a passkey is enrolled and enrollment is closed. Its `local_config.json`, which holds the gatekeeper API's token, is not read. The optional parts are checked through `systemctl`, the listening sockets, Ollama's local model list, the Bridge's page and module files, the model files' presence, `torrc` and the user's crontab; none of those holds auth material, and no crontab line is printed. On an encrypted root no passphrase is involved, and no key material, fingerprint or UUID is printed: the unpacked initramfs (which holds host keys and the Tailscale state) lives in a root-only or private temporary directory only while the audit counts the keys and reads its crypttab.

### Notes

- A fresh install shows a warning for "Pi-hole does not use Unbound yet" until you switch Pi-hole over. That is deliberate: see [Switching Pi-hole to Unbound](#switching-pi-hole-to-unbound).
- **There are two copies of the audit.** This script (put on the Pi by `push_to_pi.sh`, run by `status.sh`) and the `~/pi-audit.sh` that a cron job on the live Pi runs are separate files with their own output formats. Nothing keeps them in step: `push_to_pi.sh` never touches `~/pi-audit.sh`, `status.sh` never calls it, and the repo does not hold it. A change to one does not reach the other.
- The limits of the repo copy are variables at the top of the script: `FTL_CLOSED_WARN=100` and `FTL_CLOSED_FAIL=3000` (the FTL lines per day), `RESTART_WARN=5` (Docker restarts of one container), `GRAVITY_MAX_DAYS=10`, `SURICATA_RULES_MAX_DAYS=7`, `NETSCAN_MAX_AGE_DAYS=2`, `IMAGE_SCAN_MAX_AGE_HOURS=48` and `PROM_FIRST_SCRAPE_GRACE=600` (seconds after a Prometheus start in which "no target scraped yet" is only a note). If your cron copy uses other limits, set these to match.
- **Devices that are switched off on purpose.** `TAILNET_EXPECTED_OFFLINE` at the top of the script is a comma-separated list of tailnet device names (the names the offline warning shows, in any case). A listed device that is offline is reported as expected, with a `[PASS]` line that names it, instead of a warning on every run. The shipped value is the live Pi's, `stormtrooper`, which its owner switches off by choice. Any other offline device still warns. Edit that line to change the list. `DS_AUDIT_TAILNET_IGNORE=name,name ./pi-audit.sh` replaces it for one run, and an empty value (`DS_AUDIT_TAILNET_IGNORE=`) lists every offline device. Only the full audit checks Tailscale, and `status.sh` runs `pi-audit.sh --security`, so the list does not change what `status.sh` shows.
- **Severities.** Three checks are failures here, as they are critical (CRIT) in the cron copy on the live Pi: Prometheus targets that are down, an exit node that is not offered, and a missing `FingAgent` container on a Pi that has the Fing API key file. A Pi with neither the container nor the key file only gets a note for Fing, on purpose: the agent is optional, and a Pi that never had it has nothing to lose.
- **The exit-node failure is the live Pi's expectation, not a default of this repo.** `setup.sh` offers the exit node only when you say yes (its prompt defaults to No), but on a Pi where Tailscale is installed and connected the audit expects it, so one that declined sees a `[FAIL]` line there for good (a Pi without Tailscale only gets a note). To clear it, run the `sudo tailscale set --advertise-exit-node` the line prints and approve the exit node in the Tailscale admin console (if you declined both the subnet route and the exit node at setup, switch IP forwarding on too, in `/etc/sysctl.d/99-tailscale.conf`); to live without it, ignore that one line. The audit does not read the answer you gave at setup.
- The `DS_AUDIT_*` variables at the top of the script (ports, the Fing URL, the Bridge directory and key file, the netscan and image-scan directories, and `DS_AUDIT_ROOT`, a directory under which the system-hardening and Tor checks read the files they inspect) override its defaults. They exist for testing.
- **Blocking is not tracked.** Pi-hole blocking is the owner's own switch: the audit prints whether it is on or off as an information line and never warns about it, and no script re-enables it.
- **Known noise.** A Prometheus target scraped hourly (the speedtest) has no health until its first scrape after a restart and shows as "unknown": while other targets have health, that is a note naming the job (`N of M Prometheus targets have not been scraped yet`), never a failure; only a target that is **down** fails. If **every** target is still unknown, it is a note only during the first ten minutes after Prometheus started and a warning afterwards. The trickle of FTL "connection prematurely closed" lines is counted and passes, and only a count above `FTL_CLOSED_WARN` warns, so it is watched rather than treated as an outage.

---

## update.sh

### Purpose

Interactive updater. It updates the operating system, the Docker images of Pi-hole and the optional exporters, the whole monitoring and security stack and the Fing agent image, refreshes Pi-hole's blocklists (gravity) and PADD, and reports at the end anything that needs your attention. It also **brings an older install forward** to the current pinned images, contained ports, log limits and system hardening, safely and without breaking DNS: see [Pinned Images and the Migration](#pinned-images-and-the-migration) and [System Hardening](#system-hardening). The migration and the hardening are a no-op on an install that is already current (the compose file stays byte-identical and no backup is written), but a second run is **not** a no-op as a whole: every run full-upgrades the OS packages, pulls images, refreshes gravity, pulls the Fing agent's image, reinstalls the pinned PADD release and refreshes the Rich library. ntopng is rebuilt only when what it is built from changed, and Compose recreates only a container whose image or definition changed.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./update.sh
```

There are no command-line options. The script shows a legal disclaimer first (type `yes` to go on; anything else exits with `0`) and refuses to run as root. After the preparation steps it asks which method to use:

```text
1. Docker Compose method (faster, component-by-component)
2. Ansible Playbook method (complete refresh)
3. Cancel
```

### Before the menu

On an **encrypted root** the [unlock guard](#libboot_unlocksh) runs first, before the Rich installer: it checks both initramfs hooks, the boot settings, the current boot image and the kernel command line, stops before changing anything if any is wrong or cannot be told, and copies the boot partition's kernel, initramfs, device trees, `config.txt`, `cmdline.txt` and `autoboot.txt` to `/var/backups/deathstar-initramfs/`. After the upgrade (step 1), and again before the final checks, changed boot files are checked the same way; ones that could not unlock or boot the Pi (a boot kernel that is not a copy of an installed one included) are replaced by the saved files and the run exits `1`. A run that ends any other way checks them too. Without an encrypted root none of this happens.

1. `sudo apt update` and `sudo apt full-upgrade -y`. A failure here is only a warning.
2. Fastfetch, the Ansible virtual environment (another version than the pinned one is replaced by the pinned one; an environment broken by an OS upgrade is rebuilt), and the Tailscale connection with its UFW rules (`tailscale0` and `41641/udp`).
3. Docker. Without Docker only the updates that do not need it run (the internet-pi `git pull`, missing Ansible collections, firmware and kernel information, the EEPROM check). If Docker is installed but your user cannot use it, the script exits with `1`.
4. It detects which stacks are installed (Pi-hole, internet monitoring, and the optional Shelly, Starlink and AirGradient folders) and exits with `1` if there are none. The AirGradient folder is `~/airgradient-prometheus`, which internet-pi's current playbook does not create (AirGradient is only a scrape job there), so on a standard install that stack is never detected.

### After the menu: system hardening

Whichever method you pick, the operating-system side of the hardening is brought up to date first. It never asks a question and never changes how you log in:

- the persistent journal, SSH X11 forwarding off, ModemManager off and the diagnostic tools (`nvme-cli`, `smartmontools`, `raspi-utils`, `rpi-eeprom`), as in [System Hardening](#system-hardening);
- a stale UFW rule for port 3000 is removed when it is a rule for 3000 alone (IPv4 and IPv6; the rules are saved to `~/.deathstar-backups` first). A rule that lists other ports together with 3000, or a range that covers it, is left in place, because deleting it would close the other ports: it is reported, and the update records it as a problem (in the "needs your attention" list as `System hardening: ...`), so it cannot report success while 3000 is still open through it. Every other rule, including the ones for the Bridge, Tor and Fing, is left exactly as it is;
- the Docker log defaults are merged into `/etc/docker/daemon.json` (no Docker restart);
- the two Suricata cron jobs are installed when you have none (see [Suricata upkeep](#suricata-upkeep));
- the [image CVE scan](#image-cve-monitoring)'s two cron jobs are added where it was deployed and no job runs it yet;
- the console autologin is **not** changed on a running system, and Raspberry Pi Connect is **not** turned off if you turned it on: `pi-audit.sh` reports both.

A step that fails lands in the "needs your attention" list as `System hardening: ...`.

### Option 1: Docker Compose

1. **Pi 5 optimisations** are verified (a missing `gpu_mem=16` is added without asking; the memory cgroups only after a prompt; a file is copied to `<file>.backup.<timestamp>` before it is changed, and left as it is if that fails), and the stack hardening is re-applied without restarting anything. The same pass moves the known-old definitions in the compose files forward (pinned images, log limits, contained exporter ports, a node exporter that is not privileged); a definition it does not recognise is reported and left alone.
2. **Pi-hole**: the image is pulled and Pi-hole is brought up with it, then the script waits for DNS to answer and refreshes gravity (`pihole -g`). If DNS does not answer in time you get an error and gravity is skipped.
3. **Monitoring stack** (Prometheus, Grafana, the exporters and the five security services): see below.
4. **Shelly, Starlink and AirGradient** stacks, if installed: in each folder `docker compose pull`, then `up -d --no-deps`, a 5 second wait and a check that something is up. **This repo does not pin these**: they are not in the version list, the migration and `integrity-check.sh` ignore them, and whatever image the folder's compose file names is what is pulled (internet-pi's Shelly exporter has a floating tag, its Starlink exporter a fixed one). A failed pull or restart is a warning, and the next stack is tried. Where they listen is in [Common System Requirements](#common-system-requirements).
5. **Docker cleanup**: unused images are removed (like `docker image prune --all -f`) and the disk usage is shown. The locally built ntopng image stays because its container uses it. If you ever remove it, `update.sh` rebuilds it (it cannot be pulled back: there is no registry image). The cleanup never removes the image the Unbound move replaced, any `mvance/unbound-rpi` image (see [The Unbound move](#the-unbound-move): with DNS down the Pi could not pull it again) or any image tagged `rollback` (the copies of Suricata or ntopng kept before an update).
6. **Fing agent**: if a container named `FingAgent` exists, its image `fing/fing-agent:latest` is pulled. The running container is never touched. If it runs an older image than the one just pulled, the "needs your attention" list says to recreate it yourself, because its settings (including the API key) are not something this script knows or prints. This step runs **after** the cleanup on purpose: no container uses the newly pulled image until you recreate the agent, so a cleanup after the pull would delete the update again. The Fing agent is the one image `update.sh` pulls on purpose as a floating `:latest` (it is started outside Compose and is not in the version list). The speedtest exporter's `latest` tag is pinned by digest, and the optional Shelly exporter's `php:8-apache` is whatever internet-pi's template names (see [Containers outside the list](#containers-outside-the-list)).
7. **PADD**: the pinned release is installed again, checked against its SHA-256; a download that does not match leaves the installed copy.

### Option 2: Ansible playbook

A complete refresh, **for an install that follows internet-pi's own layout**. When `~/internet-monitoring/docker-compose.yml` defines Unbound, Suricata, ntopng, Alertmanager or ntfy by hand (the live Pi's does), the playbook would replace that file and drop those definitions, so option 2 is refused ("The playbook was refused - choose 1 or 3") and you are sent to option 1: see [The playbook guard](#the-playbook-guard). Otherwise the order is:

1. `git pull` in `~/Repo/internet-pi` (a failure only warns and the existing version is used), then `ansible-galaxy collection install` without `--upgrade` (the pinned Ansible brings the collections internet-pi asks for), and the Pi-hole stack's compose file is protected from the playbook.
2. A copy of `~/internet-monitoring/docker-compose.yml` is kept, and an old Unbound that the compose override declares is moved to the pinned image **before** the playbook runs (the checked move below; an Unbound declared in `docker-compose.yml` refuses the playbook altogether). When the move is blocked or rolled back, or its rollback fails, the playbook still runs: it does not change Unbound, and the outcome is listed in "needs your attention".
3. The security services' compose override is set aside (the playbook starts the stack with `build: never`, which cannot start an image that is not built yet), and the playbook itself runs. A failure puts the override back and exits with `1`.
4. After a successful playbook the stack hardening is re-applied to the file the playbook just wrote (so it cannot undo the pinning, the log limits or the port containment), definitions it left alone are reported, and the security stack's compose override is put back (checked again, and never declaring an Unbound that was not moved: see [The Unbound move](#the-unbound-move)).

Gravity, the monitoring stack and the Fing agent image are updated afterwards as in option 1 (this method runs no Docker cleanup). A file the playbook renders from its own template defines only what internet-pi ships: a service that is not one of the five security services and that you added to the base file by hand is not in the file the playbook writes (the copy taken before is where to find it again).

### How the monitoring stack is updated

The monitoring stack update is built so that one failing service never skips the others:

1. Missing configuration files of the security services are installed (existing ones are left as they are, with the narrow exceptions listed under [Safe to Re-run](#safe-to-re-run)).
2. **An old Unbound is moved first**, in the checked order described in [The Unbound move](#the-unbound-move) (a no-op when Unbound already runs the pinned image). Only then is the compose override made sure of, so it can never declare an Unbound the move did not verify.
3. **ntopng is built locally, never pulled, and only rebuilt when something changed.** The pinned `.deb` packages are fetched, and the image is built with `docker compose build --pull ntopng` (`--pull` refreshes the Debian base image) when the files in `~/internet-monitoring/ntopng/`, its `build:` definition or the base image's digest at the registry differ from the last build that fetched the base image (recorded in `~/internet-monitoring/ntopng.build-inputs`; a build by `setup.sh` records nothing, so the next update builds once more), or its image is gone. A registry that cannot be asked is not a change. A definition other than the shipped one (`context: ./ntopng` with its `Dockerfile` and nothing else) is built on every update, because only that one can be read. If the packages cannot be fetched, the rebuild is skipped, the problem is recorded, and the ntopng that is running keeps running. ntopng is excluded from every pull **by name**, not by whether its compose entry has a `build:` section (an entry without one is neither built nor pulled, and the run says so). See [ntopng is built locally](#ntopng-is-built-locally).
4. **Every other service is pulled on its own**, one at a time. A failed pull is recorded and that service keeps its current image. A service the migration holds back (a Prometheus whose scalar `command:` still carries the `--web.console.*` flags) is not pulled either, and keeps the image it has; step 6 makes sure the start does not pull it.
5. **Unbound is validated before it is started or recreated.** `unbound-checkconf` checks the files in `unbound/custom.conf.d/` together with the image's own configuration, in a throwaway container of the pinned Unbound image (its `unbound-checkconf` binary is run directly: the image has no shell). If the configuration is invalid, or cannot be checked in the image, Unbound is **not** restarted and the problem is reported (a `unbound-checkconf` installed on the Pi can find fault, but its pass does not count). If it is valid and a file in `custom.conf.d/` was edited after the running container started, Unbound is **recreated** to apply it, because Compose alone would leave the old configuration running when the image is unchanged. An update that changed nothing never recreates Unbound.
6. The stack is started with `docker compose up -d --no-build`, in two groups when that matters. **"Never pulled" holds for the start as well as for the pull**, because `docker compose up` downloads an image that is missing: ntopng (a local build; on a Pi that defines it by an image alone, still never pulled), any service whose compose entry has a `build:` section and a service the migration holds back are started first on their own with `--pull never --no-deps`, so a missing image of theirs is a failed start with a command to look into it (`... up -d --no-build --pull never <service>`), not a download. The other services start afterwards with `--no-deps`, so on a fresh install their images still arrive with the start. If a group fails to start, its services are started one by one so one broken service does not block the rest. A service whose image string was moved to a pinned one is recreated once, because Compose sees a changed definition; the next run finds nothing to do.
7. If Unbound was recreated by an edit and Pi-hole uses it as its upstream, the "needs your attention" list says to run `docker restart pihole` if DNS stops answering (the checked move restarts Pi-hole itself).
8. Prometheus is connected to Alertmanager if it is not already.

### Result

After a 10 second wait the script checks Pi-hole, Grafana, Prometheus and the five security containers. It ends with either:

- `Death Star Pi Update Complete!`, or
- `Death Star Pi update finished, but N item(s) need your attention:` followed by a list of what went wrong (a failed monitoring or Fing pull, ntopng not rebuilt, an invalid Unbound configuration, an older Fing container, and so on). A failed Pi-hole or optional-stack pull, or Pi-hole not answering DNS, is only printed where it happens.

Then it prints the access URLs. On a Pi 5 where the optimisations were applied it offers a reboot.

### Exit Codes

- `0`: finished (with or without items that need attention), cancelled, or you did not accept the disclaimer
- `1`: run as root or on the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper) (nothing has been done), `lib/config.json` cannot be read (no `jq` or no file; nothing has been done yet, see [config_loader](#libconfig_loadersh)), Docker not usable, no installed services found, a playbook failure, the unlock guard of an encrypted root stopped the run or put the boot files back, or `lib/security_stack.sh`, `lib/system_hardening.sh` or `lib/boot_unlock.sh` missing
- Without Docker (only the other updates run): `2` when an EEPROM update is available, else `1` when one of those checks fails

---

## remove.sh

### Purpose

Removes what `setup.sh` installed, in two steps so nothing goes by accident: the first run only writes a removal plan, you choose what to remove in that file, and the second run carries the plan out after you type a confirmation phrase.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./remove.sh                              # 1st run: accept the terms; writes the plan, removes nothing
nano ~/deathstar_removal_config.json     # set "enabled": true for what you want removed
./remove.sh                              # 2nd run: shows the plan, asks for confirmation, removes
```

There are no command-line options. Every item in the plan starts as `"enabled": false`. The script refuses to run as root, even on the first run that only writes the plan. It needs `jq` (to load `lib/config.json` and to read the plan) and `lib/config.json`; without either it stops with `1` before writing or removing anything.

On the second run the confirmation screen lists the selected actions by category, including when a whole category is enabled, and asks you to type exactly `EXECUTE REMOVAL PLAN`. It does not list Docker complete removal unless that dangerous child is selected, because the whole infrastructure category deliberately excludes it. A selected parent with no actionable child is identified as a no-op. Anything other than the exact confirmation cancels and nothing is removed. If no item is enabled it says so and exits. When the removal is done it deletes the plan, so the next run writes a fresh one. If the plan is not valid JSON the script exits with `1`; delete the file to get a new one. A removal that leaves something undone says so and exits `1` (see [Exit Codes](#exit-codes-2)).

On an **encrypted root** the second run is under the [unlock guard](#libboot_unlocksh), as `update.sh` is: it stops before anything when the remote unlock is already broken, and checks what the removal's package operations changed before its reboot and when it ends.

`REMOVE_ALL=false` near the top of `remove.sh` is a safety switch. Set to `true`, the first run writes the plan with **every** item enabled (still removing nothing), and the second run rewrites your plan file with every item enabled, whatever you had edited, including Docker's complete removal and the automatic reboot, and carries it out **without** the `EXECUTE REMOVAL PLAN` question (the terms question of the first run is skipped too). Leave it `false` unless that is exactly what you want.

### The Removal Plan

`~/deathstar_removal_config.json` holds a short description, instructions and a `removal_tree`. Set `enabled` to `true` on a whole category to include what it covers (with the exceptions below), or on single items; the sub-items under a service are never read. What the script acts on:

| Category | Item | What removing it does |
|----------|------|-----------------------|
| `services` | `pi_hole` | Stops Pi-hole, removes its containers and volumes, deletes `~/pi-hole`. DNS filtering stops, so update your router's DNS first |
| `services` | `internet_monitoring` | Stops and removes the **whole monitoring stack: Grafana, Prometheus, the exporters and the five security services (Unbound, Suricata, ntopng, Alertmanager and ntfy)**, with their volumes, then deletes `~/internet-monitoring` and takes setup's Suricata and [image CVE scan](#image-cve-monitoring) cron jobs out of your crontab (`~/image-scan` stays) |
| `services` | `shelly_monitoring`, `starlink_monitoring`, `airgradient_monitoring` | The same for each optional stack |
| `infrastructure` | `internet_pi_repo` | Deletes `~/Repo/internet-pi` |
| `infrastructure` | `docker`: `cleanup_resources` | Cleans up unused Docker resources. The Fing agent stays (see below), and so do rollback images (any tag saying `rollback`, and the image the Unbound move replaced). Enable `docker` as well: a child on its own is skipped (see below the table) |
| `infrastructure` | `docker`: `remove_completely` | **Danger:** removes Docker itself, and with it every container including the Fing agent, every image (rollback copies included) and volume, and `/etc/docker`. It also takes setup's image scan cron jobs out, since there is nothing left to scan. Run again after the `docker` command is already gone, it still purges Docker packages that are left and removes Docker's folders. Enabling the whole `infrastructure` category does **not** include this item. Enable `docker` as well as this child: on its own it is skipped (see below the table) |
| `infrastructure` | `ansible` | Removes the Ansible virtual environment, setup's `ansible`, `ansible-playbook` and `ansible-galaxy` links in `/usr/local/bin` (also when they dangle and no `ansible` command is found), collections and configuration, and the Ansible packages installed from the system |
| `system_modifications` | `hostname` | Restores the original hostname (default `raspberrypi`) |
| `system_modifications` | `rpi_connect` | Only if setup installed Connect (you opted in with `DS_ENABLE_RPI_CONNECT`): removes `rpi-connect-lite` and restores a `rpi-connect` that was there before. If you did not opt in, setup changed nothing and so does this item; a Connect you turned on yourself is yours to turn off (`rpi-connect off`). With no record of your answer (say, the state file is gone), it removes `rpi-connect-lite` whoever installed it. This child alone does not trigger the system-modifications step; enable the category or another actionable item along with it |
| `system_modifications` | `pi5_optimizations` | Reverts the boot configuration and GPU memory changes (Pi 5 only), restoring the original pre-setup backups. Restores the previous boot target if it was recorded; otherwise leaves the current target alone. On an encrypted root setup's old `cmdline.txt` and `config.txt` are **not** put back (they predate the encryption); only setup's own settings are taken out, after copying each file to `*.pre-remove`. It also removes the `padd` alias from `~/.bashrc` |
| `system_modifications` | `padd` | Removes PADD from the Pi-hole container and the `padd` alias from `~/.bashrc` (`padd-simple` stays). A stopped Pi-hole container cannot be cleared, so the run reports PADD as not removed: start it (`docker start pihole`) and run again |
| `system_modifications` | `docker_group` | Removes your user from the `docker` group (log in again afterwards) |
| `system_packages` | (category) | Removes `vim`, `htop`, `iotop`, `unzip`, `net-tools` and `dnsutils` (on trixie the `bind9-dnsutils` package that provides it, so `dig` goes); `git`, `curl`, `wget` and `python3-pip` are kept |
| `cleanup_files` | (category) | Removes the state files (`~/.deathstar_setup_state`, `~/.deathstar_config`), temporary files, internet-pi's `config.yml` and the `~/Repo` directory if it is empty. It deletes `docker-compose.yml` and `.env` only from stacks selected for removal; files in kept stacks survive |
| `system_reboot` | (item) | Reboots 5 seconds after the removal, without asking (Ctrl+C cancels) |

**Parents and children.** Enabling `services` removes each whole service; its `containers`, `configuration` and `data` sub-items are not separate choices. Enabling `infrastructure` cleans up Docker resources, removes Ansible and the internet-pi repository, but deliberately excludes `docker` → `remove_completely`. To remove Docker, select the `docker` parent and the `remove_completely` child. The `docker` parent alone does nothing. A Docker child enabled alone is not enough either: the infrastructure step only starts when `infrastructure`, `docker`, `ansible` or `internet_pi_repo` is enabled. The system-modifications step starts for its category or one of `hostname`, `pi5_optimizations`, `padd` or `docker_group`; `rpi_connect` alone is not a trigger. The confirmation list identifies no-op selections instead of presenting them as actions.

**Boot files.** `setup.sh` and `update.sh` copy `cmdline.txt` and `config.txt` to `<file>.backup.<timestamp>` before they change them. The oldest copy predates setup; a later one (from a run after `--reset`, or from an update) can hold the tuning. For each file, `remove.sh` restores the oldest copy it has not used before; after a successful restore it lists every copy then present in `<file>.restored-backups`, next to the file, and deletes the one it restored. A listed copy is never restored again, so a second removal cannot bring setup's tuning back. When neither file has a copy left to restore, it removes only setup's own settings (`gpu_mem=16` and the memory cgroup parameters), but leaves a file that an earlier removal restored exactly as it is: setup and update copy a file before they tune it, so neither has tuned that one since, and those settings in it are yours. A restore that fails lists and deletes nothing, so the next run tries again. When only one of the two files has a copy and the other still holds setup's setting, the run reports that file as not restored, and the next run takes the setting out. The new list (the earlier names and the new ones) is staged in `<file>.restored-backups.<random>` next to the old one and renamed over it; if any step of that fails, the old list is unchanged and the restored copy is kept. A list that exists but cannot be read, or a `sudo` that fails while looking for it, is not taken for an empty one: nothing is restored into that file, it is not cleaned by hand either, the run says the Pi 5 removal is incomplete and `remove.sh` exits `1` when it ends (see Exit Codes below). Fix what the message names and run `./remove.sh` again (it writes a fresh plan). On an encrypted root no copy is restored, and setup's settings are always removed.

### The Security Stack Is Removed With the Monitoring Stack

The five security services run inside the monitoring stack, so removing `internet_monitoring` **removes all five**: their containers, volumes (Suricata logs, ntopng data, Alertmanager and ntfy data) and the files in `~/internet-monitoring`, including your edits to the files in `unbound/custom.conf.d/`. Keep a copy first if you want it. The plan's instructions, its impact text and the confirmation screen all say so.

- The script checks afterwards that no container or volume of the project is left, and reports `removed`, `incomplete` (with the `docker rm -f` or `docker volume rm` command) or that it could not check because Docker is not reachable. Anything but `removed` makes the run exit `1`.
- If Pi-hole uses Unbound as its upstream, DNS stops working once Unbound is gone. The script warns about it and prints the command that points Pi-hole at public resolvers, `docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'`. It never changes Pi-hole's settings itself.
- The locally built ntopng image stays on disk until the Docker cleanup item runs.

### What Is Left in Place

`remove.sh` never removes:

- the **Death Star Bridge**: its files, its crontab entries and its firewall rule (the script never touches the Bridge's crontab lines or any firewall rule),
- the **Fing agent**: the `FingAgent` container, image and volumes,
- the **image scan's state** in `~/image-scan/` (the monitor, its tools, SBOMs and Grype database), its two reports in the Bridge's folder, and, through the Docker cleanup, the **rollback images**,
- **the disk encryption** of an encrypted root: the LUKS container, `/etc/crypttab`, the initramfs hooks, Dropbear's initramfs config, the `pi-backup` user and the EEPROM boot order. No item of the plan reaches any of them, and on such a Pi no item runs `apt autoremove` (which could remove a package the unlock needs),
- **`pi-audit.sh`**,
- the boot-file copies it did not restore, and the `<file>.restored-backups` lists, on the boot partition (see [The Removal Plan](#the-removal-plan)), and
- the **system hardening** that `setup.sh` and `update.sh` applied: the journal and SSH drop-ins, ModemManager being off, the diagnostic tools, the Docker log defaults in `/etc/docker/daemon.json` (which `remove_completely` deletes with the rest of `/etc/docker`), the UFW rules and the removed console autologin. These are safe to keep (they are on a DNS server for good reasons), and [System Hardening](#system-hardening) says how to undo each one: a file to delete or restore, or one command. The UFW rules from before the reset are saved in `~/.deathstar-backups/`, and so is `ufw-pending.txt` when a rule could not be put back; `remove.sh` never deletes that directory, so a leftover pending file is tried again by a later `./setup.sh`.

The exception is the two **Suricata cron jobs**, because they run from `~/internet-monitoring` and would fail every night once `remove.sh` has deleted it. When that directory is gone, `remove.sh` saves your crontab to `~/.deathstar-backups/crontab.<timestamp>` and removes exactly the lines `setup.sh` and `update.sh` added: a `# deathstar-pi-hole-setup: Suricata ...` comment followed by a job that runs from that directory. Every other line stays as it was, a job of your own that names `internet-monitoring` is reported, and a crontab it cannot read (cron not allowed for you, a locked spool) is left alone (and the removal is reported incomplete). The [image CVE scan](#image-cve-monitoring)'s two jobs go the same way (only a `# deathstar-pi-hole-setup: image CVE scan` comment followed by a job that runs `~/image-scan/image_monitor.py`), since setup adds them only next to the monitoring stack.

**The local-AI layer, Tor and netscan** are never touched: Ollama, its unit and models, the Bridge's `eye-assets/`, the idle watchdog's and netscan's crontab lines, `~/netscan/` and Tor's configuration. Some selected items can still take away what they use: `system_packages` removes `dnsutils` (the Bridge's Security tab and Reactor Core's `/dns` use `dig`), `docker_group` stops the Bridge from asking Docker, and removing the monitoring stack removes the Suricata container that netscan's rule update and the Bridge's Security tab use.

The Docker cleanup is careful with the Fing agent and with rollback images. A running `FingAgent` is never touched by it. If it is stopped, the cleanup only removes unused images, volumes and build cache, so the stopped container, its image and its volumes survive. When an image is tagged `rollback` (or is the one the Unbound move replaced), it does the steps of `docker system prune` one by one and keeps those images. Only `remove_completely` takes them away, because it removes Docker.

### Exit Codes

**The contract: `0` only when everything selected was actually removed or restored.** A run that finishes with any part undone lists it under `Not removed or restored:`, says `Death Star Pi removal is INCOMPLETE` instead of reporting success, and exits `1`. The rest of the plan is still carried out. Fix what the list names and run `./remove.sh` again (it writes a fresh plan, so select those items again). What counts as undone:

- a selected service whose directory, containers or volumes are still there (checked after every step, also when the directory was already gone, so a rerun does not pass over leftovers), or that could not be checked because Docker is not reachable
- the internet-pi directory still there, a Docker prune that failed, Docker not reachable for the cleanup (unless Docker itself is being removed), a Docker package purge or directory removal that failed or a `docker`/`containerd` package still installed, and Ansible's files, links or package still there
- Suricata or image scan cron jobs that could not be removed (crontab unreadable, unsaveable or unwritable)
- a hostname, `/etc/hosts`, boot file, boot target, memory cgroup or `gpu_mem` setting, PADD (a failed delete in the container, or a stopped Pi-hole container), `docker` group membership or Raspberry Pi Connect change that did not happen, a list of used boot-file copies that cannot be read or written, or a boot file with setup's setting and no pre-setup copy (the next run takes the setting out)
- a package apt could not remove, a cleanup file that could not be deleted, and a reboot that failed

When something could not be restored, `cleanup_files` keeps `~/.deathstar_setup_state`, which holds the old boot target and what Raspberry Pi Connect was before, so that the next run can finish; that is listed too.

- `0`: everything selected was removed or restored, or the run stopped where there was nothing to do: the first run wrote the plan, you declined the terms or the confirmation, or no item was enabled. A selection the plan treats as doing nothing (a child without the parent that runs it) is not a failure.
- `1`: the removal is incomplete (above), or it refused to run as root or on the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper), a required library is missing, `lib/config.json` cannot be read, the plan is not valid (or `REMOVE_ALL` could not rewrite it), or the unlock guard of an encrypted root stopped the run. A run that reboots may be ended by the reboot before you see its status; the summary printed before the reboot already lists what is undone.

---

## Security Stack

The security stack is five services that `setup.sh` installs, `update.sh` keeps current, `status.sh` checks and `remove.sh` removes together with the monitoring stack. They run in the same Docker Compose project as Prometheus and Grafana (`~/internet-monitoring`).

| Service | Container | Image | Reachable on | What it does |
|---------|-----------|-------|--------------|--------------|
| Unbound | `internet-monitoring-unbound-1` | `klutchell/unbound` | Port 5335 on the Docker network `internet-monitoring-back-tier` only. **No host port** | Validating, recursive DNS resolver with DNSSEC; only Pi-hole talks to it |
| Suricata | `internet-monitoring-suricata-1` | `jasonish/suricata` | Host network, on the capture interface | Intrusion **detection**: raises alerts, blocks nothing |
| ntopng | `internet-monitoring-ntopng-1` | `ntopng-arm64`, built locally | `127.0.0.1:3000` (host network) | Traffic analysis |
| Alertmanager | `internet-monitoring-alertmanager-1` | `prom/alertmanager` | `127.0.0.1:9093` | Routes Prometheus alerts to ntfy |
| ntfy | `internet-monitoring-ntfy-1` | `binwiederhier/ntfy` | Port 8085 on the Pi's **tailnet address only** (`NTFY_BIND_ADDRESS`), no login | Push notifications, topic `deathstar-alerts` |

The tags are not repeated here. Every tag (these five and the rest of the stack) is written once, in `lib/stack_versions.sh`, and the main README's [Pinned images](../../README.md#pinned-images) table is generated from it: see [Pinned Images and the Migration](#pinned-images-and-the-migration).

The template makes the same choices as the live Pi where they matter: Unbound publishes nothing, ntfy is bound to the tailnet address, Suricata keeps its state in the bind mounts `./suricata/etc`, `./suricata/lib` and `./suricata/log`, ntopng's Redis stays on port 6379 (started with `--dont-change-user`) with its dump in `/var/lib/ntopng/dump.rdb`, Suricata stays detection-only (never inline), and every container's log is capped at 3 files of 10 MB (Docker's `json-file` driver, `max-size: 10m`, `max-file: 3`) so a chatty container cannot fill the disk. The template spells that logging block out for each service instead of using a YAML anchor: the renderer copies single services into the override file, and a top-level anchor would not travel with them.

A complete install runs 10 containers in the `internet-monitoring` project (`prometheus`, `grafana`, `nodeexp`, `ping`, `speedtest` and the five above) and 2 in the Pi-hole project (`pihole`, `pihole-exporter`). The [Fing agent](#fing-agent-and-bridge) is a 13th container that is not part of either project. Check that Compose accepts it with `cd ~/internet-monitoring && docker compose config --quiet` (silent when it does).

### How the Services Are Added

internet-pi owns `~/internet-monitoring/docker-compose.yml` and rewrites it on every playbook run, so the security services are not put in that file. Instead:

- `setup.sh` and `update.sh` write the services the base file does not define to `~/internet-monitoring/docker-compose.override.yml`, which Compose merges automatically. The definitions come from `stack/internet-monitoring/docker-compose.security.yml`. The override starts with the line `# Generated by deathstar-pi-hole-setup (lib/security_stack.sh) - do not edit`.
- A file without that marker line is never modified. A service the base file already defines (as on a Pi where they were added by hand) is never **added** or replaced: when the base file defines all five, no override is written. The one narrow exception is moving a *known-old* definition forward: see [Pinned Images and the Migration](#pinned-images-and-the-migration).
- While the Ansible playbook runs, the override is set aside as `docker-compose.override.yml.paused` and put back afterwards. If a run is interrupted, the next run restores it.
- Six files are copied from `stack/internet-monitoring/` to `~/internet-monitoring/`, **only when they are missing, and only for a service the override defines**. An existing file is not overwritten; one that differs from the repo's is listed once as "Kept your existing ...". A file for a service that the Pi's own `docker-compose.yml` defines is not installed at all. `ntfy/server.yml` is the example: this repo's template mounts it, but the ntfy that a Pi's own compose file defines (as on the live Pi) may not, and then the copy would sit there unused. **One file is replaced, in one case:** `unbound/ROLLBACK.txt`, when it is the old mvance-era text (it names `mvance/unbound-rpi` and not `klutchell/unbound`). That happens after a verified move to the new image and, in `update.sh`, when Unbound already runs it; the old text is kept as `ROLLBACK.txt.pre-klutchell`, and one that already names the new image, or is not ours, stays. For an Unbound that the base file defines and `update.sh` moves to the new image, `unbound/custom.conf.d/deathstar.conf` is put in place first (still never over an existing file). The other exceptions to "left as it is" are listed under [Safe to Re-run](#safe-to-re-run).

| File | Purpose |
|------|---------|
| `unbound/custom.conf.d/deathstar.conf` | Our Unbound settings (the image's own config supplies the root hints and the trust anchor) |
| `unbound/ROLLBACK.txt` | How to back up, validate, roll back and verify the Unbound configuration, and how to go back to the old image |
| `alertmanager/alertmanager.yml` | Sends every alert to ntfy |
| `ntfy/server.yml` | ntfy settings (installed only where this repo's template defines ntfy) |
| `ntopng/Dockerfile` | Builds the local ntopng image |
| `ntopng/entrypoint.sh` | Starts ntopng's private Redis (port 6379, data in `/var/lib/ntopng/dump.rdb`), then ntopng |

A seventh file, `suricata/rotate-suricata-logs.sh`, is installed by the Suricata upkeep step (see [Suricata upkeep](#suricata-upkeep)), also only when it is missing. An existing one is kept, but may get the executable bit and a `stats.log` entry (see there).

Two settings live in `~/internet-monitoring/.env`, and `setup.sh` writes each one only when it is not set there already, so a value you changed is kept:

- `DS_CAPTURE_IFACE` is the interface that Suricata and ntopng watch. `setup.sh` sets it to the interface of the default route (`eth0` if none is found).
- `NTFY_BIND_ADDRESS` is the address ntfy is published on. Setup offers Tailscale before installing ntfy and sets the address to the Pi's Tailscale IPv4 address (`tailscale ip -4`) when available, or to the template's deliberate `127.0.0.1` fallback with a warning when there is no address. See [Alerts](#alerts-prometheus-alertmanager-and-ntfy).

### Unbound

The image is `klutchell/unbound` (a fixed tag from the version list, never `latest`): maintained, multi-arch and **distroless**, which means there is no shell in it. That one fact shapes everything below: nothing in this repo runs `sh` in the container, every `docker exec` names the binary (`drill`, `unbound-checkconf`), and the healthcheck is `CMD`, never `CMD-SHELL` (a shell healthcheck cannot run at all in this image). It replaces `mvance/unbound-rpi:1.22.0`, the last tag its upstream ever published; see [The Unbound move](#the-unbound-move) for how an existing Pi is moved over, and how to go back.

Our settings are one file, `~/internet-monitoring/unbound/custom.conf.d/deathstar.conf` (shipped as `stack/internet-monitoring/unbound/custom.conf.d/deathstar.conf`), mounted read-only at `/etc/unbound/custom.conf.d`. The image's own `/etc/unbound/unbound.conf` supplies the root hints, the DNSSEC trust anchor and the user and logging settings, and ends by including `custom.conf.d/*.conf`, so the file carries only our settings: a validating, recursive resolver on port 5335 with DNSSEC hardening, rebind protection, prefetching and capped caches. It answers any source (`access-control: 0.0.0.0/0 allow`), which is safe only because nothing is published on the host.

**Unbound publishes no port on the Pi**, as on the live Pi. It is reachable only by containers on the Docker network `internet-monitoring-back-tier`, which in practice means Pi-hole (`unbound#5335`). So `dig @127.0.0.1 -p 5335` on the Pi finds nothing; ask Unbound from inside its own container, as its healthcheck does. If you prefer a loopback port for `dig`, add it (`127.0.0.1:5335:5335/tcp` and `/udp`) to Unbound in your own `docker-compose.yml`, if that defines Unbound (the generated override is rewritten): `pi-audit.sh` accepts loopback with a note and warns about any other address.

**The `drill` argument order matters.** The port goes before the server: `drill -p 5335 @127.0.0.1 cloudflare.com A`. The old image's `drill` accepted the reverse order; this build ignores the port when the server comes first and asks port 53, which is not Unbound, so the container looked unhealthy while DNS worked perfectly. The healthcheck, `pi-audit.sh`, `ROLLBACK.txt` and the swap's own checks all use `-p 5335 @127.0.0.1`, and `integrity-check.sh` fails on the reverse.

The two values tuned on the live Pi are:

```text
tcp-idle-timeout: 300000    # MILLISECONDS; Unbound applies 120000 (2 minutes)
incoming-num-tcp: 100
```

The unit is milliseconds. An earlier `tcp-idle-timeout: 300` meant 300 milliseconds and caused about 900 warnings a day, so never go back to it. Unbound itself caps `tcp-idle-timeout` at 120000 ms (2 minutes): the `300000` in the file is applied as `120000`, which is the value the audit wants, so don't fight it. Read the applied value, not the file: `docker exec internet-monitoring-unbound-1 unbound-checkconf -o tcp-idle-timeout /etc/unbound/unbound.conf`. `pi-audit.sh` reads the effective value the same way and accepts anything from one second up.

**There is no `root-hints` line any more.** The old config pointed at a `root.hints` file that only a whole-directory mount supplied (the old image did not ship it, and the line would stop Unbound from starting where the file was missing). The new image ships the root hints and the trust anchor, so the line, the file and the mount are all gone.

**Validated before every restart, without a shell.** `setup.sh` and `update.sh` run the image's own `unbound-checkconf` binary directly as the entrypoint of a throw-away container, against the real config path `/etc/unbound/unbound.conf` (which includes `custom.conf.d/`) and with the same mounts a recreate would load:

```bash
cd ~/internet-monitoring
docker compose run --rm --no-deps --entrypoint unbound-checkconf unbound /etc/unbound/unbound.conf
```

The check also requires the config to put Unbound on port 5335 (the image default is 53, which would pass the syntax check and still leave Pi-hole without an upstream). The result has three values: valid, invalid (Unbound is not restarted and the problem is reported), and not checked (Docker could not run it in the image; Unbound is not restarted then either). The host's `unbound-checkconf`, run on the custom files inside a minimal config of their own, is the fallback: it can report them invalid but never valid, because it cannot see what the container mounts. A definition that gives Unbound a static address cannot run a second container beside the running one, so its resolved definition is checked without any network, with the same image and mounts. `update.sh` also recreates Unbound when a file in `custom.conf.d/` is valid and newer than the running container, as before, and it never recreates it when nothing changed. `unbound/ROLLBACK.txt` has the manual steps:

```bash
cd ~/internet-monitoring
# keep the backup beside the folder, not in it: Unbound reads every *.conf in custom.conf.d/
cp unbound/custom.conf.d/deathstar.conf unbound/deathstar.conf.bak-$(date +%Y%m%d)
# edit the file, validate it (command above), then recreate (not just restart) and restart Pi-hole:
docker compose up -d --force-recreate --no-deps unbound
docker restart pihole
# Unbound publishes no port: ask it inside its own container (the first command is its healthcheck)
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 cloudflare.com A       # answers
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 dnssec-failed.org      # SERVFAIL: DNSSEC works
```

**The audit shim.** A Pi that was moved over by hand carries a one-line file mounted at the old path `/opt/unbound/etc/unbound/unbound.conf`, there only so that the audit kept passing. `pi-audit.sh` now reads `/etc/unbound/unbound.conf` and no longer needs it, so it can go. The repo leaves removing it to you on purpose: dropping the mount means recreating Unbound, and an update that recognises a Pi as current must recreate nothing. `update.sh` reports the mount and prints the one-line instruction, and `pi-audit.sh` notes it. To remove it, delete that one line (`...:/opt/unbound/etc/unbound/unbound.conf:ro`) from the `unbound` service's `volumes:` in `~/internet-monitoring/docker-compose.yml`, then recreate Unbound and restart Pi-hole:

```bash
cd ~/internet-monitoring && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole
```

### Switching Pi-hole to Unbound

A fresh install runs Unbound but **does not change Pi-hole's upstream**. To switch Pi-hole over:

```bash
docker exec pihole pihole-FTL --config dns.upstreams '["unbound#5335"]'
```

Pi-hole reaches Unbound by name over the shared Docker network `internet-monitoring-back-tier`. Pi-hole's resolver looks that name up once, when it starts, so after Unbound's container is recreated (a new address) run `docker restart pihole`. `update.sh` does that restart itself when it moves Unbound to the new image (see [The Unbound move](#the-unbound-move)), and tells you when it is needed after a settings change. To go back to public resolvers:

```bash
docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'
```

This is deliberate. With a name-based upstream, a recreated Unbound would leave Pi-hole pointing at a dead address and DNS would stop for the whole network, and a script that rewires the DNS server of your network on its own is not something to do without being asked. Until you switch, `status.sh` and `pi-audit.sh` show a warning ("Pi-hole does not use Unbound yet"). On a Pi that already uses Unbound the same checks pass.

### ntopng Is Built Locally

ntopng is never pulled: neither the update's pull step nor the start downloads it (it is started under `--pull never`, see [How the monitoring stack is updated](#how-the-monitoring-stack-is-updated)). `setup.sh` and `update.sh` build the local image `ntopng-arm64` (its tag is in the version list) from `~/internet-monitoring/ntopng/Dockerfile` (based on `debian:trixie-slim`) and Compose runs it with `pull_policy: never`.

- The Dockerfile installs the ntop packages for **Debian 13 (trixie), arm64**. The scripts download them from `https://packages.ntop.org/apt/trixie_pi` at build time, with pinned versions. The URL and the three versions (ntopng, nDPI and ntopng-data) are the `DS_NTOP_APT_BASE`, `DS_NTOPNG_DEB_VERSION`, `DS_NDPI_DEB_VERSION` and `DS_NTOPNG_DATA_DEB_VERSION` variables in `lib/security_stack.sh`, the one place they are written.
- A `.deb` that is already in `~/internet-monitoring/ntopng/` is used first, then one committed to `deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/`; only then is a package downloaded.
- If the download fails, the build is skipped, the problem is reported, and everything else carries on. A running ntopng keeps running.
- Check from a computer with internet access that the pinned URLs resolve: `./integrity-check.sh --urls`. If ntop moves or removes a version, copy the packages from the Pi (`scp <user>@<pi>:internet-monitoring/ntopng/*.deb deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/`, from the repository root), commit them and run `./push_to_pi.sh`.
- `update.sh` rebuilds it only when the files in `~/internet-monitoring/ntopng/`, the compose `build:` definition or the base image at the registry changed since the last build that fetched the base image (`~/internet-monitoring/ntopng.build-inputs`), or the image is gone. `setup.sh` builds without fetching it and records nothing, so the next update builds once more. Delete that file to force a rebuild at the next update. A definition with another context or Dockerfile, or more build settings, is rebuilt at every update.
- ntopng listens on `127.0.0.1:3000`. From your computer: `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`, then open `http://127.0.0.1:3000` and set the administrator password at the first login.
- ntopng only sees the traffic that reaches the Pi (and broadcasts): the Pi is not your gateway and there is no port mirroring. That is by design.
- **ntopng keeps its settings and administrator password in a Redis inside the container**, on port 6379 with its snapshot in `/var/lib/ntopng/dump.rdb` (the `ntopng_data` volume), as on the live Pi. That is why the compose command has no `-r` flag, and it keeps `--dont-change-user`. Keep both: a Redis on another port or in another folder starts empty and resets the password and every setting.
- **The shipped `ntopng/entrypoint.sh` cannot reach a Pi that already has one.** `setup.sh` and `update.sh` copy it only when it is missing and never overwrite an existing file, and the image has the file baked in at build time, so the live Pi keeps its own entrypoint. The shipped one adds a readiness wait for Redis, hands the stop signal to ntopng so Redis saves its data on a normal stop, and runs Redis as the unprivileged `redis` user. It moves no data: same port, same `dump.rdb`. To adopt it on purpose:

  ```bash
  cd ~/internet-monitoring
  cp ntopng/entrypoint.sh ntopng/entrypoint.sh.bak
  cp ~/Repo/deathstar-pi-hole-setup/stack/internet-monitoring/ntopng/entrypoint.sh ntopng/entrypoint.sh
  docker compose build ntopng && docker compose up -d ntopng
  ```

  To go back, restore the `.bak` file and run the last command again. Otherwise leave the live arrangement alone: it works.

### Suricata

The image is `jasonish/suricata`. Suricata captures on `DS_CAPTURE_IFACE` as an intrusion **detection** system: it writes alerts and blocks nothing (it is never inline). It keeps its state in bind mounts under `~/internet-monitoring/suricata/`, as on the live Pi: `etc` (its configuration, which the image fills in at the first start), `lib` (the rules) and `log` (`eve.json` and the other logs). `setup.sh` creates the three folders as your user. The state lives in those bind mounts, so recreating the container (an image change, for example) never touches it, and neither does `update.sh`.

When Suricata has no rules, `setup.sh` loads the Emerging Threats Open ruleset once with `suricata-update` (and restarts a Suricata that was already running). From then on two cron jobs keep it up: rule updates at 04:00 and log rotation every 6 hours, installed by `setup.sh` and `update.sh` when you have none (see [Suricata upkeep](#suricata-upkeep)). To refresh the rules once by hand:

```bash
cd ~/internet-monitoring
docker compose exec -T suricata suricata-update     # downloads the rules and reloads them in the running Suricata
```

If Suricata is not running yet, use `docker compose run --rm --no-deps suricata suricata-update` and then `docker compose restart suricata`.

### Suricata upkeep

Two cron jobs keep Suricata healthy. Without them a Pi loads the rules once, lets them go stale, and lets the logs grow without limit: on the live Pi `stats.log` reached 1.7 GB because the rotation script it had did not list it.

| Job | Cron line `setup.sh` and `update.sh` add when missing |
|-----|------------------------------------------------------|
| Rule updates, 04:00 | `0 4 * * * cd '<dir>' && docker compose exec -T suricata suricata-update --quiet && docker compose exec -T suricata suricatasc -c reload-rules >/dev/null` |
| Log rotation, every 6 hours | `30 */6 * * * '<dir>/suricata/rotate-suricata-logs.sh' >/dev/null` |

`<dir>` is `~/internet-monitoring`, written out as an absolute path. Each line follows a `# deathstar-pi-hole-setup:` comment so you can find it. Both scripts run this step on every run (`setup.sh` right after the security stack, `update.sh` as part of its system hardening), it is idempotent, and it is skipped when Suricata is not part of the install. "Part of the install" means the base file or the override defines a `suricata` service, whatever the indentation of the compose file (two spaces, four, or any other width, quoted key or not). `update.sh` runs the step once more after the monitoring update when that update has just brought Suricata in (an install from before Suricata was part of the stack), so the jobs do not wait for the next run.

**The rotation script** is `suricata/rotate-suricata-logs.sh`, shipped in this repo and copied to `~/internet-monitoring/suricata/` when missing. Inside the container it rotates `eve.json`, `fast.log`, `suricata.log` and `stats.log`: each is renamed to `<log>.<YYYYMMDD>` (later rotations of the same day to `<log>.<YYYYMMDD-HHMMSS>`; once a day has any archive its date-only name is not taken again, so even `DS_SURICATA_KEEP=1` keeps the newest), Suricata is told to open fresh files with `suricatasc -c reopen-log-files`, and only then are the renamed files gzipped, because Suricata keeps writing to the old file until it reopens. If Suricata does not confirm the reopen, the names are put back and nothing is compressed or deleted. A log that cannot be renamed is reported and the run exits non-zero, after rotating the others. A copy that is byte for byte an earlier shipped version of the script is replaced by the current one (after a backup). The newest 28 gzipped archives of each log are kept, a week at four rotations a day; only archives named `<log>.<YYYYMMDD>*.gz` are ever removed. Settings (environment): `DS_SURICATA_KEEP` (28), `DS_SURICATA_LOGS`, `DS_SURICATA_SERVICE` and `DS_MONITORING_DIR`. Run it by hand to rotate now: `~/internet-monitoring/suricata/rotate-suricata-logs.sh`. The Bridge's [Cleanup](#cleanup) reads these names as dates and keeps the recent archives.

**The earlier daily job is moved.** A Pi set up before rotation ran every 6 hours has `30 4 * * *` under the marker comment. `setup.sh` and `update.sh` change that one line, and only that exact line, to `30 */6 * * *`, after saving the crontab, and only when the script is the current shipped one (an unedited earlier one is replaced first). A script you edited keeps its daily job and the run says so, because one that keeps 7 archives would hold less than two days at four rotations a day.

**A script already at that path is yours, and it is kept**, but two things are made right before cron gets a job pointing at it, because cron runs the script directly and a job that points at a script that cannot run fails every night without a word: it gets the **executable bit** when it lacks it (`chmod u+x`; if that fails no job is added and the fix is printed), and it gets **`stats.log`** when it leaves it out (below).

**A job you already have wins.** Before adding anything the scripts look for a rule-update job and a rotation job of any kind: your crontab (including the scripts it runs: the live Pi keeps its two jobs as scripts in `~/netscan/`, where the cron line itself never says "suricata"), `/etc/crontab`, `/etc/cron.d`, `/etc/cron.daily`, `/etc/cron.hourly`, and a logrotate rule for `eve.json`. A match means nothing is added for that job, so nothing is duplicated, and a working setup is left as it is. The one change made to it: a rotation script of yours that does not list `stats.log` gets it added next to `suricata.log` (the old script is kept as `<script>.bak.<timestamp>`, and the edit is undone if `bash -n` rejects the result). A list of any other shape is reported and left alone, and so is a rotation job written straight into the crontab, or a logrotate rule: they must name `stats.log` themselves. Your crontab is saved to `~/.deathstar-backups/crontab.<timestamp>` before it is changed.

**Not installed, and reported instead,** when the `crontab` command is missing (`sudo apt install cron`, then re-run `./update.sh`) or when the path contains a `%`, which cron cannot take in a command.

`pi-audit.sh` (so `status.sh` too) warns when the rules are more than 7 days old and when any of the four logs is over 1 GiB, which means nothing rotates it. To undo: remove the two lines with `crontab -e`, and delete the script if you like. `remove.sh` takes them out for you together with the monitoring directory (see [What Is Left in Place](#what-is-left-in-place)).

### Alerts: Prometheus, Alertmanager and ntfy

1. Prometheus evaluates internet-pi's alert rules and sends the alerts to Alertmanager. `setup.sh` and `update.sh` add the `alerting:` block and an `alertmanager` scrape job to `prometheus.yml` only if they are missing. The file is backed up first (`prometheus.yml.bak.<timestamp>`), checked with `promtool`, and restored if Prometheus would reject it.
2. Alertmanager sends every alert to ntfy's topic `deathstar-alerts` with `send_resolved: true`. Alerts are grouped by `alertname` (`group_by: ["alertname"]`, as on the live Pi): first notice after 30 seconds, then every 5 minutes for a changing group, and a repeat every 4 hours. Alertmanager reaches ntfy over the Docker network at `http://ntfy:80`.
3. ntfy keeps messages for 12 hours. Subscribe in the ntfy app or at `http://<tailnet address>:8085/deathstar-alerts`.

**ntfy has no login, so it is published on the Pi's tailnet address only**, as on the live Pi (which binds `100.115.237.31:8085`). Only devices on your tailnet can reach it, but anyone on your tailnet can read and publish to its topics, so do not put anything sensitive in it. The address is Pi-specific, so it is a variable:

- The template publishes `"${NTFY_BIND_ADDRESS:-100.115.237.31}:8085:80"`. The default is the live Pi's tailnet address and only matters if the variable is missing from `~/internet-monitoring/.env`.
- `setup.sh` writes `NTFY_BIND_ADDRESS` to that `.env` when it is not set: the Pi's Tailscale IPv4 address (`tailscale ip -4`), or the template's deliberate `127.0.0.1` fallback with a warning when Tailscale has no address. Setup offers Tailscale before installing the security stack, so an address created during that run is available. Loopback means ntfy fails closed: phones cannot subscribe until you set the address and run `cd ~/internet-monitoring && docker compose up -d ntfy`.
- Docker can only publish on an address the Pi has. If Tailscale is not up yet when Docker starts ntfy, ntfy stays down until you run the same `docker compose up -d ntfy`. `pi-audit.sh` reports ntfy as not running, and as published on all interfaces or nowhere if the binding is wrong. It reads the binding from the container (`docker port`), so it needs no address configured.

### Fing Agent and Bridge

The Fing agent and the Death Star Bridge exist on the live Pi but are **checked, not managed** by this repo (the Bridge's source is kept in it, but no script installs or updates it).

- **Fing agent**: a container named `FingAgent`, started by hand outside Compose (image `fing/fing-agent:latest`, one of the two named exceptions to the pinned-images rule: `update.sh` pulls its newest image). Its local API (read-only) is on port 49090. `update.sh` tells you when the container needs recreating, `status.sh` and `pi-audit.sh` check it, and `remove.sh` leaves it alone. Its log is capped by the Docker daemon default (`/etc/docker/daemon.json`, see [System Hardening](#system-hardening)) whenever it is recreated. If the container is missing, `pi-audit.sh` fails when its API key file exists (the agent was set up here and is gone) and only notes it when there is no key file (a Pi that never had the optional agent). Its API key is never stored in this repo, never printed and never put on a command line. `setup.sh` keeps the Pi's existing firewall rules for the agent (port 44444, tcp and udp) exactly as they were when it resets UFW, and never creates them.
- **The Death Star Bridge**: the web app in `~/network-dashboard`. Its UI is HTTPS only, on port 8443, behind a passkey login: an unauthenticated request is redirected (302) to `/login`, the APIs answer 401, and localhost is exempt, so the Pi's own scripts and the speaker announcements keep working. Plain HTTP on port 8080 is open to the LAN but serves it only the Cast announcement (`/cast-announce.mp3`) that the speakers fetch; the UI and the APIs answer 403 to anything but localhost. A private CA that never leaves the Pi signs its certificate. It is started from your crontab by its full path, which is how its watchdog finds the process (`pi-audit.sh` warns about a copy started by a relative path such as `python3 app.py`, which the watchdog cannot see). `pi-audit.sh` checks it, `setup.sh` keeps the Pi's existing firewall rules for ports 8443 and 8080 exactly as they were when it resets UFW (it never creates one: the rules are yours to add), and `remove.sh` leaves it alone. Nothing here changes how it is exposed. The audit's requests to the Pi's own LAN and tailnet addresses never leave the Pi, so they show what the Bridge answers to a client that is not localhost, not whether UFW lets the speakers through. Its source, what it does and how a change is deployed are under [Outside This Repo](#outside-this-repo-the-bridge-local-ai-tor-and-netscan).
- **Tor SOCKS proxy** (port 9050, tailnet-scoped rule) is also outside this repo; its firewall rule is preserved the same way. See [System Hardening](#system-hardening).

### Safe to Re-run

- `./setup.sh` can be run again at any time, with or without its state file. Running security services are not recreated (`up -d --no-recreate`), the files above are left as they are (with the exceptions below), and a service that the base Compose file already defines is not added or replaced. The exception is a base-defined Unbound that still runs the old image: it is moved by the checked swap (see [The Unbound move](#the-unbound-move)), and setup does not declare the new Unbound over a running resolver that nobody verified. The system-hardening steps are idempotent, and the UFW reset keeps only the Bridge, Tor and Fing rules and lists the others it drops.
- `./update.sh` pulls and rebuilds (ntopng is built, never pulled), migrates known-old definitions, validates the Unbound configuration before it restarts Unbound, recreates Unbound when you edited a file in `custom.conf.d/` and the edit passes validation (an invalid edit leaves the running Unbound alone), and carries on when one service fails. A second run is **not** a no-op: the migration and the hardening find nothing to change, but the full OS upgrade, the image pulls, the gravity refresh, the Fing image pull and the PADD and Rich refresh run every time (ntopng is rebuilt only when its inputs changed). Compose recreates only a container whose image or definition changed.
- Neither script changes Pi-hole's upstream, whether Pi-hole is blocking, the Bridge or the Fing agent's container. `update.sh` also never changes how anyone logs in to a running system.
- **Four narrow exceptions to "never overwritten".** (1) The old mvance-era `unbound/ROLLBACK.txt` is replaced by the notes for the new image, the old text kept as `ROLLBACK.txt.pre-klutchell` (see above). (2) A service that the base compose file defines by hand is rewritten when, and only when, it is in a known-old shape: the migration does it, with a `<file>.bak.<timestamp>` first and a `docker compose config -q` check, and a shape it does not recognise is reported and left alone (see [Pinned Images and the Migration](#pinned-images-and-the-migration)). (3) A Suricata rotation script of yours that leaves out `stats.log` gets it added, after a `<script>.bak.<timestamp>` copy and not at all when the result fails `bash -n`; it also gets the executable bit when it lacks it (see [Suricata upkeep](#suricata-upkeep)). (4) A rotation script that is byte for byte an earlier shipped version is replaced by the current one, after a backup. Everything else that exists is kept.

---

## Pinned Images and the Migration

The twelve services in the table below are pinned to the version that was checked on the live Pi on 2026-12-19 (Pi-hole, Grafana and ntfy: 2026-12-23): each tag resolves to the image that was already running, and exists for arm64. A pin means an update never changes one of these versions under you; you change one on purpose, in one place. And because the pins are what the live Pi runs, an older install that still has floating `:latest` tags, or a tag listed in `DS_RETIRED_IMAGES` (the Pi-hole, Grafana and ntfy pins replaced on 2026-12-23 among them), is brought forward to the same images. The migration keeps any other exact tag it finds in a base compose file: see step 4 of **Changing a version** below. **Not every container on a Pi is in that list**: the Fing agent and the optional Shelly and Starlink exporters are not (see [Containers outside the list](#containers-outside-the-list)).

### One list of versions

`DS_STACK_IMAGES` in `lib/stack_versions.sh` holds one `<compose service>=<image>` line per service. The scripts read it. The compose template is static YAML and cannot, so `integrity-check.sh` compares the two and fails when they disagree. **The tags are written nowhere else in these documents.** The main README's [Pinned images](../../README.md#pinned-images) table is a copy generated from the list (`ds_stack_markdown_table`), `integrity-check.sh` fails when that copy drifts, and it also fails when any other file names a listed image with a different tag. To read the list itself: `source lib/stack_versions.sh && ds_stack_markdown_table`.

| Service | Image (tag: see the list) | Defined in |
|---------|---------------------------|------------|
| `pihole` | `pihole/pihole` | `~/pi-hole/docker-compose.yml` |
| `pihole-exporter` | `ekofr/pihole-exporter` | `~/pi-hole/docker-compose.yml` |
| `prometheus` | `prom/prometheus` | `~/internet-monitoring/docker-compose.yml` |
| `grafana` | `grafana/grafana` | `~/internet-monitoring/docker-compose.yml` |
| `ping` (blackbox exporter) | `prom/blackbox-exporter` | `~/internet-monitoring/docker-compose.yml` |
| `nodeexp` | `prom/node-exporter` | `~/internet-monitoring/docker-compose.yml` |
| `speedtest` | `miguelndecarvalho/speedtest-exporter`, pinned by digest | `~/internet-monitoring/docker-compose.yml` |
| `alertmanager` | `prom/alertmanager` | the override file, or the base file when it defines it |
| `ntfy` | `binwiederhier/ntfy` | the override file, or the base file |
| `unbound` | `klutchell/unbound` | the override file, or the base file |
| `suricata` | `jasonish/suricata` | the override file, or the base file |
| `ntopng` | `ntopng-arm64` | built on the Pi from `./ntopng` and **never pulled** (the service is excluded from every pull **by name**, not by what its compose entry looks like) |

**The speedtest exporter is pinned by digest.** It is abandoned upstream and stays for now; the digest keeps it from changing under the Pi, although its tag reads `latest`. Its maintained replacement renames the metrics, which would break the Grafana panels, so swapping it is a separate decision.

### Containers outside the list

Some containers are not in `DS_STACK_IMAGES`, so nothing here pins, checks or migrates them:

- **The Fing agent** (`fing/fing-agent:latest`): started by hand, outside Compose. It is the one floating `:latest` this repo knowingly leaves. `update.sh` pulls its newest image on purpose and tells you when the container needs recreating (see [Fing Agent and Bridge](#fing-agent-and-bridge)).
- **The Shelly plug exporter**, if you chose it: the container `shelly-plug` in `~/shelly-plug-prometheus`, created by the internet-pi playbook. internet-pi's template names `php:8-apache`, which is a floating tag, and publishes `9924:80` on every interface. Besides updating it, this repo only keeps its HTTP password in that folder's `.env`.
- **The Starlink exporter**, if you chose it: the container `starlink-exporter` in `~/starlink-exporter`, created by the playbook. internet-pi's template names `ghcr.io/joshuasing/starlink_exporter:0.9.2`, a fixed tag that is internet-pi's choice and not checked here, and publishes `9451:9451` on every interface.
- **AirGradient**: internet-pi's current playbook runs no container for it (a Prometheus scrape job and Grafana dashboards only). `update.sh` still handles a `~/airgradient-prometheus` folder if you have one.

`update.sh` treats the optional folders that exist alike: `docker compose pull`, then `up -d --no-deps`, a 5 second wait and a check that something is up. Whatever image the folder's own compose file names is what is pulled, so a floating tag moves with every update. `status.sh` shows a row for each of them that is running; `pi-audit.sh` has no checks of their own, but a full run warns when one is stopped, unhealthy or often restarted. The ports and tags above come from internet-pi's templates, not from a Pi that has them enabled, so check yours with `docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'`. Nothing in this repo closes those ports or adds a firewall rule for them.

**Changing a version** is a one-line change in one place, and a test catches what you miss:

1. Edit the service's line in `DS_STACK_IMAGES` (`lib/stack_versions.sh`).
2. For the five security services (`alertmanager`, `ntfy`, `unbound`, `suricata`, `ntopng`), edit the same tag in `stack/internet-monitoring/docker-compose.security.yml`.
3. Regenerate the table in the main README: paste the output of `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table` (run from the repository root) between its `stack-versions` markers.
4. Optionally add the tag you are replacing to `DS_RETIRED_IMAGES`, so `update.sh` moves base files off it too. Without that, any other explicit tag in a base file is somebody's own choice and is left alone, and for Unbound a generated override that still declares the old tag is left as it is.
5. Run `./integrity-check.sh`. Its "Container Versions" checks fail, naming the line, when the template or the README table and the list disagree, when a `:latest` is back for a listed service, when a log limit is missing or when Unbound's healthcheck is not `CMD`.

### What the migration recognises

internet-pi rewrites `~/internet-monitoring/docker-compose.yml` on every playbook run, and a Pi like the live one defines all of its services in that file by hand. The override renderer only ever **adds** services the base file lacks. Moving a service the base file already defines is a different job, done by `lib/stack_migration.sh`, and only when the definition matches a **known-old pattern**. `update.sh` runs it on both methods, and the post-playbook hardening runs it again after every playbook run, so a playbook cannot undo it. `setup.sh` runs it too.

| Where it shows | What it becomes |
|----------------|-----------------|
| A floating image tag (`:latest`, or none) on a service in the table | The pinned image |
| A tag in `DS_RETIRED_IMAGES`: `jasonish/suricata`'s `8.0`, and the earlier pins of `pihole` (`2026.11.0`), `grafana` (`13.4.0`) and `ntfy` (`v2.38.4`). The image must be written exactly so | The pinned image |
| `mvance/unbound-rpi:*` Unbound, when the block has the old template's shape | The `klutchell/unbound` block from the template, by the checked move below |
| `klutchell/unbound` on a floating tag (`:latest`, or none) | Pinned, but only inside the checked move below (its `image:` line; the whole block when it also has a fault, see the rules). A pinned klutchell with a fault is only reported |
| `ping` or `speedtest` publishing 9115 or 9798 on every interface | `expose:` only (Prometheus reaches them on the Docker network) |
| `nodeexp` publishing 9100 on every interface | `127.0.0.1:9100:9100` |
| `pihole-exporter` publishing 9617 on every interface | `127.0.0.1:9617:9617` |
| `nodeexp` with `privileged: true` | Not privileged: `/proc`, `/sys` and `/:/rootfs:ro,rslave` are all it needs |
| `nodeexp` with the deprecated `--collector.filesystem.ignored-mount-points` | `--collector.filesystem.mount-points-exclude` (and `--path.rootfs=/rootfs`), with the `$$` escaping Compose needs |
| Prometheus with the `--web.console.*` flags | The flags removed (they are gone in Prometheus 3): the command is the config file, the TSDB path and 90d retention. When they sit in a form that cannot be edited (a scalar `command:`), the service is **held**: see the rules |
| A service of ours with no log limits (Unbound aside, see the rules below) | `logging: *logging` (json-file, 3 files of 10 MB) and the `x-logging: &logging` anchor it points at. The limits are read in block style and in flow style (`options: {max-size: "10m", max-file: "3"}`, the form the live Pi writes its anchor in), in the anchor and in a service's own block |
| Grafana's provisioned datasource with the template's `basicAuthPassword: foobar` | The line removed, as the first-start password is (the playbook copies it back on every run, so the post-playbook hardening removes it again) |

The rules that keep it safe:

- **Known patterns only.** Anything else is reported ("left alone") and not guessed at: a tag of your own (a Grafana version that is neither the pinned one nor in `DS_RETIRED_IMAGES`, say), an extra node-exporter flag (including one after a last `--collector.filesystem.ignored-mount-points` flag, which is therefore left alone), a changed port list, other log options, a layout the line-based parser does not understand. A definition that matches a known-old or a known-current shape is handled; one that matches neither is yours. `update.sh` ends with a line in "needs your attention" saying how many definitions were left alone.
- **One port matcher for the exporters.** The 9100 (`nodeexp`) and 9617 (`pihole-exporter`) containment and the 9115 and 9798 (`ping`, `speedtest`) `expose:`-only rule all recognise the same forms: the bare `"9100:9100"`, `"0.0.0.0:9100:9100"`, a `/tcp` suffix and a trailing comment (the comment is kept). An entry in any other shape is reported, not edited, so a hand-written port list is never reinterpreted.
- **Only the services this repo manages** (the services in the table above, ntopng included) are ever edited or reported. A service it does not know is never touched; the Docker daemon's log default caps its logs whenever it is recreated. ntopng's image is never judged or repinned (it is built locally), but its block is "ours", so the log-limit rule does edit it when the limits are missing.
- **Unbound is edited only inside its checked move.** Any change to its definition makes Compose recreate the resolver, and a recreate without the checks below could leave Pi-hole talking to a resolver address that no longer exists. So a custom Unbound image, or a current one that has no log limits, is reported ("left alone") and not edited; give it the same `logging: *logging` line by hand, then recreate it the way the move does (`docker compose up -d --force-recreate --no-deps unbound && docker restart pihole`). A `klutchell/unbound` on a floating tag is pinned by the move, and when its definition also has a fault the distroless image cannot live with, the move replaces the whole block with the template's: a shell (`CMD-SHELL`) healthcheck, a `drill` that puts `@127.0.0.1` before `-p 5335` (the reverse order asks port 53, so the container reads unhealthy while DNS works), 5335 published on the host, or `custom.conf.d` not mounted. A block of any other shape is never repinned, so the move is refused before anything stops (a repinned image under a healthcheck that cannot pass would be rolled back, and the rollback would wait on the same healthcheck: a DNS blip at every update). A **pinned** klutchell with one of those faults is only reported, so a healthy resolver is not restarted on every update.
- **A Prometheus that cannot be moved is held.** The old `--web.console.*` flags point at console files Prometheus 3 no longer ships. When the flags are in a list `command:` they are removed. When they are in a scalar `command:` (one string), which a line-based edit cannot take apart safely, the service is held: its image is neither moved nor pulled, and the report says so. A Prometheus that already runs the new image but still carries scalar flags is only reported.
- **Volumes are never renamed or removed**, because a renamed volume is an empty one. The live Pi's ntfy volume is `ntfy_data` where the template says `ntfy_cache`, and its base file still declares an unused `unbound_data`: both stay exactly as they are.
- **Prometheus (9090), Grafana (3030) and Pi-hole (53/80/443) are never touched.** They stay reachable from the LAN and the tailnet, as you use them; no authentication is added and no `DOCKER-USER` firewall ruleset either.
- **Back up, validate, restore.** A compose file is copied to `<file>.bak.<timestamp>` before it is rewritten, `docker compose config -q` checks the result, and the copy is put back when Compose rejects it. This is the same path every other compose edit takes.
- **Idempotent.** A migrated file is a known-current file, so a second migration changes nothing and recreates no container. A service whose `image:` string changed is recreated once, because Compose sees a changed definition. This is about the migration only: a second `./update.sh` still runs everything else it does (see [update.sh](#updatesh)).
- **The old resolver stays available.** `update.sh` never pulls ntopng, and the Docker cleanup at the end of a run keeps the image the move **actually replaced** (this run's, or the one an earlier run wrote down in `~/internet-monitoring/unbound/replaced-image`: the mvance image, or a floating tag of the new one), plus any `mvance/unbound-rpi` image and any image tagged `rollback`. With DNS down it could not be pulled back.
- **A Pi that is already current is left alone.** The live Pi is recognised as current: no rewrite, no recreation, DNS untouched.

### The Unbound move

An update that left an abandoned DNS resolver running because the base file defines it would not be an update, so this is the one place the "never touch a base-defined service" rule gives way. The move is the order below, and **DNS is never debugged live**: everything the new resolver needs is checked before anything stops.

1. **Prepare, with nothing stopped.** `custom.conf.d/deathstar.conf` is installed when missing (never over a file that exists), the pinned `klutchell/unbound` image is pulled (the old Unbound keeps answering meanwhile), and the image's own `unbound-checkconf` checks the settings against the real config. If any of it fails, or the check cannot run, nothing is rewritten and the report says "Unbound was NOT changed".
2. **Rewrite the definition** that declares the old image (in `docker-compose.yml`, or in the generated override when that is where it is declared): a timestamped backup, the new block, `docker compose config -q`. If Compose rejects the result the file is put back and nothing else has happened. The settings are then checked again inside the service as Compose now defines it, with its mounts (a mount of your own could put another `unbound.conf` in front of them); a check that fails or cannot run puts the file back and Unbound keeps running as it was. The backup (which holds the previous definition) and the old `unbound/unbound.conf` stay in place.
3. **Recreate Unbound** (`up -d --force-recreate --no-deps unbound`) and wait up to 90 seconds for its healthcheck.
4. **Restart Pi-hole**, so it looks up the name `unbound` again (it resolves the name only when it starts), unless its upstream is known not to use Unbound.
5. **Verify.** Unbound answers `cloudflare.com`, `dnssec-failed.org` SERVFAILs (DNSSEC fails closed), Pi-hole answers, and when Unbound is Pi-hole's only upstream Pi-hole passes that SERVFAIL on. Blocking is not tested: it is your own switch.
6. **Roll back by itself if step 3, 4 or 5 fails.** The copies are put back, the old Unbound is recreated, Pi-hole is restarted, and the rollback only requires that DNS answers. If even that fails, the script says so loudly and points at `unbound/ROLLBACK.txt`, which also has a way to answer DNS from a public resolver meanwhile.

On success it prints the exact command to go back:

```bash
cp -p <backup> <target> && cd ~/internet-monitoring && docker compose up -d --force-recreate --no-deps unbound && docker restart pihole
```

and refreshes `unbound/ROLLBACK.txt`: a copy that is missing is installed, and an older, mvance-era copy is kept as `ROLLBACK.txt.pre-klutchell` and replaced (one that already names the new image, or that is not ours, stays). The image the move replaced is written to `~/internet-monitoring/unbound/replaced-image`, and the Docker cleanup at the end of every `update.sh` run keeps it, whichever image it is (the mvance image, or a floating tag of the new one), plus any `mvance/unbound-rpi` image: with DNS down the Pi could not pull it again. A brief blip while Unbound is recreated is expected: Docker's first healthcheck runs after 30 seconds, so Pi-hole may see about 30 to 50 seconds without its upstream.

**The outcomes** (what the run reports): *already current* (nothing to do); *not a known pattern* (an Unbound definition of your own: left alone, and its settings are not checked); *blocked* (prepare or rewrite failed: nothing changed; or Unbound still runs the old image although no compose file declares it any more, so there is no definition to roll back to: it is left running, with the command to move it when DNS can spare a few seconds); *moved*; *rolled back*; and *rollback failed*. When rollback fails, the summary says plainly that it failed and reports the observed Unbound container state and image; it does not claim the old image is still running. The rest of that run then leaves the partly restored resolver alone: it is not pulled, validated, recreated or started again, the security stack starts the other services with `--no-deps` so none of them starts it, and a second attempt at the move (the Ansible method asks twice) is refused. A new run does not remember the failure, so fix Unbound by hand first (`unbound/ROLLBACK.txt`).

**When it runs.** `update.sh` does it on both methods; on the Ansible method it does it **before** the playbook, because the playbook rewrites the base file and the definition to roll back to has to exist while the move happens. A `setup.sh` re-run does it too. Neither the move nor the pinning touches Pi-hole's upstream setting.

**The generated override never declares a resolver nobody verified.** The template's Unbound names the pinned image, and the next `docker compose up` (anybody's, a reboot's included) would replace the running resolver with whatever the override declares. So `docker-compose.override.yml` only gets the new Unbound from the move itself, after its pull and its config check, or when the pinned image already runs (or no Unbound container exists at all, as on a first install). While the move is **blocked**, **rolled back** or its rollback failed, or the Unbound is your own definition, an override that declares Unbound is left exactly as it is, and an override that does not is written **without** it (the other four security services are still written). The same holds when no compose file declares Unbound at all and the container that runs is a retired image or one of your own: the renderer looks at the running image too, because the checked move may not have had its turn yet. That is what `setup.sh` meets after a blocked run followed by `--reset`: the playbook step regenerates the override before the move runs, and the old resolver is running but undeclared. An override that still declares a retired image is left alone until the move replaces it. The same rule applies after a playbook run, so a blocked or rolled-back move cannot turn into a recreated, unverified resolver at the next reboot.

### The playbook guard

The internet-pi playbook replaces `~/internet-monitoring/docker-compose.yml` with the file it renders from its own template, and that template has none of the five security services. On a Pi whose base file defines Unbound, Suricata, ntopng, Alertmanager or ntfy **by hand**, as the live Pi's does, a playbook run would drop those definitions. The override renderer would then write the services again from this repo's template, with its volume names and ports, not the ones the Pi's data and clients use. On the live Pi that is `ntfy_cache` for `ntfy_data`: ntfy would come back on an empty volume.

So the playbook is **refused** in that case, and also when the base file cannot be read (permissions, or something other than a file at its path) or cannot be read well enough to tell (Docker Compose cannot render it and it uses quoted names, one-line `services:` or `include:`), and the script says why:

- **`update.sh`**: choosing option 2 prints "The playbook was refused - choose 1 or 3" and asks again. `update_via_playbook` asks the guard once more before it does anything, so no other caller can get past it.
- **`setup.sh`**: the playbook step prints "Skipping the Ansible playbook - the rest of setup continues" and goes on. Later steps are recorded after it, so later runs do not try it again; every later step only converges a stack that is already there. A `--reset` repeats every step, and on such a Pi the playbook is refused again.
- **Instead**: the Docker Compose method (`./update.sh`, option 1) updates the same stack in place and keeps your definitions. To run the playbook anyway, copy the compose file and the volumes by hand first, and expect to put the definitions back yourself: no option in the scripts overrides the guard.

Carrying the hand-written blocks over into the override instead was considered and **rejected**: they use a YAML anchor (`logging: *logging`) that cannot cross into another file, they would have to be cut out of the old file by a line parser, and a mistake would put a service nobody verified next to the house DNS. Nothing is lost by refusing, because option 1 covers the same stacks. A Pi that follows internet-pi's own layout (no hand-defined security services) is not affected: the playbook runs as before, with the order in [Option 2](#option-2-ansible-playbook).

---

## System Hardening

`harden_pi_security` in `setup.sh` is the whole hardening phase. Unattended security upgrades, fail2ban, the SSH settings and the sysctl file are listed, with how to undo each, in the main README's [System Hardening](../../README.md#system-hardening). The SSH part is three `sed` edits of `/etc/ssh/sshd_config` (`PermitRootLogin no`, `PubkeyAuthentication yes` and `AuthorizedKeysFile .ssh/authorized_keys`, the last one rewriting whatever that line said, commented out or not, so keys sshd read from another file or directory are no longer read) followed by `systemctl restart ssh`, with a copy of the file made first (`sshd_config.backup.<timestamp>`); none of the three edits is checked with `sshd -t`, which only the X11 drop-in below gets. To undo them, copy the backup back and run `sudo systemctl restart ssh`. With `DRY_RUN=1` they are only printed. This section covers the pieces that live in `lib/system_hardening.sh` (the code), which `setup.sh` applies, `update.sh` applies as far as it needs no question, and `pi-audit.sh` checks. Each of those steps is idempotent, saves what it changes (a timestamped copy next to the file, or in `~/.deathstar-backups`) and undoes a change its validator rejects.

| Setting | `setup.sh` | `update.sh` | `pi-audit.sh` |
|---------|-----------|-------------|---------------|
| Persistent journal | applies | applies | warns when volatile, or when the effective limits are below what the scripts write |
| SSH X11 forwarding off | applies | applies | warns when on |
| No UFW rule for port 3000 | creates none | removes a stale one that opens only 3000; a list or a range that opens it is reported and recorded as a problem | warns when one is there (a range that includes 3000 counts) |
| Suricata log rotation and rule updates | installs the cron jobs | installs them | warns when rules or logs are stale |
| Image CVE scan jobs (only where [deployed](#image-cve-monitoring)) | adds them | adds them | warns when a job, a fresh scan or a clean result is missing |
| ModemManager off, diagnostic tools | applies | applies | warns when ModemManager runs; checks NVMe, throttling and EEPROM |
| Docker log defaults (`daemon.json`) | merges | merges | n/a |
| Console autologin | offers to remove it, on every run (guarded) | never changes login | **fails** when present |
| Raspberry Pi Connect | off unless you ask | never touches it | warns when it runs or is enabled, for any user |
| Passwordless sudo | never | never | notes that a rule exists |

### Persistent journal

The journal was volatile: `journald.conf` itself said `Storage=volatile`, so there was no log history from before the current boot, which is a bad property on a DNS server. `clean.conf` (100M, 7 days) could not fix that on its own. The scripts write the drop-in `/etc/systemd/journald.conf.d/99-persistent.conf` (`Storage=persistent`, `SystemMaxUse=500M`, `MaxRetentionSec=30day`), make sure `/var/log/journal` exists as `root:systemd-journal` with mode 2755, restart journald and run `journalctl --flush`: a restart alone does not move the volatile logs. A drop-in, not an edit of `journald.conf`, so undo is deleting one file. journald reads drop-ins in name order and the later value wins, so a `clean.conf` that an earlier `setup.sh` wrote (recognised byte for byte) would override the new limits: it is retired to `clean.conf.bak.<timestamp>` (the same directory), and the run prints the whole undo, which includes moving that file back: `sudo rm /etc/systemd/journald.conf.d/99-persistent.conf && sudo mv /etc/systemd/journald.conf.d/clean.conf.bak.<timestamp> /etc/systemd/journald.conf.d/clean.conf && sudo systemctl restart systemd-journald`. One you edited is only reported (the run says it sets journald limits of its own that win), and so is any other file read later that still sets `Storage`: the run prints the `grep` that finds it. `pi-audit.sh` judges what journald **applies after every file is read**, not only `Storage`: it warns when the journal is volatile, and when the effective `SystemMaxUse` or `MaxRetentionSec` is below what the drop-in writes.

### SSH X11 forwarding

`/etc/ssh/sshd_config.d/99-hardening.conf` contains `X11Forwarding no`. The `Include` sits at the top of `sshd_config` and sshd keeps the first value it reads, so the drop-in wins over the main file. A drop-in of that name that already holds other settings keeps them byte for byte: `X11Forwarding no` is added above them (unless it already comes first), where sshd reads it first, after a copy to `99-hardening.conf.bak.<timestamp>`; when that copy cannot be made the file is left as it is. The scripts run `sshd -t` before reloading ssh and put the file back when sshd rejects it. Password authentication is never touched: it stays whatever you set. If another file read earlier still sets `X11Forwarding yes`, the scripts say which setting is in force.

### UFW: what the reset keeps

`ufw --force reset` deletes every rule, including the ones other software on the Pi relies on. `setup.sh` snapshots the rules first and puts back, **exactly as written** (comment included), every rule whose destination ports are all on this preserve list:

| Port | Owner |
|------|-------|
| 8443, 8080 | The Death Star Bridge (HTTPS UI, and the plain HTTP port for the Cast announcement) |
| 9050 | The Tor SOCKS proxy (its rule is tailnet-scoped) |
| 44444 (tcp and udp) | The Fing agent |

The rule is **preserve-only: nothing here is ever created**, so a fresh install opens none of these ports. Ports are matched as whole words after the comment is stripped, so `18080` is not `8080` and a comment that mentions a port does not count; a combined list such as `8443,8080/tcp` is read port by port. A rule that mixes a listed port with an unlisted one is not kept (it cannot be replayed as written without carrying the others). A **range** is never kept either: `8000:9000` may open far more than the ports kept here, so a range that reaches a preserved port is reported with that port **by name** ("it opened 8443 (the Death Star Bridge, HTTPS)"), in words that fit the rule's action: an allow or limit rule *opened* the port, a deny or reject rule *blocked* it (and is never described as opening it), and anything else *covered* it. In both cases the script prints the command that puts it back: for a range that blocked a preserved port, the ports you still want blocked one by one (`sudo ufw deny <port>/tcp`). Anything else the reset drops is reported the same way, with the command to restore it. A kept rule that ufw **refused** to take back is reported once, at the moment it fails (below), and not a second time in this list. The rules, and `/etc/ufw/user.rules` and `user6.rules`, are saved to `~/.deathstar-backups/` first.

**When ufw fails, the firewall is never left off or reset blind.** `ufw --force reset` also switches the firewall off, and `setup.sh` runs with `set -e`, so a single refused rule used to end the run between the reset and the `enable`:

- **The rules cannot be read** (`ufw show added` fails): an unreadable list is not an empty one, so nothing is reset. The step ends, `setup.sh` prints that the firewall was not changed, does not record the hardening step as done and stops with exit status `1`; run it again once `sudo ufw show added` works.
- **A rule fails to go back or to be added**: it is reported with the exact command that adds it, recorded as a problem at the end, and the remaining rules are still tried. `ufw --force enable` always runs last. A **kept** rule that fails is also written to `~/.deathstar-backups/ufw-pending.txt` (one `ufw ...` line per rule), because the reset has already removed it from ufw and nothing else remembers it. Setup then does not record the hardening step as done and stops with exit status `1` ("Setup stopped at the firewall step"), after the rest of the hardening was applied. The next `./setup.sh` adds the pending rules to the ones it puts back after its own reset and says so for each ("An earlier run could not put back this firewall rule, so it is tried again"). When every rule is back the file is deleted. To give a rule up, delete its line from the file; a rule that ufw keeps refusing otherwise holds setup at this step. Only lines that are `ufw ...` rules for the preserved ports above are read, and a line is only ever passed to ufw as arguments. If the file cannot be written, setup says so and records that as a problem too.
- **The one exception:** if SSH (`22/tcp`) or DNS (`53`) could not be allowed, `enable` is held back, because a deny-by-default firewall without them would cut off the only way into a headless Pi and every DNS client in the house. The script says so and prints the commands to finish by hand. Like any firewall that is not active at the end, this stops `setup.sh` at the firewall step with exit status `1`, and the next run tries again.

**Why an explicit list rather than "keep everything this repo did not create".** A list says exactly what survives and why, so a rule that nobody can explain is reported instead of silently copied, and it cannot keep the stale port 3000 rule. The cost is that a new service's rule has to be added to `ds_ufw_preserve_ports` in `lib/system_hardening.sh`; the report on the next reset is what tells you.

**The stale port 3000 rule.** ntopng binds `127.0.0.1` only, so an allow rule for 3000 is waiting for something else to claim the port. `setup.sh` never creates one and does not preserve one (3000 is not on the list); `update.sh` deletes an inbound allow rule whose ports are all 3000 (IPv4 and IPv6 together), after saving the rules. A rule that names 3000 together with other ports, or reaches it through a range such as `3000:3010`, is reported and left alone (deleting it would close the other ports too), and `update.sh` records it as a problem, which it lists as "System hardening: UFW: port 3000 is still open ..." under what needs your attention: an update cannot end as a success while 3000 is still open through such a rule. A forwarding, an outbound or a deny rule is never touched. The audit warns if a rule that opens 3000 is there, a range included.

### Suricata cron jobs

The two cron jobs, the rotation script and the rule that a job you already have wins are described under [Suricata upkeep](#suricata-upkeep) in the security stack above. In short: the rule-update job at 04:00 and the rotation job every 6 hours (which includes `stats.log`) are installed when missing, `setup.sh` and `update.sh` both do it, setup's earlier daily rotation job is moved, and a setup of yours wins.

### ModemManager and the diagnostic tools

ModemManager is disabled and stopped: there is no modem. `nvme-cli`, `smartmontools`, `raspi-utils` and `rpi-eeprom` are installed from the normal repositories (one `apt-get update` retry when a package is not found). Without them the audit could not check NVMe SMART, throttling or the EEPROM version. The EEPROM is **check-only**: the audit reports that an update is available and never applies one, because an update stages for the next reboot and changes boot behaviour.

### What stays on purpose

- **avahi-daemon stays.** It handles mDNS discovery for the printer and for the Cast devices the Bridge announces to, so it is not on the disable list.
- **CUPS, wpa_supplicant and exim4 stay** too, for the reasons in the audit: a configured printer, a Wi-Fi fallback and localhost cron mail.
- **Pi-hole blocking is your own switch.** You turn it on and off yourself and it is not tracked: the audit prints its state as an informational line, no script turns it back on, and blocking being off alone still counts as healthy.

### Docker log defaults

`/etc/docker/daemon.json` gets `log-driver` `json-file` with `max-size` `10m` and `max-file` `3`, so containers outside Compose (the Fing agent) are capped whenever they are recreated. The keys are **merged** into the existing file: only missing keys are added, a value you set deliberately differently is kept, and a file that is not valid JSON, or cannot be read, is left untouched and reported (an unreadable file is never merged into an empty one, which would drop every other setting in it). The merge needs `python3`; without it the step is reported and skipped. The JSON is validated before and after (the old file comes back if the result does not validate), the old file is kept as `daemon.json.bak.<timestamp>`, and **Docker is not restarted**: the default applies at the next daemon start, and a running container keeps its own settings until it is recreated.

### Console autologin

The Pi logged its user in on tty1 with no password. Once passwordless sudo exists for maintenance, anyone with a keyboard and a monitor is one command from root. So `setup.sh` offers to remove the drop-in `/etc/systemd/system/getty@tty1.service.d/autologin.conf`, and only when the user cannot be locked out:

- the user has a **usable password** (`passwd -S` shows `P`; a hash is never read or printed);
- the user has an SSH public key, sshd has public-key authentication on, and an accepted key login of the user is in the log (or you confirm at the prompt that you logged in with your key from another computer and it worked).

If either is missing the script says which, changes nothing and prints the command. When it goes ahead it enables **linger** for the user first (`loginctl enable-linger`, so user services such as PipeWire still start at boot without a console session), backs the drop-in up as `autologin.conf.bak.<timestamp>`, removes it and prints the undo command. The change lands **at the next boot**: a live session is never killed.

**The offer is made on every `setup.sh` run**, not only on the run that applied the hardening. It sits outside the resumable `HARDENING` step (as the security stack and Docker's log defaults do), so a decline or a blocker does not use it up: run `./setup.sh` again to be offered it once more, which is exactly what the blocker message says. Nothing needs to be reset for that. At the prompt (`Remove the console autologin now? … (Y/n)`), Enter, `y` or `yes` (in any case) means yes. `n` and `no` decline, and so does anything else, a typo included, and so does the end of input: the autologin stays, and the message says to run `./setup.sh` again or set `DS_REMOVE_AUTOLOGIN=yes`. Set `DS_REMOVE_AUTOLOGIN=yes` to remove it without the question (the checks still apply) or `no` to keep it (`n`, `0` and `false` also mean no; `y`, `1` and `true` also mean yes). A run without a terminal and without the variable changes nothing and prints the command. With `DRY_RUN=1` setup only prints that it would make the offer.

`update.sh` never changes login behaviour on a running system. `pi-audit.sh` **fails** when the autologin drop-in is present, louder when a `NOPASSWD` sudoers rule exists too.

### Raspberry Pi Connect

Connect is opt-in and off by default. A fresh install must not grow a remote-access path nobody watches: on the live Pi its daemon held an outbound cloud connection while `rpi-connect status` claimed it was not running.

**Setup.** `configure_rpi_connect_for_console` is a recorded step (`RPI_CONNECT_CONSOLE`), so it runs once. Without an explicit yes it installs and enables nothing. A yes is `DS_ENABLE_RPI_CONNECT=yes` (`y`, `1` and `true` work too), or `y` at the prompt (`Install and enable Raspberry Pi Connect? (y/N)`: it defaults to no, appears only on a terminal and never under `DRY_RUN=1`). `DS_ENABLE_RPI_CONNECT=no` (`n`, `0`, `false`) skips the prompt. With a yes the step **swaps `rpi-connect` for `rpi-connect-lite`**, the console-only package: it removes `rpi-connect`, installs `rpi-connect-lite`, stops and disables `rpi-connect.service` and enables `rpi-connect-lite.service`. Linking the Pi to your Raspberry Pi account stays yours to do (`rpi-connect on`, then `rpi-connect signin`).

**What was installed before is recorded**, in `~/.deathstar_setup_state`, so `remove.sh` can put the packages back. The first run records it once: a run that resumes after an interruption must not overwrite it with what the first run already swapped. A yes that an earlier run acted on stays recorded even if a later run answers no.

**A Connect that is already installed and running is not turned off by a fresh setup.** Without a yes, setup prints a warning ("Raspberry Pi Connect is installed and its daemon is running … Setup leaves it as it is") with the command to turn it off, and carries on. That is a deliberate choice, not a safety property: setup does not take away a remote-access path it was not asked to change, and the audit warns until you turn it off yourself. `update.sh` never enables or disables it.

**Audit.** `pi-audit.sh` reports Connect's state by looking for its daemon process (`rpi-connectd`) and for enabled units, not by asking `rpi-connect status`, which can say it is not running while the daemon is connected. The units are per user, so it looks at the running user's `~/.config/systemd/user`, at **other users'** homes (`/home` and `/root`: they are private, so they are read as root, and without root the audit says other users were not checked) and at `/etc/systemd/user` (every user). Both the `rpi-connect*.service` links and the `rpi-connect-wayvnc-watcher.path` unit count as enabled, and `systemctl is-enabled` is the fallback. It warns when Connect is running or enabled, for any user, and passes when it is off (installed but off included) or absent. Turn it off with `rpi-connect off`, as the user it is on for.

### Passwordless sudo

**No script in this repo ever creates or edits a sudoers rule, or suggests piping a password anywhere.** If you want passwordless sudo for maintenance, create the rule yourself, by hand, with `sudo visudo -f /etc/sudoers.d/<name>`. Revoke it by deleting that file (`sudo rm /etc/sudoers.d/<name>`). A rule changes what console autologin means, so `pi-audit.sh` reports that a `NOPASSWD` rule exists (as a note: it is not a fault by itself) and fails loudly when it finds autologin next to one. Raspberry Pi OS images may ship such a rule for the first user already, so the note can appear on a stock install.

### Outside this repo

Tor, the Bridge, the local-AI layer, netscan, the Tailscale identity and the Fing agent's account stay outside this repo (see [Outside This Repo](#outside-this-repo-the-bridge-local-ai-tor-and-netscan)). The one interaction that matters is the firewall: see [UFW: what the reset keeps](#ufw-what-the-reset-keeps).

---

## Outside This Repo: the Bridge, Local AI, Tor and netscan

These run on the live Pi next to the stack (the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper) is a second Pi). **No script here installs or configures any of them**, except that `setup.sh` and `update.sh` schedule the [image CVE scan](#image-cve-monitoring) once you have deployed it (and `remove.sh` takes those two jobs out again). The repository holds the Bridge's source and the gatekeeper appliance's, documents the rest, lets `pi-audit.sh` check it read-only, and `setup.sh`, `update.sh` and `remove.sh` otherwise neither remove nor change it. A Pi without any of them is a normal Pi: the audit only notes it.

### The Death Star Bridge source (`bridge/`)

The Bridge is a small web app in `~/network-dashboard`, served by Python's standard library (HTTPS 8443 behind a passkey, plain HTTP 8080 for localhost and the Cast announcement). Its tabs: Overview (with [Cleanup](#cleanup), a DNS Health panel under *Where Queries Go* showing the cached, upstream and blocked shares, queries a minute and a sparkline, a Pi-hole summary, and the Pi's vitals), Fing devices (a repeated address is labelled as the current or a stale lease), Cast (including push to talk; each recorded announcement gets its own file and address, so a later one cannot replace audio a speaker has not fetched yet), Traffic (ntopng), Security (with the image CVE findings as cards), Versions (with a *Local, cron & scanned images* card and a CVE column), [Gatekeeper](#the-gatekeeper-appliance-gatekeeper), Reactor Core and The Eye, plus fixed admin actions (restarts, Pi-hole gravity and blocking, reboot). Its look is a Fluent UI dark theme in vanilla JavaScript: pitch-black pages and cards, a starfield, red-bordered buttons that fill red on hover, a set of Death Star icons, a black-metal Death Star in the header firing a red beam (its pulse stops with reduced motion), a Death Star favicon, and Reactor Core and The Eye in Sith red (green only where something is healthy). It is started from the crontab (`@reboot` and a check every 5 minutes) by its full path; there is no systemd unit.

**Overview vitals** match the Gatekeeper tab: temperature, load, memory and disk meters, memory used of total, disk free of total, CPU cores at their clock, **Throttled now** and uptime. *Throttled now* reads only the live bits of `vcgencmd get_throttled` (under-voltage, Arm frequency cap, throttling or the soft temperature limit at this moment), not the since-boot history that `pi-audit.sh` also reports; it asks through `sudo -n`, and shows a dash where that is refused. The speedtest runs hourly and Prometheus drops a plain reading five minutes after its sample, so the Bridge shows the last result from the past 2 hours with its run time.

**Cast** is silent until you act: opening the tab, polling it or picking a speaker only discovers devices (mDNS) and never connects, so no speaker chimes; the Bridge connects for the first control, app launch, URL or announcement.

Each HTTPS connection does its TLS handshake in its own thread, with 10 seconds to finish it, and the accept queue holds 128: a client that connects and then stalls (a flaky mobile link, a port scan) no longer locks everyone else out, as it did while the listening socket itself was wrapped. After the handshake a read or write that waits 120 seconds ends the connection.

The repository's `bridge/` folder is a byte-for-byte copy of the live source as of 2026-12-25:

| File | What it is |
|------|------------|
| `app.py` | The server: the page, the JSON API, the passkey login, Cast and the admin actions |
| `index.html` | The page, read from disk on every request |
| `versions_tab.py` | The Versions tab and the release-notes security classifier |
| `reactor.py` | Reactor Core: fixed read-only commands and chat with the local model |
| `eye.py` | The Eye: object detection, descriptions and its idle cleanup |
| `cleanup.py` | [Cleanup](#cleanup) on the Overview tab |
| `gatekeeper_tab.py` | The Gatekeeper tab: pulls the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper)'s status API server-side |
| `model_idle.py` | When the model was last used, and unloading it |
| `eye_cleanup.py` | The idle watchdog the crontab runs every minute |
| `image_monitor.py` | The [image CVE monitor](#image-cve-monitoring). Deployed to `~/image-scan/`, not the Bridge folder |
| `restart.sh` | Restarts the Bridge |
| `cast-volume.sh` | Sets the Office speaker's volume through the Bridge, with an optional mute or unmute: `cast-volume.sh <0-100> [mute\|unmute]`. Its header gives the crontab use: `0 mute` at 10 pm, `80 unmute` at 10 am. It logs to `cast-volume.log` beside itself |
| `local_config.example.json` | The keys of `local_config.json`, with placeholders only |

The source is the live Pi's, so it keeps that Pi's user in its paths (`/home/r2-d2/...`); under another user name those paths do not resolve. Its Reboot button needs a passwordless sudo rule for rebooting that only you can add: without one the button shows the commands, and no script here creates the rule. Some [Cleanup](#cleanup) categories use `sudo -n` as well, although the page's admin card still says the Bridge runs without sudo.

**Sign-in.** The first passkey can be enrolled only while no credential is stored. A credential store that exists but cannot be read or trusted keeps enrollment closed for everyone and is never overwritten: `/auth/status` then answers `credential_store_ok: false`, which `pi-audit.sh` fails on.

#### Cleanup

The Overview tab lists what can be cleared with each category's size, a **Clean** button per category and **CLEAN EVERYTHING**, each behind a confirmation. `cleanup.py` answers `GET /api/cleanup` (sizes) and `POST /api/cleanup` with `{"category": "<id or all>", "dry_run": true or false}`. Only the ids below are accepted, each runs its own fixed commands, and one cleanup runs at a time. A dry run reports what would be freed and changes nothing. Both calls sign in as every other API does: from the LAN over HTTPS with a passkey session or the token, plain HTTP answers 403, and localhost is trusted, so anything running on the Pi (a page open in a browser there included) can call them, as it can every Bridge API.

| Id | What Clean does | `sudo -n` |
|----|-----------------|-----------|
| `suricata` | Deletes only expired archives and keeps the recent ones: numbered ones (`eve.json.3.gz`) above 28 or older than 7 days, date-named ones (`eve.json.20261224.gz`, as `rotate-suricata-logs.sh` writes) beyond the newest 28 of each log or older than 7 days. It then rotates the current logs with the live Pi's `~/netscan/suricata-log-rotate.sh`, or, when that script is missing or the container is not running, with its own built-in rotation (rename to a unique date-named archive, tell a running Suricata to reopen or restart it, and compress only once fresh logs exist; a reopen or compression that cannot be verified fails the category and leaves the renamed log whole). The size shown is the expired archives only | only with the container stopped or absent |
| `docker` | Removes **every stopped container** (a stopped stack container or `FingAgent` included), untagged images nothing uses any more, and all build cache. Tagged images and volumes are kept | no |
| `journal` | Vacuums the journal to 50 MB (setup keeps up to 500M and 30 days, so history goes) and deletes `*.gz`, `*.1` and `*.old` under `/var/log` | yes |
| `pihole_logs` | Empties `pihole.log`, `FTL.log`, `webserver.log` and their `.1` files in place. The query history in Pi-hole's database, the last 24 hours included, and gravity are untouched: it does not run `pihole -f` | no |
| `apt_cache` | `apt-get clean` and the package cache index files | yes |
| `tmp` | Removes everything in `/tmp` older than 6 hours, other users' files included. System sockets and private folders, `ssh-*`, `tmux-*` and `.ssh*` entries, sockets and folders with a socket directly inside stay. It reports a failure, and counts no space freed for it, when something could not be removed | yes |
| `user_cache` | Empties `~/.cache` | no |
| `bridge_backups` | Deletes the Bridge folder's `.bak-*` files except the newest of each file | no |
| `bridge_cache` | Empties the Bridge's logs and removes the old announcement temp files (`announce-upload.webm`, `announce.webm`) and `__pycache__`. `versions_cache.json` and the image-monitoring reports are kept, so a clean never turns a known security state into an unknown one | no |
| `container_logs` | Truncates every container's JSON log | yes |
| `netscan` | Empties `~/netscan/*.log` and removes scans and diffs older than 30 days | no |

`sudo -n` never asks for a password: those categories work only where the Bridge's user has passwordless sudo, which no script here sets up. Kept by design: tagged images and volumes, Pi-hole's gravity database, query history and configuration, recent Suricata archives (on a Pi set up from this repository, see `suricata` above), the Bridge's login, CA and `local_config.json`, the model files, the announcement MP3s (the Bridge prunes old ones itself), the version and image-scan reports, and Prometheus, Grafana, ntopng and Fing data.

The page's **Flush Pi-hole logs** admin button is not part of Cleanup: it runs `pihole -f`, which empties Pi-hole's logs **and deletes the last 24 hours of queries from its long-term database**, and its confirmation says so.

#### Local configuration (`local_config.json`)

Values of the owner's own network and devices are not in the source. `app.py` and `cast-volume.sh` read them from `local_config.json` beside themselves (on the Pi `~/network-dashboard/local_config.json`, mode 600). The real file **stays on the Pi and is never committed**: `.gitignore` excludes `bridge/local_config.json`, and `integrity-check.sh` fails if a file of that name is among the files git would add.

| Key | What it is for |
|-----|----------------|
| `pi_lan_ip` | The Pi's LAN address, which the Traffic flags treat as the Pi itself |
| `lan_network` | The LAN in CIDR form: what the Traffic flags count as a local device |
| `ignored_device_ips` | A list of addresses never flagged as an unknown device |
| `dns_check_server` | The resolver the Security tab sends its test query to (default: `pi_lan_ip`, then `127.0.0.1`) |
| `lan_ip_fallback` | The address the speakers are given for the announcement when the Bridge cannot work out its own (default: `pi_lan_ip`, then `127.0.0.1`) |
| `office_cast_uuid` | The Cast device that `cast-volume.sh` sets |
| `gatekeeper_url` | The [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper)'s API, `http://<address>:8787` |
| `gatekeeper_token` | That API's bearer token |

To create it, copy `local_config.example.json` to `local_config.json`, `chmod 600` it, and replace every placeholder (delete a key you do not need: `app.py` does not check the values, apart from `lan_network`). Without the file, or when it is not valid JSON, `app.py` starts with empty and loopback defaults, so the Traffic flags about LAN devices find nothing; `cast-volume.sh` says the UUID is missing and exits 1. `app.py` reads it at start (run `restart.sh` after a change), `cast-volume.sh` on every run, and the Gatekeeper tab on every pull.

Everything else in `~/network-dashboard` stays on the Pi and is ignored by git: the passkey credentials and sessions, the backdoor token, the CA and server keys and certificates, the Fing API key and the ntopng password, the caches (`versions_cache.json`, `model_verdicts.json`), the image-scan reports (`local_images_manifest.json`, `image_scan_summary.json`), activity state, logs, the announcement MP3s, the model files under `eye-assets/` and the `.bak` files.

**Deploying a change is a reviewed file copy, done by the owner.** There is no installer and `push_to_pi.sh` does not touch `bridge/`. `image_monitor.py` goes to `~/image-scan/` (see [Image CVE monitoring](#image-cve-monitoring)); the steps below are for the other files. On the Pi:

1. Keep a dated copy of each file you replace: `cp -p ~/network-dashboard/reactor.py ~/network-dashboard/reactor.py.bak-$(date +%Y%m%d)`.
2. Copy the reviewed file from `bridge/` over it (keep `restart.sh` and `cast-volume.sh` executable) and compare `sha256sum` on both sides. Copy file by file: never mirror `bridge/` over the folder, which holds everything listed above that is not in git. Leave the Pi's `local_config.json` as it is (the example never replaces it), and have it in place before an `app.py` or `cast-volume.sh` that reads it.
3. `~/network-dashboard/restart.sh` (a change to `index.html` or `cast-volume.sh` alone needs no restart), then check `./pi-audit.sh` (the *Death Star Bridge* and *Local AI* sections) and open the page.

**Rollback:** copy the `.bak-<date>` file back, run `restart.sh` and check again.

### The gatekeeper appliance (`gatekeeper/`)

A second Pi 5 (4 GB), **not the Death Star Pi**, set up by hand on 2026-12-25. It serves the [unlock page](#the-unlock-page) for this Pi's encrypted root and a [status API](#the-status-api) for the Bridge. It is headless, takes SSH keys only, its firewall admits only the LAN and the tailnet, it uses Pi-hole for DNS and installs security updates unattended. Its SD card is deliberately not encrypted (see [The trade-off](#the-trade-off)).

[`gatekeeper/`](../../gatekeeper/README.md) holds both services' source and units byte for byte. **The appliance was built live; this repository cannot install it.** No script here installs, copies or changes anything on it: `push_to_pi.sh` deploys only `deathstar-pi-hole-setup/`, and `setup.sh`, `update.sh` and `remove.sh` stop with exit `1`, before changing anything, on a machine that has `gatekeeper-api.service` or `gatekeeper-unlock.service` in `/etc/systemd/system/`. `pi-audit.sh` never connects to it.

#### The unlock page

`unlock_server.py` (Python's standard library, IPv4) serves an HTTPS page on port 8443 with a hologram Death Star (Three.js r160, vendored in the folder with its MIT header and served by the appliance, never from a CDN), a passkey field and the core's state: **UP**, **WAITING** (its initramfs answers, so it can be unlocked) or **DOWN**. Submitting opens SSH to the Death Star Pi's initramfs with the appliance's own unlock key and a pinned host key, and types the passphrase into `cryptroot-unlock`.

**Who and how often:**

- only enrolled device addresses are answered (the owner's PC, phone and stormtrooper, over the LAN or the tailnet, both checked live on 2026-12-25; loopback always). Any other device gets 403. Each enrolled device is reserved in the router's DHCP, so its LAN address does not move;
- unlock is refused when the core is already up or not waiting, one unlock runs at a time, and each device gets at most 5 attempts in 10 minutes.

**Passkey handling:** typed fresh every time. Paste is allowed; autocomplete, autocorrect and spellcheck are off and password managers are told to ignore the field; the field is emptied on submit, on page show and hide, and when the tab is hidden. The page uses no `localStorage`, `sessionStorage` or cookies. The server holds it only in memory (the byte arrays are zeroed afterwards; Python's own temporary copies cannot be), writes it to the SSH terminal, and never puts it in an argument, the environment, a file or a log. Requests are not logged at all: the journal records only a refused device's address and an attempt's address with `ok` or `rejected`. Responses carry `Cache-Control: no-store`, a Content-Security-Policy, `X-Frame-Options: DENY` and no referrer.

**Warp and favicon:** on submit, and about 2.5 seconds after the page opens while the core is already up, the station recedes into a hyperspace warp. Once the core reads up, the page goes on to the Bridge at `https://bridge.empire:8443/`. A refused passkey or a failed transmission stops the warp and shows why. A Death Star favicon is inline in the page and served at `/favicon.svg` and `/favicon.ico`.

**Its address:** `https://unlock.empire:8443/` is a Pi-hole DNS name for `gatekeeper.gate`. The certificate is signed by the Bridge's own CA and names `unlock.empire` and the appliance's other names and LAN and tailnet addresses, so devices that already trust that CA need nothing installed. When the core is down, the house DNS is down with it: the enrolled PC and stormtrooper have hosts-file entries for the unlock names, and the appliance's LAN or tailnet address always works without the core.

**Machine values** (the initramfs and core addresses and the enrolled devices) live only in `~/unlock/local_config.json` (mode 600) on the appliance. Missing or invalid, it fails closed: loopback only, no targets. [`local_config.example.json`](../../gatekeeper/unlock/local_config.example.json) holds placeholders only. That file, the certificate and key, the SSH unlock key and the pinned host key (`initramfs_known_hosts`) are never committed.

**The Death Star Pi's side:** the appliance's unlock key is a line in the Pi's Dropbear `authorized_keys` beside the owner's own keys, added by hand before the initramfs was rebuilt. No script here writes that file, so a later rebuild keeps the line. The audit's [disk encryption checks](../../README.md#encrypted-root-and-remote-unlock) count it among the initramfs keys.

#### The trade-off

The appliance's SD card is not encrypted, so that it can boot unattended. It holds no passphrase, but it does hold the SSH unlock key, and **someone who takes or swaps the card could serve a look-alike page that captures the passphrase** (an evil-maid attack). That is the owner's deliberate choice.

#### The status API

**The API** (`gatekeeper_api.py`, Python's standard library, port 8787, IPv4):

- **Source first:** only loopback, `192.168.0.0/24` (the LAN it was written for: on another subnet edit that list before deploying, or LAN requests get 403) and the tailnet ranges are answered. The appliance's firewall limits the port the same way (set by hand; nothing here does it).
- **Then the token:** every request needs `Authorization: Bearer <token>`, matched against the `token` file beside the script. A missing or empty file refuses everyone. The connection is plain HTTP, so on the LAN the token crosses it unencrypted; over the tailnet Tailscale encrypts it.
- **It only reads:** `GET /api/v1/status` (and `/health`) answers vitals read on each request, Tailscale state cached for 30 seconds and software, services and pending updates cached for 5 minutes. It never runs `apt update` (pending updates are what the lists already on disk say), and there is nothing to POST to.
- **Unknown is said as unknown.** The unit runs with `NoNewPrivileges=true`, so `ufw status` cannot be asked; the firewall is judged from `ENABLED=` in `/etc/ufw/ufw.conf` and the `ufw` unit: `ENABLED=no` is off, `ENABLED=yes` with the unit active is on, anything else is **unknown** with the reason. That is the configured state, not the live rules (`sudo ufw status` on the appliance shows those). When `apt list --upgradable` fails, updates are **unknown** with apt's error, never an empty list.

**The Bridge's Gatekeeper tab** (after Versions; `#gatekeeper` opens it) shows vitals, system and software, network and services, and waiting OS updates, refreshed every 5 seconds while open. `gatekeeper_tab.py` pulls the API from the Pi itself (4 second timeout and cache), so the browser never gets the address or token. With no `gatekeeper_url` or `gatekeeper_token`, the example's placeholders or a URL that is not `http(s)`, it reads **NOT CONFIGURED** and asks nothing. An appliance that does not answer reads **OFFLINE**, or shows the last good data marked **STALE** with the error.

#### Setting one up by hand

On the appliance. First the status API:

1. Copy `gatekeeper_api.py` to `~/gatekeeper-api/`, and make its token: `(umask 077; python3 -c 'import secrets; print(secrets.token_hex(32))' > ~/gatekeeper-api/token)`.
2. Copy `gatekeeper-api.service` to `/etc/systemd/system/`, change its `User=` and `ExecStart=` to your user and path, then `sudo systemctl daemon-reload && sudo systemctl enable --now gatekeeper-api`.
3. Let only your LAN and tailnet reach the port: `sudo ufw allow from <your LAN> to any port 8787 proto tcp` and `sudo ufw allow in on tailscale0 to any port 8787 proto tcp`.
4. Put its address and that token into the Bridge's [`local_config.json`](#local-configuration-local_configjson) on the Death Star Pi.

Then the unlock page:

1. Copy `unlock_server.py`, `index.html`, `three.min.js` and `local_config.example.json` to `~/unlock/`; copy the example to `local_config.json`, `chmod 600` it and fill in the addresses.
2. Make the unlock key on the appliance, `ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_unlock -N ''`, add its public half to the Death Star Pi's Dropbear `authorized_keys` and rebuild that Pi's initramfs. Save the initramfs's host key as `~/unlock/initramfs_known_hosts`, taken from the Pi itself, not over the network.
3. Put a TLS certificate and key for the appliance's names in `~/unlock/cert.pem` and `key.pem` (the live one is signed by the Bridge CA, from a request made on the appliance, so the CA key never left the Death Star Pi).
4. Copy `gatekeeper-unlock.service` to `/etc/systemd/system/`, change its `User=` and paths, then `sudo systemctl daemon-reload && sudo systemctl enable --now gatekeeper-unlock`, and allow TCP 8443 from your LAN and on `tailscale0` as for the API.

#### Tested status and known gaps

The owner confirmed the page and the API working on the live appliance. **The end-to-end proof, a deliberate reboot of the Death Star Pi unlocked from this page, has not been done yet.** From this repository both are unit-tested with stand-ins; neither has been installed from it.

Known gaps (the source is a copy of the appliance's files, fixed there first):

- **One silent client blocks the whole unlock page.** The TLS handshake runs in the accept loop with no timeout, so a device that connects and sends nothing (any device that reaches the port, enrolled or not) stops everyone else until it goes away. Restart the service, or unlock by SSH, if the page hangs.
- If the initramfs's Tailscale node is down but its SSH answers on the LAN, the core reads **UP** and unlock is refused.
- The redirect to the Bridge, once scheduled, is not cancelled: the warp can stop (the core dropped, or the passkey was refused) and the page still leaves about 3 seconds later.
- With a missing or invalid `local_config.json` the status request fails with an error instead of answering, so the page reads *Gatekeeper status unreachable*.
- The server does not check `Origin` or `Content-Type`, so a page open on an enrolled device can post guesses and use up its 5 attempts.
- A changed initramfs host key reads *passphrase rejected*.

### Image CVE monitoring

Optional, set up by hand on the live Pi on 2026-12-24. [`bridge/image_monitor.py`](../../bridge/image_monitor.py) checks every image on the Pi: the running containers, the nightly cron image (netscan's nmap), rollback copies, base images and unused ones. It never pulls, builds or restarts anything, and removes nothing of yours. The one thing it writes to Docker: for an ntopng image without version labels it creates a temporary container that is **never started**, copies the dpkg status file out of it and removes it (nothing in the image is run). It runs at low priority on two cores so DNS keeps its CPU:

- **manifest** (every run): `docker inspect`, image age and upstream state: Docker Hub digests, ntop's package index for ntopng (versions from the image's labels, or else from its dpkg status, so a build from this repository is compared too), the Fing agent by its image layers and registry digest (never by image ID; a container created from the current `latest` is compared by its own registry digest), and Mozilla's Firefox version feed. An image with no registry digest on disk is `unknown`, not drifted, and so is a running ntopng whose versions cannot be read;
- **SBOMs** (Syft) and a **Grype** scan: the daily run rescans the stored SBOMs (one is made only for a new image), the weekly one makes them all again;
- **rules**: an apt update of Firefox or Chromium is a security check although its suite is not named `-security`; a tag re-pushed upstream is `unknown`, to be inspected, never normal; a known-exploited (KEV) CVE is listed whatever its severity, with or without a fix; an ntopng build behind ntop's index is drift, counted in days (the Security tab makes it `high` after more than 7 days, and the Versions row says so); a running or cron image over 90 days old is flagged, and so is a digest-pinned one of any role (pinned does not mean current); an upstream check that fails, a Grype database that could not be updated, and a scan or manifest older than 48 hours are `unknown`, not all-clear.

**A run that cannot prove what is there writes no all-clear.** When Docker cannot be listed (or lists no container, or only part of the containers and images), the run keeps the previous reports with their findings and dates, marks both with `inventory_error` and exits `2`; with no previous report it writes an empty one carrying the same mark. A scan that cannot finish marks the previous summary the same way. The Security tab and the audit show a marked report as `unknown` until a run succeeds.

It writes `local_images_manifest.json` and `image_scan_summary.json` into `~/network-dashboard/` (the Bridge's Versions and Security tabs and `pi-audit.sh` read them), and keeps its SBOMs, Grype database, cache and logs (the cron jobs write `logs/monitor.log`) in `~/image-scan/`. All of that stays on the Pi and is git-ignored.

**Deploying it** (your user must be able to run Docker, and the Bridge's folder must exist). Copy the script from your checkout, `ssh <user>@<pi> mkdir -p image-scan/bin` and `scp bridge/image_monitor.py <user>@<pi>:image-scan/`, then on the Pi install the two tools, checking each download against its pinned SHA-256:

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
/usr/bin/python3 ~/image-scan/image_monitor.py weekly      # the first run; it takes a while
```

Then run `./update.sh` (or `./setup.sh`). Where the monitor, syft, grype, the monitoring stack and the Bridge's folder are all there, and no job runs the monitor yet, it adds (after saving your crontab):

```text
23 5 * * 1-6 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '/home/<user>/image-scan/image_monitor.py' daily >>'/home/<user>/image-scan/logs/monitor.log' 2>&1
43 5 * * 0 nice -n 19 ionice -c 3 taskset -c 0-1 /usr/bin/python3 '/home/<user>/image-scan/image_monitor.py' weekly >>'/home/<user>/image-scan/logs/monitor.log' 2>&1
```

A lock inside the script stops two runs from overlapping. A job of yours that already runs the monitor wins. `remove.sh` takes out only the two jobs setup added (with the monitoring stack or Docker itself) and never deletes `~/image-scan/` or the reports; a Docker cleanup keeps images tagged `rollback`. What `pi-audit.sh` judges is in [What It Checks](#what-it-checks).

**Old verdicts in the Bridge.** The Versions tab takes the manifest's verdict for ntopng and Fing, and lays the manifest and scan over its saved result again on every read (the Versions tab, the Security tab, and Reactor Core's `/versions` and `/security`):

- a manifest older than the Versions tab's own check does not replace what that check proved;
- `current` from a manifest that is older than 48 hours, or that a failed run marked (`inventory_error`, however young), reads `unknown` with the reason, on the Versions row and in the *Local, cron & scanned images* card, and the Security tab lists that row beside the failure. So does a saved `current` that came from the manifest, once the manifest ages, is marked, is emptied or is deleted;
- Fing stays `current` when the Versions tab's own check proved it (its image layers and registry digest) within the last 48 hours and after any failed run; a `current` filled in from the manifest because Docker Hub gave no answer is not such a proof;
- a failed scan that leaves the manifest unmarked does not touch the manifest's verdicts; the CVE state warns on its own;
- a manifest entry for an image that has since been rebuilt reads `unknown`, and so does a saved `current` from the manifest once a fresh manifest has no running entry for that container;
- a registry check that fails, or a registry the checker cannot ask, is unknown priority: the Security tab lists it, and Reactor Core's `/versions` says `unknown (registry error)`;
- Reactor Core's `/security` lists each unknown under `UNKNOWN`, beside any high-priority item; with unknowns and nothing high it opens with `Security update state unknown - not an all-clear:`, and it says `No high-priority security updates waiting.` only when there is neither.

**A scan counts only for the image it scanned.** The scan records each image's `image_id`. Once the running container (or the manifest entry, which covers the cron image) has another one, or either side has none, that image reads **UNKNOWN — NOT SCANNED** on its Versions row and in the *Local, cron & scanned images* card, the Security tab lists it as unknown (never the old findings, and never a clean result), and the Versions header reads **totals UNKNOWN** with the changed images' names instead of the old counts. The audit applies the same rule against the manifest. Scanned totals that are missing or empty read unknown too. Rollback and unused images do not affect the totals. A rescan (`image_monitor.py daily`) clears it.

**Known gaps** (the Bridge source is a copy of the live files, fixed there first):

- A running image the last scan does not cover at all (a new container) is **NOT SCANNED** on its row, but the Security tab does not list it and the header's totals stand.
- When the monitor's first run fails, its empty report shows in the Versions header as `fixable critical 0, high 0, KEV 0`. The Security tab says unknown.
- A saved Versions row keeps the image it saw: when the manifest already names a newer one, the row shows the old scan until the next check, while the Security tab and header say unknown.

**What was updated alongside it** (on the live Pi, 2026-12-24; no pin, version or guard in this repository changed):

- **Firefox** 161.0 to 162.0 from apt (114 vulnerabilities fixed upstream). Mozilla already had 162.0.2, which the Pi's repository did not offer yet, so the monitor keeps asking for a security check.
- **Suricata** `8.0.9`, re-published under the same tag: pulled and recreated, the old image kept under a rollback tag, same configuration, 53,820 rules.
- **ntopng** rebuilt from ntop's newest packages (ntopng 7.1.261223-30841, ntopng-data 7.1.261223, nDPI 6.1.0-6278) with the base image pinned by digest, the `.deb` files verified by GPG and SHA-256, OCI provenance labels, and the previous image and build folder kept for rollback. This repository's `Dockerfile` and `DS_NTOPNG_*` versions are unchanged, so an install from here does not carry that provenance (the monitor reads its versions from dpkg status instead).

### Local AI

Optional, and set up by hand on the live Pi on 2026-12-23.

- **Ollama** (0.40.25 then), installed from its arm64 tarball into `/usr/local`, run by a dedicated `ollama` system user from a custom systemd unit: it listens on `127.0.0.1:11434` **only** (no firewall rule opens it; it has no login), starts at boot (after the unlock on an encrypted root), and is kept in its place with `Nice=10`, idle I/O priority, `CPUQuota=300%` (a core stays free for DNS), `MemoryMax=6G`, one request and one loaded model at a time, a 5 minute keep-alive and `NoNewPrivileges`, `PrivateTmp` and `ProtectSystem`.
- **One model in use, `qwen3:4b-instruct-2507-q4_K_M`** (2.5 GB on disk, about 3.5 GB of RAM loaded; a `qwen3.5:2b` was pulled there on 2026-12-24 to compare, and nothing uses it), with two jobs:
  - **Reactor Core chat.** The Bridge asks Ollama on localhost; the browser never talks to it. The model is told it cannot act and must not invent readings. Input that starts with `/` never reaches the model: it runs one of the fixed read-only commands `/status`, `/audit` (the Pi's `~/pi-audit.sh`), `/security`, `/versions`, `/containers`, `/dns`, `/devices`, `/tailnet`, `/gravity`, `/help` and `/clear`. There is no shell and no model-generated command, and restarting, toggling blocking, updating and rebooting are deliberately not commands. `/versions` and `/security` read what the Versions tab shows (the manifest and scan laid over its saved result, not the saved file), and like opening that tab they start a new check in the background when the result is missing or older than 6 hours. Input is capped at 1000 characters and 8 messages of history, at 20 inputs a minute and one inference at a time (a busy reply otherwise). Both jobs ask Ollama for two threads (`num_thread: 2`): under the unit's CPU quota its default thread count crawled (0.29 tokens a second). On the live Pi on 2026-12-24 a warm chat answer then took about 4 seconds and a classification about 9; the first one after the model was unloaded also waits for it to load.
  - **Release-notes security classifier** (Versions tab). Pattern matching is the floor: advisory IDs (GHSA, CVE), a stated number of advisories or a stated security release in the notes of every release newer than the running one mean `high`. The model may only **upgrade** `normal` to `high`, and only with a sentence quoted from the notes; a quote that is not there word for word discards its verdict. Release pages are read to the end of the list (GitHub orders by creation date, so a backport proves nothing). Only a history read in full, with the new release in it and the running version known, can read `normal`: a floating tag, a missing release, a failed fetch or more than 1000 releases read `unknown`, never guessed (a `high` found stays). A tag re-pushed upstream is `unknown` until you inspect it. A model verdict is cached per release notes, so a floating tag that gets new notes is classified again. A check whose Docker inventory fails keeps the previous results and reports the error. It flags; it never pulls, bumps or restarts. The Bridge's `security_updates` (in `versions_cache.json` and the Security tab) lists `high` and `unknown` items, the image monitoring's included; Reactor Core's `/security` lists the `high` ones, then the unknown ones, and says the state is unknown when the cache is missing or unreadable. The live Pi's cron copy of the audit reads them; this repository's `pi-audit.sh` reads the [image scan](#image-cve-monitoring) reports, not the release classifier.
- **The Eye.** The viewing device's camera (the browser asks permission; HTTPS only) sends frames to the Pi, which finds objects with YOLO11n and, when you tap a box, describes it with Florence-2 (about 12 to 15 seconds). Frames are processed in memory and never recorded or stored; a picture is made only when you press share. Stopping, leaving fullscreen or switching tabs releases the camera.
- **Idle watchdog.** A crontab line runs `eye_cleanup.py` every minute. After about 2 minutes without use it ends the Eye session (through the Bridge's localhost endpoint, so Florence-2's memory is really freed) and asks Ollama to unload `qwen3`, but never while a chat or a classification is in flight. If the Bridge cannot be reached or does not confirm that the session ended, the session stays open and the next run tries again. The next use loads them again, which costs that first answer some time.
- **Model files and sizes:** the `qwen3` model in Ollama's model directory (2.5 GB); `~/network-dashboard/eye-assets/yolo11n.onnx` (10.4 MiB) and `eye-assets/florence2-base/` (about 265 MB: the quantized ONNX vision encoder, encoder, embedding and merged decoder under `onnx/`, plus `tokenizer.json`, `config.json` and `added_tokens.json`). The Eye also needs the Python packages `onnxruntime`, `tokenizers`, `numpy` and `Pillow` for the Bridge's user.
- **Thermal note:** sustained inference warms the Pi and can throttle it. The unit's CPU quota and the watchdog are the mitigation.

**Rebuild outline** (nothing here does it for you), in this order:

1. The Bridge: the files from `bridge/`, its [`local_config.json`](#local-configuration-local_configjson), certificates and login files from your backup of the Pi (or a new `local_config.json` from the example).
2. The Python packages above, `cryptography`, which the passkey login uses, and `pychromecast` in a virtual environment at `~/cast-venv` for the Cast tab.
3. Ollama's arm64 release into `/usr/local`, the `ollama` user and the unit with the limits above, then `sudo systemctl enable --now ollama`.
4. `ollama pull qwen3:4b-instruct-2507-q4_K_M`.
5. The YOLO11n and Florence-2 base ONNX files into `~/network-dashboard/eye-assets/`.
6. The watchdog's crontab line: `* * * * * /usr/bin/python3 /home/<user>/network-dashboard/eye_cleanup.py >>/home/<user>/network-dashboard/eye-cleanup.log 2>&1`.
7. `./pi-audit.sh` and read its *Local AI* section.

### Tor SOCKS proxy

A **client only** proxy for the owner's own `curl` use, on port 9050, bound to localhost and the tailnet address; the LAN is refused. It is not a relay or an exit (no `ORPort`, no `DirPort`) and its port must never be forwarded on the router. From a tailnet device, address the Pi by its tailnet address (the LAN host name resolves to where Tor deliberately does not listen): `curl --socks5-hostname <pi-tailnet-address>:9050 https://check.torproject.org/api/ip`. A proxy is not an anonymity guarantee. The only thing this repo does for it is keep its firewall rule when `setup.sh` resets UFW.

### netscan

Scripts the owner keeps in `~/netscan/`, run from the crontab: a nightly network scan at 03:00 (its results in `~/netscan/scans/scan-*.xml`, changes in `diffs/`), `suricata-update` and a rule reload in the Suricata container at 04:00, and Suricata log rotation every 6 hours (`suricata-log-rotate.sh`, `30 */6 * * *`, 28 compressed rotations: `eve.json` grows about 1.6 GB a day there, so daily rotation let it pass the audit's 1 GiB warning every night). What `setup.sh` and `update.sh` do on their own: they add Suricata's two cron jobs only when no job of yours already does that work (see [Suricata upkeep](#suricata-upkeep)), so on the live Pi they add none; the nightly scan is set up by no script here.

---

## Library Scripts

The files in `lib/` are used by the scripts named in the table (sourced, except `rich_helper.py`, which they run); `pi-audit.sh` uses only `lib/boot_unlock.sh`. You do not run them yourself. `push_to_pi.sh` deploys them with the scripts.

| File | Used by | What it does |
|------|---------|--------------|
| [`lib/config_loader.sh`](#libconfig_loadersh) | `setup.sh`, `update.sh`, `status.sh`, `remove.sh` | Loads `lib/config.json` into `DS_*` variables |
| [`lib/log_handler.sh`](#liblog_handlersh) | `setup.sh`, `update.sh`, `status.sh`, `remove.sh` | Logging |
| [`lib/rich_helper.py`](#librich_helperpy) and [`lib/rich_installer.sh`](#librich_installersh) | `setup.sh`, `update.sh`, `status.sh`, `remove.sh` | Formatted terminal output, with a plain fallback (`status.sh` and `remove.sh` run the installer as they start, `setup.sh` and `update.sh` once their unlock guard is in place) |
| [`lib/stack_versions.sh`](#libstack_versionssh) | the libraries below, `integrity-check.sh` | The one list of container images and their pinned versions, and the Ansible and PADD pins |
| [`lib/boot_unlock.sh`](#libboot_unlocksh) | `setup.sh`, `update.sh`, `remove.sh`, `pi-audit.sh` | The remote unlock of an encrypted root: checks, and the guard around package operations |
| [`lib/stack_hardening.sh`](#libstack_hardeningsh) | `setup.sh`, `update.sh`, `status.sh`, `remove.sh` (its messages, for the unlock guard) | Keeps passwords out of compose files and applies the post-playbook hardening |
| [`lib/stack_migration.sh`](#libstack_migrationsh) | `stack_hardening.sh` and `security_stack.sh` | Brings base compose files forward when they match a known-old pattern |
| [`lib/security_stack.sh`](#libsecurity_stacksh) | `setup.sh`, `update.sh` | Installs and updates the [security stack](#security-stack), including the Unbound swap |
| [`lib/system_hardening.sh`](#libsystem_hardeningsh) | `setup.sh`, `update.sh` | The operating-system side of [System Hardening](#system-hardening) |

### lib/config_loader.sh

Reads `lib/config.json` and exports its values as `DS_*` variables. It requires `jq` to read the file; without `jq` (or without the file) it prints the reason and returns failure instead of silently ignoring the user's configuration, and every script that loads it (`setup.sh`, `update.sh`, `status.sh`, `remove.sh`) then stops with exit code `1` before doing any work. Setup does not install `jq`; install it once with `sudo apt update && sudo apt install -y jq`. When `jq` is available, missing keys still use their built-in defaults. It expands `$HOME` in paths. What it provides:

- hostnames: new `deathstar-core`, original `raspberrypi`, domain `deathstar.core`
- paths: `~/Repo/internet-pi`, `~/Repo/deathstar-pi-hole-setup`, the stack directories under `~`
- service ports: Pi-hole 80, Grafana 3030, Prometheus 9090. They tell the scripts where to look (`status.sh`, `update.sh`), which Grafana port UFW opens and which URLs the setup summary prints; they do not change what the containers publish, which the compose files decide
- the internet-pi repository URL
- the state and configuration files (`~/.deathstar_setup_state`, `~/.deathstar_config`)
- the logging settings (file names, rotation size and count, debug, performance and error-trace switches)

`lib/config.json` also carries keys that nothing reads or uses: `hardware.pi5_optimizations` (the Pi 5 tuning is chosen by finding "Raspberry Pi 5" in `/proc/cpuinfo`, whatever that switch says), `repositories.internet_pi.local_path` (the loader uses `system.paths.internet_pi_dir`), `system.paths.home_dir` and the `_description`, `_version` and `_last_updated` notes. Changing them changes nothing.

`config.json` is also read on your computer by `push_to_pi.sh`, `connect_to_pi.sh` and `integrity-check.sh`, with a different file (the one in the repository root); see [../host/README.md](../host/README.md).

The library also has `ds_refuse_on_gatekeeper`, which `setup.sh`, `update.sh` and `remove.sh` call right after loading it: it stops them on the [gatekeeper appliance](#the-gatekeeper-appliance-gatekeeper).

### lib/log_handler.sh

The logging library behind `deathstar-pi.log`. It depends on `config_loader.sh` and provides:

- levels `DEBUG`, `INFO`, `SUCCESS`, `WARNING`, `ERROR` and `CRITICAL`, with colours on the terminal
- plain-text log files in `lib/`, next to the library (not JSON): one line per event, `[timestamp] [session] [script] [pid] [LEVEL] [caller] message`, optionally followed by `[CONTEXT: …]`. The files are `deathstar-pi.log` (everything), `deathstar-pi-errors.log` (errors, with a stack trace each unless `enable_error_trace` is off), `deathstar-pi-performance.log` (timings, unless `enable_performance` is off) and `deathstar-pi-debug.log` (only when `enable_debug` is `true` in `lib/config.json`; `--debug` and `DEBUG=true` only show the debug messages on screen)
- timers for operations, error context and per-script sessions

**Only the main log rotates.** The logger renames `deathstar-pi.log` to `deathstar-pi_<timestamp>.log` when it passes `LOG_MAX_SIZE` (default 50M, `logging.rotation.max_size`) and keeps `LOG_MAX_FILES` (default 5, `logging.rotation.max_files`) of them. `./setup.sh`'s cleanup step, which runs once, also rotates it when it is over 10 MB, keeping 3. The debug, error and performance logs are never rotated, so they grow until you trim them. These log files are not deployed or overwritten by `push_to_pi.sh`.

### lib/rich_helper.py

A small Python program that draws the formatted output (headers, panels, tables, progress bars) with the [Rich](https://github.com/Textualize/rich) library. It needs `python3` and `rich`. Where Rich is not available the scripts print plain coloured text instead, so nothing in them depends on it (the one exception, `setup.sh` stopping when Rich cannot be installed, is described under [lib/rich_installer.sh](#librich_installersh)).

### lib/rich_installer.sh

`ensure_rich_available` makes sure Python 3, pip and Rich are installed and up to date, installing what is missing with `sudo apt` and installing or upgrading Rich with `pip3 install --break-system-packages`. `status.sh` and `remove.sh` call it as they start, `setup.sh` and `update.sh` once their [unlock guard](#libboot_unlocksh) is in place, so each of them can run those commands (this is why `status.sh` is not purely read-only). On an encrypted root it runs no `apt` outside that guard, because a package install could rebuild the initramfs unchecked. A Rich that is installed but cannot be upgraded is kept. If Rich is missing and cannot be installed, `update.sh`, `status.sh` and `remove.sh` carry on with plain output, but `setup.sh` stops at that point: it runs with `set -e` and the call is not guarded. `install_rich_with_fallback` (`pip3`, then the `python3-rich` package, then `pip3 --user`) is defined here but no script calls it today.

### lib/stack_versions.sh

The one list of container images the Pi runs, `DS_STACK_IMAGES` (`<compose service>=<image>`), with every tag checked against what was already running on the live Pi on 2026-12-19 (`pihole`, `grafana` and `ntfy`: 2026-12-23). It also pins the two tools installed outside the compose stacks, `DS_ANSIBLE_VERSION` and `DS_PADD_VERSION` with `DS_PADD_SHA256`, holds `DS_RETIRED_IMAGES` (images an update may replace with the pinned one of the same service), `DS_FING_IMAGE` and `DS_LOCAL_BUILD_SERVICES` (ntopng: built on the Pi and never pulled, whatever its compose definition says), and answers `ds_stack_image`, `ds_image_repo`, `ds_image_tag`, `ds_image_state` (current, old or custom) and `ds_stack_markdown_table`, which prints the table in the main README. `integrity-check.sh` fails when the compose template or that table disagrees with the list. Apart from the ntopng package versions, which `lib/security_stack.sh` pins, nothing is hard-coded elsewhere in the scripts: see [Pinned Images and the Migration](#pinned-images-and-the-migration) for how a version is changed.

### lib/boot_unlock.sh

What `pi-audit.sh` checks and `update.sh`, `setup.sh` and `remove.sh` protect on an encrypted root (the layout is in the [main README](../../README.md#encrypted-root-and-remote-unlock)). It only reads the encryption: nothing in it creates, changes or removes a LUKS container, a key, `crypttab` or a hook. It decides whether the root is encrypted, checks the hooks, refuses boot settings that make the firmware load other files, finds the initramfs the firmware loads and inspects it with `lsinitramfs` and `unmkinitramfs` (in a private temporary directory removed before it returns), and checks that the kernel command line selects the encrypted root. The guard (`ds_unlock_update_begin`, `ds_unlock_update_verify`) saves the boot partition's kernel, initramfs, device trees, `config.txt`, command line file and `autoboot.txt` to `/var/backups/deathstar-initramfs/<time>-<random>/` (root only, the newest three kept) before a package operation, and when the operation changed them checks the boot settings, the new image, the boot kernel and the command line, and puts the saved files back (removing an `autoboot.txt` or `kernel_2712.img` that was not there) if the Pi could not be unlocked (or booted) with them. A crypttab source in the image that cannot be compared with the container, a boot file that cannot be read, or files that change while they are checked and copied count as not verified. The kernel and the config.txt filters follow the board's model (`/proc/device-tree/model`), not the running kernel. The files are restored together; rebuild kernel and initramfs together with the command it prints. `update.sh` verifies after its upgrade, before its final checks, right before its reboot and from its `EXIT` trap; `setup.sh` and `remove.sh` begin the guard before their first package step and verify before every reboot, before reporting success and from their `EXIT` trap (`setup.sh` also after its upgrades).

### lib/stack_hardening.sh

Keeps the stacks that internet-pi deploys free of plain-text passwords and in a hardened layout. Every function can be run any number of times. It keeps Pi-hole's admin password only in `~/pi-hole/.env` (mode 600), sets Pi-hole's DNS listening mode to "all" (so Tailscale and other clients are answered), removes Grafana's first-start password once Grafana has stored it, removes the leftover template basic-auth password from Grafana's provisioned datasource (the playbook copies it back on every run), keeps the Shelly password in its own `.env`, and sets `pihole_enable: false` in internet-pi's `config.yml` so the playbook never overwrites `~/pi-hole`. `ds_apply_stack_hardening` runs all of that and then the migration of both stacks, after every playbook run. The Pi-hole exporter's port is bound to localhost by the **migration** (the same exact port matcher as every other exporter, so `"0.0.0.0:9617:9617"`, `/tcp` and a trailing comment are all recognised), not by a separate edit. The library also owns the safe-rewrite path every compose edit goes through: a timestamped backup, `docker compose config -q` to validate, and restore on rejection, and `ds_backup_monitoring_base`, which copies the monitoring base file before a playbook run replaces it. `status.sh` uses its checks.

### lib/stack_migration.sh

Brings the base `docker-compose.yml` files (`~/internet-monitoring` and `~/pi-hole`) forward when a service matches a **known-old pattern**, and leaves everything else alone and says so. It is a line-based rewriter, not a YAML library: comments, quoting and key order in your file survive. It reads the live Pi's flow-style logging (`options: {max-size: "10m", max-file: "3"}`) as well as the block style, so a file that already has the log limits is recognised as current. A service that does not match a known pattern is reported, never repaired by guessing; a Prometheus whose scalar console flags cannot be edited is **held** (not moved to v3) and said so. It never renames a volume. See [Pinned Images and the Migration](#pinned-images-and-the-migration) for the patterns and the rules. `tests/migration-tests.sh` feeds it a fresh internet-pi base, an old hand-edited base, the current live base (a fixture with the live file's real structure) and a custom one it must refuse to guess at.

### lib/security_stack.sh

Installs, updates and validates the five services of the [Security Stack](#security-stack). It renders the compose override (without Unbound while the checked move is blocked or rolled back, its rollback failed, or the Unbound is the owner's own, or while an old or foreign resolver runs that no compose file declares, so a later `docker compose up` cannot replace a running resolver with one nobody verified), installs the six configuration files, builds ntopng, loads Suricata's rules, validates Unbound's configuration without a shell (the image's own `unbound-checkconf`, and recreates Unbound when an edited file passes), runs the checked Unbound swap, connects Prometheus to Alertmanager, updates the stack service by service (starting ntopng, a held Prometheus and any service with a `build:` section under `--pull never`) and the Fing agent image, and refreshes Pi-hole's gravity. It holds the **playbook guard** (`ds_playbook_guard`, see [The playbook guard](#the-playbook-guard)) and the record of the image the Unbound move replaced (`unbound/replaced-image`), which keeps that image out of the cleanup. At the end of an install it prints what is left for you to do, such as switching Pi-hole to Unbound. A failed image pull never stops the other services from starting. Every function can be run any number of times. `setup.sh` and `update.sh` stop with a message if the file is missing; run `./push_to_pi.sh` from your computer.

### lib/system_hardening.sh

The operating-system side of [System Hardening](#system-hardening): the persistent journal, SSH X11 forwarding off, the UFW reset with its rule preservation, pending file and failure handling (`ds_ufw_reconfigure`) and the stale-rule removal, Suricata's cron jobs, ModemManager and the diagnostic tools, the Docker log defaults in `daemon.json`, and the guarded console-autologin offer. Each function is idempotent, makes a backup before it changes a file and undoes a change that its validator rejects (`sshd -t`, JSON parsing). `ds_sys_apply_update` is the subset `update.sh` applies; it never changes how anyone logs in. The three `sed` edits of `sshd_config` are not in this library: they are in `harden_pi_security` in `setup.sh`.

---

## Common System Requirements

### Base system

- **Operating system and hardware**: Debian 13 (trixie), aarch64, on a Raspberry Pi 5 (the target; the live Pi has 16 GB of RAM and a 1 TB NVMe). The Pi 5 tuning is applied only when `/proc/cpuinfo` says Raspberry Pi 5; other boards and other OS releases are untested (see [What Has Been Tested](../../README.md#what-has-been-tested)).
- **Memory and storage**: `setup.sh`'s verification step only warns when less than 1 GB is free on `/`. Plan for the container images, Suricata and ntopng data, and Prometheus history.
- **Network**: Suricata and ntopng watch one interface. `setup.sh` picks the one that carries the default route (`eth0` if it cannot tell) and stores it as `DS_CAPTURE_IFACE` in `~/internet-monitoring/.env`; change it there if your traffic uses another one.

### Tools

`setup.sh` installs the ones it needs: `git`, `curl`, `wget`, `dnsutils`, `python3-pip`, `net-tools`, `vim`, `unzip`, `htop` (and `iotop` on a Pi 5), Rich, Docker with the Compose plugin, and Ansible in a virtual environment. It and `update.sh` also install the diagnostic tools the audit's hardware checks need, `nvme-cli`, `smartmontools`, `raspi-utils` and `rpi-eeprom` (from the normal repositories; a package that is not available is reported and its check degrades to a note). `cron` is needed for the Suricata jobs.

```text
bash, coreutils, grep, sed, awk, find
curl, wget, git, sudo, jq (install it yourself, see below)
docker with the compose plugin
systemctl, journalctl, ufw
```

Optional: `dig`, `ss`, `ip`, `openssl`, `python3` with `rich`, `tailscale`, `vcgencmd`, `nvme`, `smartctl` and `rpi-eeprom-update`. `pi-audit.sh` skips the checks that need a tool it does not find.

**`jq` is required by the Pi scripts.** `lib/config_loader.sh` requires it to read `lib/config.json`; without it `setup.sh`, `update.sh`, `status.sh` (except `--help`) and `remove.sh` print the reason and stop with exit code `1` before doing any work, and none of them installs it: run `sudo apt update && sudo apt install -y jq` once. `pi-audit.sh` does not use it. On your computer the host-side loader is different: see [../host/README.md](../host/README.md).

### Network requirements

- **Internet access** for package repositories, Docker, GitHub, container registries and `packages.ntop.org`, and for the Emerging Threats rules.
- **Working DNS** for those downloads.
- **SSH** from your computer, for `push_to_pi.sh` and `connect_to_pi.sh`.

| Port | What | Notes |
|------|------|-------|
| 22/tcp | SSH | Allowed by UFW |
| 53, 80, 443 | Pi-hole DNS and web interface (HTTP and HTTPS) | Published on every interface by Pi-hole's compose file, reachable from the LAN and the tailnet by design. `setup.sh` adds UFW rules for 53 and 80, none for 443 |
| 3030 | Grafana | Published on every interface, reachable from the LAN and the tailnet by design. `setup.sh` adds a UFW rule when monitoring is enabled |
| 9090 | Prometheus | Published by the monitoring stack, no login, reachable from the LAN and the tailnet by design (`status.sh` probes it). Authentication was considered and declined, and no `DOCKER-USER` ruleset is added: the Pi is behind NAT with no global IPv6 |
| 9100, 9617 | Node exporter, Pi-hole exporter | `127.0.0.1` only (Prometheus scrapes them over the Docker network) |
| 9115, 9798 | Blackbox (`ping`) and speedtest exporters | Not published: `expose:` only, Prometheus reaches them on the Docker network |
| 8085 | ntfy | The Pi's tailnet address only (`NTFY_BIND_ADDRESS`), no login |
| 8443 | Death Star Bridge | HTTPS only, behind a passkey login (localhost exempt); the firewall rule is yours; `setup.sh` keeps an existing one as it is and never creates it |
| 3000, 9093 | ntopng, Alertmanager | `127.0.0.1` only. No firewall rule for 3000 is created, and `update.sh` removes a stale one that opens only 3000 (a list or a range that opens it is reported as a problem) |
| 5335 | Unbound | Not published: reachable only by containers on the `internet-monitoring-back-tier` network (Pi-hole) |
| 8080 | Bridge plain HTTP | Open to the LAN for `/cast-announce.mp3` only (the UI and the APIs answer 403 to anything but localhost); the firewall rule is yours; `setup.sh` keeps an existing one as it is and never creates it; `pi-audit.sh` fails if the UI answers on the LAN address or the announcement does not |
| 9050 | Tor SOCKS proxy | Not managed here. Listens on localhost and the tailnet only. Its tailnet-scoped firewall rule is kept, not created, when `setup.sh` resets UFW |
| 11434 | Ollama (optional, set up by hand) | `127.0.0.1` only; no firewall rule; `pi-audit.sh` fails if it listens anywhere else |
| 44444 tcp/udp | Fing agent | Not managed here. Its firewall rules are kept, not created, when `setup.sh` resets UFW |
| 49090 | Fing agent local API | Read-only; checked on `127.0.0.1` |
| 9924, 9451 | Shelly and Starlink exporters (optional) | Created by the internet-pi playbook, not by this repo; internet-pi's templates publish `9924:80` and `9451:9451` on every interface. Not pinned or checked here (see [Containers outside the list](#containers-outside-the-list)). From the templates: not checked on a Pi that has them enabled |

Docker opens a published port through its own firewall rules, ahead of the chains UFW uses, so UFW does not filter the Docker-published rows above (Docker's documentation, "Docker and ufw", explains why). The UFW rules matter for SSH and for host processes such as the Bridge and Tor. This repo adds no firewall rule in front of the published ports, and does not claim UFW closes them.

---

## Important Notes

### Script execution order

1. **On your computer**: `./push_to_pi.sh` puts the scripts on the Pi, and `./connect_to_pi.sh` opens a session there (see [../host/README.md](../host/README.md)).
2. **On the Pi**: `./setup.sh` for the first installation. After a reboot, run it again; it resumes.
3. **Afterwards**: `./status.sh` to check, `./update.sh` to update. `./push_to_pi.sh --check-drift` on your computer tells you whether the scripts on the Pi still match the repo.
4. **Last**: `./remove.sh` to take the setup down.

### Data and configuration persistence

- **Pi-hole** settings live in `~/pi-hole`; `update.sh` pulls the new image and keeps them. Its database and gravity, Suricata's state, ntopng's data, Alertmanager's and ntfy's data and the Grafana and Prometheus history live in bind mounts and named volumes that `setup.sh` and `update.sh` never delete, rename or prune (a rewritten compose file keeps every volume name, `ntfy_data` included); only `remove.sh`, when you ask it to, deletes them.
- **Security stack files** (`unbound/custom.conf.d/deathstar.conf`, `alertmanager.yml`, `ntfy/server.yml`, the ntopng build files and `suricata/rotate-suricata-logs.sh`) are only created when missing, so `setup.sh` and `update.sh` leave your edits alone, with the narrow exceptions listed under [Safe to Re-run](#safe-to-re-run): the old `ROLLBACK.txt`, hand-defined services in a known-old shape, a Suricata rotation script without `stats.log` and an unedited earlier shipped one. `remove.sh` deletes them together with the monitoring stack.
- **Backups the scripts make**: a compose file is copied to `<file>.bak.<timestamp>` before it is rewritten (and the old `unbound/unbound.conf` stays in place after the Unbound swap); files under `/etc` that are changed get a timestamped copy next to the original (`.bak.<timestamp>`, or `sshd_config.backup.<timestamp>` for the three SSH edits), apart from the two files named under Security considerations below (and `/etc/hosts` and `/etc/sysctl.d/99-tailscale.conf`, written without a copy); the Pi 5 tuning copies `cmdline.txt` and `config.txt` to `<file>.backup.<timestamp>` on the boot partition, and `remove.sh` lists the copies a restore used up in `<file>.restored-backups` next to them (see [The Removal Plan](#the-removal-plan)); the UFW rules and the crontab are saved in `~/.deathstar-backups/`, where a firewall rule that ufw refused to take back is kept as well (`ufw-pending.txt`, which the next `setup.sh` reads). On an encrypted root, copies of the boot partition's files (kernel, initramfs, device trees, `config.txt`, `cmdline.txt`, `autoboot.txt`) are kept in `/var/backups/deathstar-initramfs/` (root only, the newest three).
- **Passwords**: Pi-hole's admin password is in `~/pi-hole/.env`, the Shelly password in `~/shelly-plug-prometheus/.env`. Once Grafana has started, only a hash of its password remains, in Grafana's own database. `~/.deathstar_config` never holds a password.
- **State**: `~/.deathstar_setup_state` and `~/.deathstar_config`.

### Security considerations

- `setup.sh`, `update.sh`, `status.sh` and `remove.sh` refuse to run as root and use `sudo` for the steps that need it. `pi-audit.sh` accepts root: as root it reads everything directly, as any other user it asks `sudo -n` for what needs root and prints a note for each check it could not do. It changes nothing on the Pi.
- `setup.sh` turns on UFW (incoming traffic denied; SSH, Pi-hole, Grafana and Tailscale allowed; the rules for the Bridge (8443, 8080), Tor (9050) and the Fing agent (44444) kept as they were, never created; no rule for port 3000), enables unattended security upgrades and `fail2ban`, turns off SSH root login and X11 forwarding, turns on public-key login and rewrites `AuthorizedKeysFile` to `.ssh/authorized_keys` (password login stays whatever you set, so it keeps working unless you switched passwords off yourself and keep your keys somewhere else), and applies sysctl hardening. It also makes the journal persistent. Two files are written without a backup, and replace one of the same name: `/etc/fail2ban/jail.local` and `/etc/sysctl.d/99-custom-hardening.conf`. See [System Hardening](#system-hardening).
- **Console autologin** is offered for removal only by `setup.sh`, and only after your account has a usable password and SSH key login works; `update.sh` never changes how anyone logs in, and `pi-audit.sh` fails if autologin is present. See [Console autologin](#console-autologin).
- **Disk encryption is set up by hand.** No script creates, re-keys, resizes or removes a LUKS container, changes a passphrase or edits the initramfs hooks; see [Encrypted Root and Remote Unlock](../../README.md#encrypted-root-and-remote-unlock).
- **Passwordless sudo is never scripted.** No script in this repo creates or edits a sudoers rule or asks for a password to be piped anywhere: see [Passwordless sudo](#passwordless-sudo).
- **Raspberry Pi Connect is opt-in.** A fresh install does not install or enable it; `pi-audit.sh` reports its state so a forgotten, enabled daemon cannot hide.
- No script stores the Fing API key or the Bridge's CA key. `pi-audit.sh` sends the Fing key to the local API on stdin, only to count devices, and checks the mode of the CA key without reading it; neither is ever printed. It never reads the Bridge's backdoor token, credential or session files either. The Bridge source in `bridge/` reads its keys and passwords from files on the Pi and holds none of them; its LAN addresses, Cast device UUID and the gatekeeper API's URL and token are in the untracked [`local_config.json`](#local-configuration-local_configjson). The gatekeeper API reads its token from a file that is never committed. The [unlock page](#the-unlock-page) holds the passphrase only in memory, and its certificate, keys, pinned host key and addresses stay on the appliance. The only secret a script prints is a password it generated for you when you left a password prompt blank. It is shown once, at that prompt (Pi-hole's is also saved in `~/pi-hole/.env`; to set a new Grafana password use `docker exec -it internet-monitoring-grafana-1 grafana cli admin reset-admin-password 'NewPassword'`).
- Prometheus, Grafana and Pi-hole are reachable from the LAN and the tailnet on purpose, and Prometheus has no login (authentication was considered and declined). The other exporters are not reachable from the network: `nodeexp` and `pihole-exporter` bind `127.0.0.1`, and `ping` and `speedtest` publish nothing. ntfy is bound to the Pi's tailnet address only. The Bridge's UI is HTTPS only, behind a passkey login (localhost exempt), and its plain HTTP port serves the LAN only the Cast announcement. Keep these ports on a network you trust.
- Everything the scripts log is in the files under `lib/` (see [lib/log_handler.sh](#liblog_handlersh)).
