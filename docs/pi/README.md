# Raspberry Pi Environment Scripts Documentation

This directory documents the scripts that run on your **Raspberry Pi**. Together they install, check, update and remove Pi-hole, the internet-monitoring stack (Grafana, Prometheus and exporters) and the local security stack (Unbound, Suricata, ntopng, Alertmanager and ntfy).

**Target:** Debian 13 (trixie), aarch64, Raspberry Pi 5. The scripts detect a Raspberry Pi 5 and apply its tuning; other boards and releases are untested and simply skip the Pi 5 steps.

The scripts that run on your computer (`push_to_pi.sh`, `connect_to_pi.sh`, `integrity-check.sh`, `drift_check.sh`) are documented in [../host/README.md](../host/README.md). They put these scripts on the Pi under `~/Repo/deathstar-pi-hole-setup/`, which is where every command below is run from.

---

## Script Overview

| Script | Purpose | Changes the Pi? | Resumable |
|--------|---------|-----------------|-----------|
| [`setup.sh`](#setupsh) | Install Pi-hole, monitoring, the security stack and system hardening | Yes | Yes |
| [`status.sh`](#statussh) | Health check of the whole setup, including the security stack | No | n/a |
| [`pi-audit.sh`](#pi-auditsh) | Read-only audit that `status.sh` uses for the security stack | No | n/a |
| [`update.sh`](#updatesh) | Update the OS, Pi-hole, the monitoring and security stack and the Fing agent image | Yes | No |
| [`remove.sh`](#removesh) | Remove the setup from a two-step removal plan | Yes | No |

Other parts of this page: [Security Stack](#security-stack) (what the five security services are and how they are installed), [Library Scripts](#library-scripts), [Common System Requirements](#common-system-requirements) and [Important Notes](#important-notes).

`setup.sh`, `update.sh`, `status.sh` and `remove.sh` refuse to run as root: run them as your normal user, and they use `sudo` where needed. `pi-audit.sh` only reads, so it runs as any user.

---

## setup.sh

### Purpose

Resumable installer. It turns a fresh Raspberry Pi into the full Death Star setup: Docker, Ansible, Pi-hole, Grafana and Prometheus, the optional Shelly, AirGradient and Starlink exporters, the five security services (Unbound, Suricata, ntopng, Alertmanager, ntfy), PADD, system hardening and, if you want it, Tailscale.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./setup.sh              # run the installation, or resume it from the last completed state
./setup.sh --status     # show the saved state, whether a configuration exists and where the logs are
./setup.sh --debug      # run with debug logging and verbose output
./setup.sh --reset      # delete the saved state and configuration, then start over next run
./setup.sh --help
```

There is only one option per run. An unknown argument is reported and ignored.

Environment variables:

| Variable | Effect |
|----------|--------|
| `DEBUG=true` | Same as `--debug` |
| `VERBOSE=true` | More output |
| `DRY_RUN=1` | Skips some of the steps that change the system (Ansible verification, RPi Connect console, stack hardening, the security stack, Tailscale and the Pi hardening). Packages and Docker are still installed, so this is **not** a full dry run |

### What It Does Exactly

Every step is tied to a state (see [Resumable Installation](#resumable-installation)).

#### Phase 1: System preparation

1. **System update** (`SYSTEM_UPDATE`): `apt update` and `apt upgrade -y`.
2. **Core packages** (`CORE_PACKAGES`): `git`, `curl`, `wget`, `dnsutils`, `python3-pip`, `net-tools`, `vim`, `unzip`, `htop`, plus `iotop` on a Pi 5.
3. **Fastfetch** (`FASTFETCH_INSTALL`).

#### Phase 2: Docker and Ansible

1. **Docker** (`DOCKER_INSTALL`, `DOCKER_VERIFY`): installed with Docker's convenience script from get.docker.com. Your user is added to the `docker` group. A failed verification is only a warning.
2. **Ansible** (`ANSIBLE_INSTALL`, `ANSIBLE_VERIFY`): installed into the virtual environment `~/.local/venv-ansible`, so it does not clash with the system Python.

#### Phase 3: Pi 5 tuning, console and hostname

1. **Pi 5 optimisations** (`PI5_OPTIMIZATIONS`): memory cgroups, 16 MB GPU memory and the console boot target. The boot files are backed up with a timestamp first.
2. **RPi Connect** (`RPI_CONNECT_CONSOLE`): replaces the desktop `rpi-connect` package with `rpi-connect-lite` for console-only remote access. What was installed before is recorded so `remove.sh` can restore it.
3. **Hostname** (`HOSTNAME_CHANGE`): changes the hostname to the configured one (`deathstar-core`, from `lib/config.json`) and updates `/etc/hosts`.
4. **Reboot** (`REBOOT_REQUIRED`): if the Docker group, the Pi 5 memory cgroups or the new hostname need a reboot to take effect, the script shows a reboot notice and reboots the Pi after 10 seconds. Run `./setup.sh` again afterwards; it resumes where it stopped.

#### Phase 4: internet-pi and your choices

1. **internet-pi** (`INTERNET_PI_CLONE`, `ANSIBLE_COLLECTIONS`): clones `geerlingguy/internet-pi` to `~/Repo/internet-pi` and installs the Ansible collections it needs.
2. **Your choices** (`CONFIG_GENERATION`). The questions, in order:
   - `Enable Pi-hole ad blocking? (Y/n)`, then the Pi-hole admin password. Leave it blank to get a random one: it is shown once, at that prompt, and saved in `~/pi-hole/.env` (mode 600).
   - A note that monitoring also installs the security services, then `Enable internet speed monitoring? (Y/n)` and the Grafana admin password (blank = random, shown once at the prompt).
   - Shelly plug (y/N), with its host name, HTTP user and password.
   - AirGradient (y/N) and Starlink (y/N).
   - A summary and `Is this configuration correct? (Y/n)`.

   The answers (without any password) are written to `~/.deathstar_config` (mode 600). If that file already exists it is loaded and nothing is asked again.

#### Phase 5: Deployment

1. **Playbook** (`ANSIBLE_PLAYBOOK`): runs `ansible-playbook -i inventory main.yml` in `~/Repo/internet-pi`. internet-pi owns `~/internet-monitoring/docker-compose.yml` and `~/pi-hole/docker-compose.yml`. The security stack's compose override is set aside while the playbook runs and put back afterwards.
2. **Containers** (`CONTAINER_DEPLOYMENT`): makes sure the stacks are up.
3. **Stack hardening** (`STACK_HARDENING`): moves passwords out of compose files into `.env` files (mode 600), removes Grafana's first-start password, puts Pi-hole's listening mode on "all", binds the Pi-hole exporter to localhost and stops the playbook from rewriting Pi-hole's compose file. A failure here stops the setup.

#### Phase 6: Security stack (`SECURITY_STACK`)

Installs and starts Unbound, Suricata, ntopng, Alertmanager and ntfy next to Prometheus and Grafana. This is the only step that is **not** skipped when its state is complete: it runs on every `./setup.sh`, finds out what is missing and adds only that, so a re-run (or a reset state file) never removes or recreates a running security service. It is skipped when monitoring is disabled. Problems here are warnings; the setup carries on and tells you to run `./setup.sh` or `./update.sh` again. Details: [Security Stack](#security-stack).

#### Phase 7: Finishing

1. **PADD** (`PADD_INSTALL`): installs the Pi-hole dashboard in the Pi-hole container and adds the `padd` and `padd-simple` aliases to `~/.bashrc`.
2. **Verification** (`VERIFICATION`): checks Docker access, the Pi-hole container and web interface, Grafana, Prometheus, each security container (a missing one is a warning), free disk space (warns under 1 GB) and the Rich library. The state is recorded only if nothing failed.
3. **System hardening** (`HARDENING`): unattended security upgrades, `fail2ban`, SSH and sysctl hardening, disabling unused services and a UFW reset (deny incoming, allow outgoing) with rules for SSH (22/tcp), the Pi-hole web interface and DNS (80/tcp, 53), Grafana's port (when monitoring is on) and Tailscale (`tailscale0` and `41641/udp`, when installed). The Pi's existing UFW rules for the Death Star Bridge's two ports (8443 for its HTTPS UI, 8080 for the Cast announcement the speakers fetch over plain HTTP) are read before the reset and put back after it exactly as they were, so the Bridge and the announcements stay reachable. Rules are only kept, never created: a Pi with no rule for a port gets none.
4. **Tailscale** (`TAILSCALE_SETUP`): optional (`Set up Tailscale on this Pi? (y/N)`). It asks about Tailscale SSH, advertising your home subnet and acting as an exit node, and runs `tailscale up --accept-dns=false` because this Pi is the DNS server.
5. **Cleanup** (`CLEANUP`): removes `get-docker.sh`, runs `apt autoremove` and `apt autoclean` and rotates the setup log if it is over 10 MB.
6. **Summary** (`COMPLETE`): prints the URLs, the security services and what is left for you to do, then offers a reboot (Y/n). The Pi-hole password is **not** printed; the summary shows the command that reads it from `~/pi-hole/.env`.

### System Requirements

- Debian 13 (trixie) on a Raspberry Pi 5 (the target), aarch64
- A normal user with `sudo` (the script refuses root)
- Internet access: package repositories, Docker, GitHub (internet-pi), container registries, and `packages.ntop.org` for the ntopng packages
- Free disk space for the container images and the ntopng build (the verification warns when less than 1 GB is free)

### Resumable Installation

The state file `~/.deathstar_setup_state` holds the name of the last completed state. The states are, in order:

| # | State | # | State |
|---|-------|---|-------|
| 1 | `SYSTEM_UPDATE` | 13 | `ANSIBLE_COLLECTIONS` |
| 2 | `CORE_PACKAGES` | 14 | `CONFIG_GENERATION` |
| 3 | `FASTFETCH_INSTALL` | 15 | `ANSIBLE_PLAYBOOK` |
| 4 | `DOCKER_INSTALL` | 16 | `CONTAINER_DEPLOYMENT` |
| 5 | `DOCKER_VERIFY` | 17 | `STACK_HARDENING` |
| 6 | `ANSIBLE_INSTALL` | 18 | `SECURITY_STACK` |
| 7 | `ANSIBLE_VERIFY` | 19 | `PADD_INSTALL` |
| 8 | `PI5_OPTIMIZATIONS` | 20 | `VERIFICATION` |
| 9 | `RPI_CONNECT_CONSOLE` | 21 | `HARDENING` |
| 10 | `HOSTNAME_CHANGE` | 22 | `TAILSCALE_SETUP` |
| 11 | `REBOOT_REQUIRED` | 23 | `CLEANUP` |
| 12 | `INTERNET_PI_CLONE` | 24 | `COMPLETE` |

A step is skipped when its state is at or before the saved one. If an install stops (error, reboot, Ctrl+C), run `./setup.sh` again and it resumes.

**The state file is not what keeps the security services alive.** The `SECURITY_STACK` step converges on every run (see Phase 6), so deleting the state file, or `./setup.sh --reset`, cannot wipe them. A reset does run the questions and the Ansible playbook again; the security services come back from their own compose override.

### Files and Defaults

| What | Where |
|------|-------|
| State file | `~/.deathstar_setup_state` |
| Your choices (no passwords) | `~/.deathstar_config` (mode 600) |
| Pi-hole stack | `~/pi-hole/` (`docker-compose.yml`, `.env` with the admin password) |
| Monitoring stack | `~/internet-monitoring/` (the security services' files are here too) |
| Optional stacks | `~/shelly-plug-prometheus/`, `~/airgradient-prometheus/`, `~/starlink-exporter/` |
| internet-pi clone | `~/Repo/internet-pi` |
| Ansible virtual environment | `~/.local/venv-ansible` |
| Logs | `lib/deathstar-pi.log`, `lib/deathstar-pi-debug.log`, `lib/deathstar-pi-errors.log`, `lib/deathstar-pi-performance.log` |

Defaults come from `lib/config.json` (read by `lib/config_loader.sh`): hostname `deathstar-core` (the original name `raspberrypi` is used by `remove.sh`), domain `deathstar.core`, Pi-hole on port 80, Grafana on **3030** and Prometheus on 9090. Pi-hole logs are in `docker logs pihole`.

### Exit Codes

- `0`: success, `--help`, `--status`, `--reset` or you declined a prompt
- `1`: refused to run as root, a required library is missing (run `./push_to_pi.sh` again), or a step failed (stack hardening, verification, system hardening)
- other: the exit code of the command that failed

---

## status.sh

### Purpose

One run that checks the whole setup: installed tools, system configuration, containers, system health, network services, passwords and Tailscale, and the security stack. It ends with a verdict. It only reads: it changes nothing and applies no fixes. Where something is wrong it prints a `FIX:` line with the command for you to run.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./status.sh          # run every check
./status.sh --help
```

`--help` is the only option. Any other option prints the usage and exits with `1`. The script refuses to run as root.

### What It Checks

| Section | Checks |
|---------|--------|
| Installed tools | Git, Curl, Wget, DNS utilities, Python 3, pip3, Htop (and Iotop on a Pi 5) |
| System configuration | Hostname, memory cgroups and GPU memory (Pi 5), `docker` group membership, the PADD alias, Ansible configuration |
| Docker services | Pi-hole, Grafana, Prometheus and the exporters and monitors |
| System health | Hardware model, RAM, load, memory use, disk, CPU temperature, internet connection, DNS resolution |
| Network services | Ports 80, 3030 (Grafana) and 9090 (Prometheus); DNS through Pi-hole |
| Passwords, Pi-hole configuration and Tailscale | Passwords kept in `.env` files only, Pi-hole's DNS listening mode, the Pi-hole exporter's exposure, whether the internet-pi playbook would overwrite the Pi-hole stack; Tailscale connected, Tailscale DNS off on this DNS server, IP forwarding when routes are advertised, the UFW rule for `tailscale0` |
| Security services, Fing agent and Bridge | Unbound, Suricata, ntopng, Alertmanager, ntfy, the Fing agent and the Bridge, from [`pi-audit.sh`](#pi-auditsh) |
| Logs | Journal errors from the last hour; error lines in the Pi-hole, Grafana and Prometheus container logs |

It finishes with the access URLs and recommendations. The URLs are Pi-hole, Grafana (port 3030), Prometheus and, when they are listening, ntfy (on the address it is bound to, port 8085, with a warning if that is every interface because ntfy has no login), ntopng (`127.0.0.1:3000`, with the SSH tunnel command) and the Bridge (`https://<pi-ip>:8443`).

### Security Services in status.sh

`status.sh` does not repeat the security checks. It runs `pi-audit.sh --security --no-color` and shows that output in its own format (`PASS`, `WARN`, `FAIL`, `INFO` and `FIX` lines). It looks for `pi-audit.sh` next to `status.sh` first and then in the deployed scripts directory, and gives the script at most 3 minutes.

- If `pi-audit.sh` is missing, the section is a warning that tells you to run `./push_to_pi.sh` from your computer.
- If it does not finish in 3 minutes, or prints nothing, that is a warning too.
- Only the repo's copy is used. A separate `~/pi-audit.sh` that you may run from cron is never called by `status.sh`.

### Verdict and Exit Status

The last lines are one of:

- `Death Star Pi Status: FULLY OPERATIONAL`
- `Death Star Pi Status: OPERATIONAL WITH WARNINGS (N issues)`
- `Death Star Pi Status: CRITICAL ISSUES DETECTED (N critical, N total)`

If Docker or Ansible is missing it also says what to run to finish the installation.

| Exit code | Meaning |
|-----------|---------|
| `0` | The checks ran, whatever the verdict (read the verdict, not the exit code), or `--help` |
| `1` | Refused to run as root, or an unknown option |

---

## pi-audit.sh

### Purpose

A read-only audit of the Pi. `status.sh` uses it for the security stack, and you can run it on its own, for example from cron. **It changes nothing on the Pi:** no restarts, no configuration, firewall or file changes, and it writes no files.

### Usage

```bash
cd ~/Repo/deathstar-pi-hole-setup
./pi-audit.sh              # all checks
./pi-audit.sh --security   # only the security services, the Fing agent and the Bridge
./pi-audit.sh --no-color   # plain text, for logs and cron
./pi-audit.sh --help
```

It needs `bash`, `curl` and Docker. It also uses `dig`, `ss`, `openssl`, `python3` and `sudo` (to read the UFW rules) when they are available, and skips the checks that need them when they are not.

### Output

```text
Death Star Pi audit (all checks) - <date and time>
== Unbound ==
[PASS] Unbound configuration is valid (unbound-checkconf)
[WARN] <what is wrong>
[FIX] <the command that resolves the line above>
Verdict: WARNINGS - passed: N, warnings: N, failed: N
```

Each check is one `[PASS]`, `[WARN]`, `[FAIL]` or `[INFO]` line, a `[FIX]` line gives the command that resolves the line above it, and sections start with `== Name ==`. `status.sh` reads this format.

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
| Unbound | `unbound-checkconf` accepts the configuration; `tcp-idle-timeout` (milliseconds; warns below one second; the applied value is `120000`); `incoming-num-tcp` (warns below the tuned `100`); names resolve and the answer is DNSSEC-validated (`ad` flag), asked **inside the Unbound container** with `drill -p 5335 @127.0.0.1` because Unbound publishes no host port; no published port (a note for loopback, a warning for any other address); warnings in the last hour; whether Pi-hole uses Unbound as its upstream |
| Suricata | Rules are loaded and no older than 7 days (older means the daily `suricata-update` is not running: see [Suricata upkeep](#suricata-upkeep)); `eve.json` is being written; alerts in the last 24 hours by severity (a high-severity alert is a warning) |
| ntopng | The UI answers on `127.0.0.1:3000`; warns if it listens on more than localhost |
| Alertmanager | Healthy on `127.0.0.1:9093`; active alerts; Prometheus sends its alerts to it |
| ntfy | Healthy, checked on the address Docker publishes it on (read from the container with `docker port`, not assumed to be loopback); a warning if it is published on all interfaces (it has no login) or on no address at all |
| Fing agent | Container state (a missing container is a failure when the API key file exists, because the agent was set up here and is gone, and only a note when there is no key file); the local API on port 49090 answers; the API key file is not readable by others; device and online counts when the key can be read |
| Death Star Bridge | Answers on HTTPS port 8443; exactly one Bridge process runs; certificate expiry (warns under 30 days, fails when expired); the plain HTTP port 8080 answers locally and, from the Pi's own LAN address, returns 403 for the UI (`/`) and 200 or 404 for `/cast-announce.mp3` (404 only means no announcement is staged; anything else fails); an unauthenticated HTTPS request for `/`, sent with `Host: bridge.empire` to the Pi's tailnet address (its LAN address when it has none), must be redirected (302) to the passkey login, or it fails; `/auth/status` must report a passkey enrolled and enrollment closed (a warning otherwise); the CA key file has mode 600; UFW has an allow rule for port 8443 (a LAN-scoped allow for port 8080 is expected and is not flagged) |

**Rest of the Pi** (only in a full audit):

| Section | Checks |
|---------|--------|
| Pi vitals | CPU temperature, throttling and under-voltage, root filesystem use, available memory, 5-minute load |
| Containers | None stopped, restarting or unhealthy; the Docker restart count of every container (a warning for any that Docker has restarted more than 5 times since it was last started: one restart is not worth a warning on every run) |
| Pi-hole | Answers DNS on `127.0.0.1:53`; blocking is enabled; the gravity database exists and is no older than 10 days (Pi-hole rebuilds it weekly, so 10 leaves room for a rebuild that is a few days late); the FTL log's "Connection prematurely closed" lines for today (a warning above 0, a failure above 3000) |
| Prometheus, Grafana and the node exporter | Prometheus is ready and all targets are up (a failure when any is down; the message counts failed targets and names their jobs, so three failed ping targets are reported as three); Grafana is healthy on port 3030; the node exporter answers on port 9100 |
| Tailscale | Connected; this Pi is offered as an exit node (a failure when it is not); no tailnet device is offline unexpectedly (every offline one is named, except the expected-offline devices described in the notes below, which are reported as expected) |
| OS updates | A reboot is pending; package updates are waiting |

If Docker is not accessible the security checks fail with that reason. If the `~/internet-monitoring` project does not exist, the security services are skipped with a note.

### Secrets

The Fing API key is read from its key file (`~/network-dashboard/fing_api_key`), handed to `curl` on standard input and never printed or put on a command line. The Bridge's CA key is never read; only its file mode is looked at. Nothing of the Bridge's login is read either (its backdoor token, credential and session files): the audit only asks `/auth/status` whether a passkey is enrolled and enrollment is closed.

### Notes

- A fresh install shows a warning for "Pi-hole does not use Unbound yet" until you switch Pi-hole over. That is deliberate: see [Switching Pi-hole to Unbound](#switching-pi-hole-to-unbound).
- **There are two copies of the audit.** This script (put on the Pi by `push_to_pi.sh`, run by `status.sh`) and the `~/pi-audit.sh` that a cron job on the live Pi runs are separate files with their own output formats. Nothing keeps them in step: `push_to_pi.sh` never touches `~/pi-audit.sh`, `status.sh` never calls it, and the repo does not hold it. A change to one does not reach the other.
- The limits of the repo copy are variables at the top of the script: `FTL_CLOSED_WARN=0` and `FTL_CLOSED_FAIL=3000` (the FTL lines per day), `RESTART_WARN=5` (Docker restarts of one container), `GRAVITY_MAX_DAYS=10` and `SURICATA_RULES_MAX_DAYS=7`. If your cron copy uses other limits, set these to match.
- **Devices that are switched off on purpose.** `TAILNET_EXPECTED_OFFLINE` at the top of the script is a comma-separated list of tailnet device names (the names `tailscale status` shows, in any case). A listed device that is offline is reported as expected, with a `[PASS]` line that names it, instead of a warning on every run. The shipped value is the live Pi's, `stormtrooper`, which Daniel switches off by choice. Any other offline device still warns. Edit that line to change the list. `DS_AUDIT_TAILNET_IGNORE=name,name ./pi-audit.sh` replaces it for one run, and an empty value (`DS_AUDIT_TAILNET_IGNORE=`) lists every offline device. Only the full audit checks Tailscale, and `status.sh` runs `pi-audit.sh --security`, so the list does not change what `status.sh` shows.
- **Severities.** Three checks are failures here, as they are critical (CRIT) in the cron copy on the live Pi: Prometheus targets that are down, an exit node that is not offered, and a missing `FingAgent` container on a Pi that has the Fing API key file. A Pi with neither the container nor the key file only gets a note for Fing, on purpose: the agent is optional, and a Pi that never had it has nothing to lose.
- The `DS_AUDIT_*` variables at the top of the script (ports, the Fing URL, the Bridge directory and key file) override its defaults. They exist for testing.

---

## update.sh

### Purpose

Interactive updater. It updates the operating system, the Docker images of Pi-hole and the optional exporters, the whole monitoring and security stack and the Fing agent image, refreshes Pi-hole's blocklists (gravity) and PADD, and reports at the end anything that needs your attention.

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

1. `sudo apt update` and `sudo apt full-upgrade -y`. A failure here is only a warning.
2. Fastfetch, the Ansible virtual environment, and the Tailscale connection with its UFW rules (`tailscale0` and `41641/udp`).
3. Docker. Without Docker only the updates that do not need it run (the internet-pi `git pull`, Ansible collections, firmware and kernel information, the EEPROM check). If Docker is installed but your user cannot use it, the script exits with `1`.
4. It detects which stacks are installed (Pi-hole, internet monitoring, Shelly, Starlink, AirGradient) and exits with `1` if there are none.

### Option 1: Docker Compose

1. **Pi 5 optimisations** are verified, and the stack hardening is re-applied without restarting anything.
2. **Pi-hole**: the image is pulled and Pi-hole is brought up with it, then the script waits for DNS to answer and refreshes gravity (`pihole -g`). If DNS does not answer in time you get an error and gravity is skipped.
3. **Monitoring stack** (Prometheus, Grafana, the exporters and the five security services): see below.
4. **Shelly, Starlink and AirGradient** stacks, if installed: `docker compose pull`, then `up -d --no-deps`.
5. **Docker cleanup**: `docker image prune --all -f` removes images that no container uses and then shows disk usage. The locally built ntopng image stays because its container uses it. If you ever remove it, `update.sh` rebuilds it (it cannot be pulled back: there is no registry image).
6. **Fing agent**: if a container named `FingAgent` exists, its image `fing/fing-agent:latest` is pulled. The running container is never touched. If it runs an older image than the one just pulled, the "needs your attention" list says to recreate it yourself, because its settings (including the API key) are not something this script knows or prints. This step runs **after** the cleanup on purpose: no container uses the newly pulled image until you recreate the agent, so a cleanup after the pull would delete the update again.
7. **PADD** is refreshed.

### Option 2: Ansible playbook

A complete refresh: `git pull` in `~/Repo/internet-pi`, an upgrade of the Ansible collections, the Pi-hole stack's compose file protected from the playbook, the playbook itself, then the stack hardening re-applied and the security stack's compose override put back. A playbook failure exits with `1`. Gravity, the monitoring stack and the Fing agent image are updated afterwards as in option 1 (this method runs no Docker cleanup).

### How the monitoring stack is updated

The monitoring stack update is built so that one failing service never skips the others:

1. Missing configuration files of the security services are installed (existing ones are never overwritten) and the compose override is made sure of.
2. **ntopng is built locally, never pulled.** The pinned `.deb` packages are fetched and the image is built with `docker compose build --pull ntopng` (`--pull` refreshes the Debian base image). If the packages cannot be fetched, the rebuild is skipped, the problem is recorded, and the ntopng that is running keeps running. See [ntopng is built locally](#ntopng-is-built-locally).
3. **Every other service is pulled on its own**, one at a time. A failed pull is recorded and that service keeps its current image.
4. **Unbound is validated before it is started or recreated.** `unbound-checkconf` checks `unbound/unbound.conf`, in a throwaway container of the Unbound image (or with the host's `unbound-checkconf`). If the configuration is invalid, Unbound is **not** restarted and the problem is reported. If it is valid and was edited after the running container started, Unbound is **recreated** to apply it, because Compose alone would leave the old configuration running when the image is unchanged. An update that changed nothing never recreates Unbound.
5. The stack is started with `docker compose up -d --no-build`. If that fails, the services are started one by one so one broken service does not block the rest.
6. If Unbound was recreated and Pi-hole uses it as its upstream, the "needs your attention" list says to run `docker restart pihole` if DNS stops answering.
7. Prometheus is connected to Alertmanager if it is not already.

### Result

After a 10 second wait the script checks Pi-hole, Grafana, Prometheus and the five security containers. It ends with either:

- `Death Star Pi Update Complete!`, or
- `Death Star Pi update finished, but N item(s) need your attention:` followed by a list of what went wrong (a failed pull, ntopng not rebuilt, an invalid Unbound configuration, an older Fing container, and so on).

Then it prints the access URLs. On a Pi 5 where the optimisations were applied it offers a reboot.

### Exit Codes

- `0`: finished (with or without items that need attention), cancelled, or you did not accept the disclaimer
- `1`: run as root, Docker not usable, no installed services found, a playbook failure, or `lib/security_stack.sh` missing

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

There are no command-line options. Every item in the plan starts as `"enabled": false`.

On the second run the script lists what is going to be removed and asks you to type exactly `EXECUTE REMOVAL PLAN`. Anything else cancels and nothing is removed. If no item is enabled it says so and exits. When the removal is done it deletes the plan, so the next run writes a fresh one. The script reads the plan with `jq` and installs it if it is missing. If the plan is not valid JSON the script exits with `1`; delete the file to get a new one. The script will not remove anything as root.

`REMOVE_ALL=false` near the top of `remove.sh` is a safety switch. Set to `true`, the second run enables **every** item of the plan, including Docker's complete removal, and skips all confirmations. Leave it `false` unless that is exactly what you want.

### The Removal Plan

`~/deathstar_removal_config.json` holds a short description, instructions and a `removal_tree`. Set `enabled` to `true` on a whole category to include everything it covers, or on single items. What the script acts on:

| Category | Item | What removing it does |
|----------|------|-----------------------|
| `services` | `pi_hole` | Stops Pi-hole, removes its containers and volumes, deletes `~/pi-hole`. DNS filtering stops, so update your router's DNS first |
| `services` | `internet_monitoring` | Stops and removes the **whole monitoring stack: Grafana, Prometheus, the exporters and the five security services (Unbound, Suricata, ntopng, Alertmanager and ntfy)**, with their volumes, then deletes `~/internet-monitoring` |
| `services` | `shelly_monitoring`, `starlink_monitoring`, `airgradient_monitoring` | The same for each optional stack |
| `infrastructure` | `internet_pi_repo` | Deletes `~/Repo/internet-pi` |
| `infrastructure` | `docker`: `cleanup_resources` | Cleans up unused Docker resources. The Fing agent stays (see below) |
| `infrastructure` | `docker`: `remove_completely` | **Danger:** removes Docker itself, and with it every container including the Fing agent. Enabling the whole `infrastructure` category does **not** include this item |
| `infrastructure` | `ansible` | Removes the Ansible virtual environment, collections and configuration, and the Ansible packages installed from the system |
| `system_modifications` | `hostname` | Restores the original hostname (default `raspberrypi`) |
| `system_modifications` | `rpi_connect` | Restores `rpi-connect` and removes `rpi-connect-lite` |
| `system_modifications` | `pi5_optimizations` | Reverts the boot configuration, GPU memory and boot target changes (Pi 5 only) |
| `system_modifications` | `padd` | Removes PADD from the Pi-hole container and its aliases from `~/.bashrc` |
| `system_modifications` | `docker_group` | Removes your user from the `docker` group (log in again afterwards) |
| `system_packages` | (category) | Removes `vim`, `htop`, `iotop`, `unzip`, `net-tools` and `dnsutils`; `git`, `curl`, `wget` and `python3-pip` are kept |
| `cleanup_files` | (category) | Removes the state files (`~/.deathstar_setup_state`, `~/.deathstar_config`), temporary files, leftover Compose files and the `~/Repo` directory if it is empty |
| `system_reboot` | (item) | Reboots 5 seconds after the removal, without asking |

For Docker, switch on one of the two child items; the `docker` entry itself does nothing. If the hostname or `docker` group item is enabled, the script offers a reboot at the end.

### The Security Stack Is Removed With the Monitoring Stack

The five security services run inside the monitoring stack, so removing `internet_monitoring` **removes all five**: their containers, volumes (Suricata logs, ntopng data, Alertmanager and ntfy data) and the files in `~/internet-monitoring`, including your edits to `unbound/unbound.conf`. Keep a copy first if you want it. The plan's instructions, its impact text and the confirmation screen all say so.

- The script checks afterwards that no container of the project is left, and reports `removed`, `incomplete` (with the `docker rm -f` command) or that it could not check because Docker is not reachable.
- If Pi-hole uses Unbound as its upstream, DNS stops working once Unbound is gone. The script warns about it and prints the command that points Pi-hole at public resolvers, `docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'`. It never changes Pi-hole's settings itself.
- The locally built ntopng image stays on disk until the Docker cleanup item runs.

### What Is Left in Place

`remove.sh` never removes:

- the **Death Star Bridge**: its files, its crontab entries and its firewall rule (the script has no firewall or crontab handling at all),
- the **Fing agent**: the `FingAgent` container, image and volumes, and
- **`pi-audit.sh`**.

The Docker cleanup is careful with the Fing agent. A running `FingAgent` is never touched by it. If it is stopped, the cleanup only removes unused images, volumes and build cache, so the stopped container, its image and its volumes survive. Only `remove_completely` takes it away, because it removes Docker.

---

## Security Stack

The security stack is five services that `setup.sh` installs, `update.sh` keeps current, `status.sh` checks and `remove.sh` removes together with the monitoring stack. They run in the same Docker Compose project as Prometheus and Grafana (`~/internet-monitoring`).

| Service | Container | Image | Reachable on | What it does |
|---------|-----------|-------|--------------|--------------|
| Unbound | `internet-monitoring-unbound-1` | `mvance/unbound-rpi:1.22.0` | Port 5335 on the Docker network `internet-monitoring-back-tier` only. **No host port** | Validating, recursive DNS resolver with DNSSEC; only Pi-hole talks to it |
| Suricata | `internet-monitoring-suricata-1` | `jasonish/suricata:8.0` | Host network, on the capture interface | Intrusion **detection**: raises alerts, blocks nothing |
| ntopng | `internet-monitoring-ntopng-1` | `ntopng-arm64:7.1`, built locally | `127.0.0.1:3000` (host network) | Traffic analysis |
| Alertmanager | `internet-monitoring-alertmanager-1` | `prom/alertmanager:latest` | `127.0.0.1:9093` | Routes Prometheus alerts to ntfy |
| ntfy | `internet-monitoring-ntfy-1` | `binwiederhier/ntfy:latest` | Port 8085 on the Pi's **tailnet address only** (`NTFY_BIND_ADDRESS`), no login | Push notifications, topic `deathstar-alerts` |

The template makes the same choices as the live Pi where they matter: Unbound publishes nothing, ntfy is bound to the tailnet address, Suricata keeps its state in the bind mounts `./suricata/etc`, `./suricata/lib` and `./suricata/log`, ntopng's Redis stays on port 6379 with its dump in `/var/lib/ntopng/dump.rdb`, and every container's log is capped at 3 files of 10 MB (Docker's `json-file` driver, `max-size: 10m`, `max-file: 3`) so a chatty container cannot fill the disk.

A complete install runs 10 containers in the `internet-monitoring` project (`prometheus`, `grafana`, `nodeexp`, `ping`, `speedtest` and the five above) and 2 in the Pi-hole project (`pihole`, `pihole-exporter`). The [Fing agent](#fing-agent-and-bridge) is a 13th container that is not part of either project. Check what Compose renders with `cd ~/internet-monitoring && docker compose config --quiet`.

### How the Services Are Added

internet-pi owns `~/internet-monitoring/docker-compose.yml` and rewrites it on every playbook run, so the security services are not put in that file. Instead:

- `setup.sh` and `update.sh` write the services the base file does not define to `~/internet-monitoring/docker-compose.override.yml`, which Compose merges automatically. The definitions come from `stack/internet-monitoring/docker-compose.security.yml`. The override starts with the line `# Generated by deathstar-pi-hole-setup (lib/security_stack.sh) - do not edit`.
- A file without that marker line is never modified. A service the base file already defines (as on a Pi where they were added by hand) is never touched, and when the base file defines all five, no override is written.
- While the Ansible playbook runs, the override is set aside as `docker-compose.override.yml.paused` and put back afterwards. If a run is interrupted, the next run restores it.
- Six files are copied from `stack/internet-monitoring/` to `~/internet-monitoring/`, **only when they are missing, and only for a service the override defines**. An existing file is never overwritten; one that differs from the repo's is listed once as "Kept your existing ...". A file for a service that the Pi's own `docker-compose.yml` defines is not installed at all. `ntfy/server.yml` is the example: this repo's template mounts it, but the ntfy that a Pi's own compose file defines (as on the live Pi) may not, and then the copy would sit there unused.

| File | Purpose |
|------|---------|
| `unbound/unbound.conf` | Unbound configuration |
| `unbound/ROLLBACK.txt` | How to back up, validate, roll back and verify the Unbound configuration |
| `alertmanager/alertmanager.yml` | Sends every alert to ntfy |
| `ntfy/server.yml` | ntfy settings (installed only where this repo's template defines ntfy) |
| `ntopng/Dockerfile` | Builds the local ntopng image |
| `ntopng/entrypoint.sh` | Starts ntopng's private Redis (port 6379, data in `/var/lib/ntopng/dump.rdb`), then ntopng |

Two settings live in `~/internet-monitoring/.env`, and `setup.sh` writes each one only when it is not set there already, so a value you changed is kept:

- `DS_CAPTURE_IFACE` is the interface that Suricata and ntopng watch. `setup.sh` sets it to the interface of the default route (`eth0` if none is found).
- `NTFY_BIND_ADDRESS` is the address ntfy is published on. `setup.sh` sets it to the Pi's Tailscale IPv4 address (`tailscale ip -4`), or to `127.0.0.1` with a warning when Tailscale has no address yet. See [Alerts](#alerts-prometheus-alertmanager-and-ntfy).

### Unbound

The shipped configuration is a validating, recursive resolver with DNSSEC hardening, rebind protection, QNAME minimisation, prefetching and serving expired entries while it refreshes. It answers only the private address ranges, and has logging and remote control switched off.

**Unbound publishes no port on the Pi**, as on the live Pi. It is reachable only by containers on the Docker network `internet-monitoring-back-tier`, which in practice means Pi-hole (`unbound#5335`). So `dig @127.0.0.1 -p 5335` on the Pi finds nothing; ask Unbound from inside its own container, as its healthcheck does. If you prefer a loopback port for `dig`, publish it yourself in your own override (`127.0.0.1:5335:5335/tcp` and `/udp`): `pi-audit.sh` accepts loopback with a note and warns about any other address.

The two values tuned on the live Pi are:

```text
tcp-idle-timeout: 120000    # MILLISECONDS = 2 minutes
incoming-num-tcp: 100
```

The unit is milliseconds. An earlier `tcp-idle-timeout: 300` meant 300 milliseconds and caused about 900 warnings a day, so never go back to it. Unbound 1.22 limits `tcp-idle-timeout` to 120000 ms (2 minutes). The live Pi's file says `300000`, which 1.22 clamps to the same `120000` (checked with `unbound-checkconf -o tcp-idle-timeout` on both files), so the two behave identically and the shipped file states the value that is applied.

**`root-hints` is not set.** The live Pi's file has `root-hints: "/opt/unbound/etc/unbound/root.hints"`, but the `mvance/unbound-rpi` image does not ship that file; the live Pi gets it from its whole-directory mount. This repo mounts only `unbound.conf`, so the line would stop Unbound from starting. Without it Unbound uses the root hints built into 1.22. To match the live file, save InterNIC's `named.root` as `unbound/root.hints`, mount it at that path and add the line.

**Validated before every restart.** `setup.sh` and `update.sh` run `unbound-checkconf` on `unbound/unbound.conf`, in a throwaway container of the Unbound image (the host's `unbound-checkconf` is the fallback), before Unbound is started or recreated. An invalid file means Unbound is not restarted and the problem is reported. `update.sh` also recreates Unbound when the file is valid and newer than the running container. `unbound/ROLLBACK.txt` has the manual steps:

```bash
cd ~/internet-monitoring
cp unbound/unbound.conf unbound/unbound.conf.bak-$(date +%Y%m%d)    # back up before changing it
# edit the file, validate it (the command is in ROLLBACK.txt), then recreate, not just restart:
docker compose up -d --force-recreate unbound
# Unbound publishes no port: ask it inside its own container (the first command is its healthcheck)
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 cloudflare.com        # answers
docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 dnssec-failed.org     # SERVFAIL: DNSSEC works
```

### Switching Pi-hole to Unbound

A fresh install runs Unbound but **does not change Pi-hole's upstream**. To switch Pi-hole over:

```bash
docker exec pihole pihole-FTL --config dns.upstreams '["unbound#5335"]'
```

Pi-hole reaches Unbound by name over the shared Docker network `internet-monitoring-back-tier`. Pi-hole's resolver looks that name up once, when it starts, so after Unbound's container is recreated (a new address) run `docker restart pihole`. `update.sh` tells you when that is needed. To go back to public resolvers:

```bash
docker exec pihole pihole-FTL --config dns.upstreams '["1.1.1.1","1.0.0.1"]'
```

This is deliberate. With a name-based upstream, a recreated Unbound would leave Pi-hole pointing at a dead address and DNS would stop for the whole network, and a script that rewires the DNS server of your network on its own is not something to do without being asked. Until you switch, `status.sh` and `pi-audit.sh` show a warning ("Pi-hole does not use Unbound yet"). On a Pi that already uses Unbound the same checks pass.

### ntopng Is Built Locally

ntopng is never pulled. `setup.sh` and `update.sh` build the image `ntopng-arm64:7.1` from `~/internet-monitoring/ntopng/Dockerfile` (based on `debian:trixie-slim`) and Compose runs it with `pull_policy: never`.

- The Dockerfile installs the ntop packages for **Debian 13 (trixie), arm64**. The scripts download them from `https://packages.ntop.org/apt/trixie_pi` at build time, with pinned versions: ntopng `7.1.261204-30306`, nDPI `6.1.0-6222` and ntopng-data `7.1.261204`. The URL and versions are the `DS_NTOP_APT_BASE`, `DS_NTOPNG_DEB_VERSION`, `DS_NDPI_DEB_VERSION` and `DS_NTOPNG_DATA_DEB_VERSION` variables in `lib/security_stack.sh`.
- A `.deb` that is already in `~/internet-monitoring/ntopng/` is used first, then one committed to `stack/internet-monitoring/ntopng/`; only then is a package downloaded.
- If the download fails, the build is skipped, the problem is reported, and everything else carries on. A running ntopng keeps running.
- Check from a computer with internet access that the pinned URLs resolve: `./integrity-check.sh --urls`. If ntop moves or removes a version, copy the packages from the Pi (`scp <user>@<pi>:internet-monitoring/ntopng/*.deb stack/internet-monitoring/ntopng/`), commit them and run `./push_to_pi.sh`.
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

Suricata captures on `DS_CAPTURE_IFACE` as an intrusion **detection** system: it writes alerts and blocks nothing. It keeps its state in bind mounts under `~/internet-monitoring/suricata/`, as on the live Pi: `etc` (its configuration, which the image fills in at the first start), `lib` (the rules) and `log` (`eve.json` and the other logs). `setup.sh` creates the three folders as your user.

When Suricata has no rules, `setup.sh` loads the Emerging Threats Open ruleset once with `suricata-update` (and restarts a Suricata that was already running). **Nothing in this repo updates the rules or rotates the logs after that, `update.sh` included.** The live Pi does both from cron, so on a fresh install they are your next step: see [Suricata upkeep](#suricata-upkeep). To refresh the rules once by hand:

```bash
cd ~/internet-monitoring
docker compose exec -T suricata suricata-update     # downloads the rules and reloads them in the running Suricata
```

If Suricata is not running yet, use `docker compose run --rm --no-deps suricata suricata-update` and then `docker compose restart suricata`.

### Suricata upkeep

The live Pi runs two cron jobs that this repo does **not** install. Without them a fresh install loads the rules once, lets them go stale, and lets `eve.json` grow without limit.

| Job | On the live Pi | On a fresh install |
|-----|----------------|--------------------|
| Rule updates | `suricata-update`, daily at 04:00 | A cron line (below) |
| `eve.json` rotation | Daily at 04:30, by `/home/r2-d2/netscan/suricata-log-rotate.sh` | A logrotate rule (below) |

`setup.sh` prints both steps in its closing summary when it finds no cron job or logrotate rule for them, and `pi-audit.sh` (so `status.sh` too) warns when the rules are more than 7 days old. Nothing installs them on its own.

**Rule updates.** `suricata-update` reloads the rules into the running Suricata by itself (the image's `update.yaml` runs `suricatasc -c reload-rules`), so no restart is needed. Add this line with `crontab -e`:

```cron
0 4 * * * cd ~/internet-monitoring && docker compose exec -T suricata suricata-update
```

**Log rotation.** The live rotation script is not in this repo, so its contents are not reproduced. This logrotate rule does the same job in the standard way: it rotates `eve.json` daily, keeps 7 compressed copies and truncates the file in place, so Suricata keeps writing to it without a restart. `su root root` matters: when your user's umask is 002 (the Debian default for a user with a private group) the folder `suricata/log` is created group-writable, and without `su` logrotate skips such a folder as insecure.

```bash
sudo tee /etc/logrotate.d/suricata-eve >/dev/null <<EOF
$HOME/internet-monitoring/suricata/log/eve.json {
    su root root
    daily
    rotate 7
    compress
    delaycompress
    copytruncate
    missingok
    notifempty
}
EOF
sudo logrotate -d /etc/logrotate.d/suricata-eve     # dry run: prints what it would do, changes nothing
```

On a minimal system, `sudo apt install cron logrotate` first. The rule's syntax was checked with `logrotate -d`, and a forced run was tried on a copy of `eve.json`, in the Suricata image's logrotate (3.18); Debian 13 ships a newer logrotate that reads the same directives. It has not been run on a Pi.

### Alerts: Prometheus, Alertmanager and ntfy

1. Prometheus evaluates internet-pi's alert rules and sends the alerts to Alertmanager. `setup.sh` and `update.sh` add the `alerting:` block and an `alertmanager` scrape job to `prometheus.yml` only if they are missing. The file is backed up first (`prometheus.yml.bak.<timestamp>`), checked with `promtool`, and restored if Prometheus would reject it.
2. Alertmanager sends every alert to ntfy's topic `deathstar-alerts` with `send_resolved: true`. Alerts are grouped by `alertname` (`group_by: ["alertname"]`, as on the live Pi): first notice after 30 seconds, then every 5 minutes for a changing group, and a repeat every 4 hours. Alertmanager reaches ntfy over the Docker network at `http://ntfy:80`.
3. ntfy keeps messages for 12 hours. Subscribe in the ntfy app or at `http://<tailnet address>:8085/deathstar-alerts`.

**ntfy has no login, so it is published on the Pi's tailnet address only**, as on the live Pi (which binds `100.115.237.31:8085`). Only devices on your tailnet can reach it, but anyone on your tailnet can read and publish to its topics, so do not put anything sensitive in it. The address is Pi-specific, so it is a variable:

- The template publishes `"${NTFY_BIND_ADDRESS:-100.115.237.31}:8085:80"`. The default is the live Pi's tailnet address and only matters if the variable is missing from `~/internet-monitoring/.env`.
- `setup.sh` writes `NTFY_BIND_ADDRESS` to that `.env` when it is not set: the Pi's Tailscale IPv4 address (`tailscale ip -4`), or `127.0.0.1` with a warning when Tailscale has no address yet. Loopback means ntfy fails closed: phones cannot subscribe until you set the address and run `cd ~/internet-monitoring && docker compose up -d ntfy`.
- Docker can only publish on an address the Pi has. If Tailscale is not up yet when Docker starts ntfy, ntfy stays down until you run the same `docker compose up -d ntfy`. `pi-audit.sh` reports ntfy as not running, and as published on all interfaces or nowhere if the binding is wrong. It reads the binding from the container (`docker port`), so it needs no address configured.

### Fing Agent and Bridge

The Fing agent and the Death Star Bridge exist on the live Pi but are **checked, not managed** by this repo.

- **Fing agent**: a container named `FingAgent` (image `fing/fing-agent:latest`) started by hand outside Compose. Its local API (read-only) is on port 49090. `update.sh` pulls the newest image and tells you when the container needs recreating, `status.sh` and `pi-audit.sh` check it, and `remove.sh` leaves it alone. If the container is missing, `pi-audit.sh` fails when its API key file exists (the agent was set up here and is gone) and only notes it when there is no key file (a Pi that never had the optional agent). Its API key is never stored in this repo, never printed and never put on a command line.
- **Bridge**: the web app in `~/network-dashboard`. Its UI is HTTPS only, on port 8443, behind a passkey login: an unauthenticated request is redirected (302) to `/login`, the APIs answer 401, and localhost is exempt, so the Pi's own scripts and the speaker announcements keep working. Plain HTTP on port 8080 is open to the LAN but serves it only the Cast announcement (`/cast-announce.mp3`) that the speakers fetch; the UI and the APIs answer 403 to anything but localhost. A private CA that never leaves the Pi signs its certificate. It is started from your crontab. `pi-audit.sh` checks it, `setup.sh` keeps the Pi's existing firewall rules for ports 8443 and 8080 exactly as they were when it resets UFW (it never creates one: the rules are yours to add), and `remove.sh` leaves it alone. Nothing here changes how it is exposed. The audit's requests to the Pi's own LAN and tailnet addresses never leave the Pi, so they show what the Bridge answers to a client that is not localhost, not whether UFW lets the speakers through.

### Safe to Re-run

- `./setup.sh` can be run again at any time, with or without its state file. Running security services are not recreated (`up -d --no-recreate`), the six files above are never overwritten, and a service that the base Compose file already defines is left alone.
- `./update.sh` pulls and rebuilds, validates the Unbound configuration before it restarts Unbound, recreates Unbound when you edited `unbound.conf` and the edit passes validation (an invalid edit leaves the running Unbound alone), and carries on when one service fails.
- Neither script changes Pi-hole's upstream, the Bridge or the Fing agent's container, and neither installs the [Suricata cron jobs](#suricata-upkeep).

---

## Library Scripts

The files in `lib/` are sourced by the scripts above; you do not run them yourself. `push_to_pi.sh` deploys them with the scripts.

| File | Used by | What it does |
|------|---------|--------------|
| [`lib/config_loader.sh`](#libconfig_loadersh) | all scripts | Loads `lib/config.json` into `DS_*` variables |
| [`lib/log_handler.sh`](#liblog_handlersh) | all scripts | Logging |
| [`lib/rich_helper.py`](#librich_helperpy) and [`lib/rich_installer.sh`](#librich_installersh) | all scripts | Formatted terminal output, with a plain fallback |
| [`lib/stack_hardening.sh`](#libstack_hardeningsh) | `setup.sh`, `update.sh`, `status.sh` | Keeps passwords out of compose files |
| [`lib/security_stack.sh`](#libsecurity_stacksh) | `setup.sh`, `update.sh` | Installs and updates the [security stack](#security-stack) |

### lib/config_loader.sh

Reads `lib/config.json` and exports its values as `DS_*` variables. It uses `jq` when it is installed and a basic `grep`/`sed` fallback otherwise, expands `$HOME` in paths, and falls back to a built-in default for any value that is missing. What it provides:

- hostnames: new `deathstar-core`, original `raspberrypi`, domain `deathstar.core`
- paths: `~/Repo/internet-pi`, `~/Repo/deathstar-pi-hole-setup`, the stack directories under `~`
- service ports: Pi-hole 80, Grafana 3030, Prometheus 9090
- the internet-pi repository URL
- the state and configuration files (`~/.deathstar_setup_state`, `~/.deathstar_config`)
- the logging settings (file names, rotation, debug and performance switches)

`config.json` is also read on your computer by `push_to_pi.sh` and `integrity-check.sh`; see [../host/README.md](../host/README.md).

### lib/log_handler.sh

The logging library behind `deathstar-pi.log`. It depends on `config_loader.sh` and provides:

- levels `DEBUG`, `INFO`, `SUCCESS`, `WARNING`, `ERROR` and `CRITICAL`, with colours and timestamps on the terminal
- structured log files with metadata, one each for everything, debug, errors and performance (`lib/deathstar-pi.log`, `lib/deathstar-pi-debug.log`, `lib/deathstar-pi-errors.log`, `lib/deathstar-pi-performance.log`)
- size-based rotation (`LOG_MAX_SIZE`, default 50M, and `LOG_MAX_FILES`, default 5)
- timers for operations, error context and per-script sessions

These log files are not deployed or overwritten by `push_to_pi.sh`.

### lib/rich_helper.py

A small Python program that draws the formatted output (headers, panels, tables, progress bars) with the [Rich](https://github.com/Textualize/rich) library. It needs `python3` and `rich`. When Rich is not available the scripts fall back to plain coloured text, so nothing depends on it.

### lib/rich_installer.sh

`ensure_rich_available` makes sure Python 3, pip and Rich are installed and up to date (`pip3 install --break-system-packages`), installing what is missing with `sudo apt`. `install_rich_with_fallback` tries `pip3`, then the `python3-rich` package, then `pip3 --user`. If everything fails the scripts carry on with the plain output.

### lib/stack_hardening.sh

Keeps the stacks that internet-pi deploys free of plain-text passwords and in a hardened layout. Every function can be run any number of times. It keeps Pi-hole's admin password only in `~/pi-hole/.env` (mode 600), sets Pi-hole's DNS listening mode to "all" (so Tailscale and other clients are answered), binds the Pi-hole exporter to localhost, removes Grafana's first-start password once Grafana has stored it, keeps the Shelly password in its own `.env`, and sets `pihole_enable: false` in internet-pi's `config.yml` so the playbook never overwrites `~/pi-hole`. `status.sh` uses its checks.

### lib/security_stack.sh

Installs, updates and validates the five services of the [Security Stack](#security-stack). It renders the compose override, installs the six configuration files, builds ntopng, loads Suricata's rules, validates Unbound's configuration (and recreates Unbound when an edited file passes), connects Prometheus to Alertmanager, updates the stack service by service and the Fing agent image, and refreshes Pi-hole's gravity. At the end of an install it prints what is left for you to do: switching Pi-hole to Unbound, and the Suricata cron job and log rotation. A failed image pull never stops the other services from starting. Every function can be run any number of times. `setup.sh` and `update.sh` stop with a message if the file is missing; run `./push_to_pi.sh` from your computer.

---

## Common System Requirements

### Base system

- **Operating system and hardware**: Debian 13 (trixie), aarch64, on a Raspberry Pi 5 (the target). The Pi 5 tuning is applied only when a Pi 5 is detected; other boards are untested.
- **Memory and storage**: the scripts only warn when less than 1 GB of disk is free. Plan for the container images, Suricata and ntopng data, and Prometheus history.
- **Network**: Suricata and ntopng watch one interface. `setup.sh` picks the one that carries the default route (`eth0` if it cannot tell) and stores it as `DS_CAPTURE_IFACE` in `~/internet-monitoring/.env`; change it there if your traffic uses another one.

### Tools

`setup.sh` installs the ones it needs: `git`, `curl`, `wget`, `dnsutils`, `python3-pip`, `net-tools`, `vim`, `unzip`, `htop` (and `iotop` on a Pi 5), Rich, Docker with the Compose plugin, and Ansible in a virtual environment.

```text
bash, coreutils, grep, sed, awk, find
curl, wget, git, sudo
docker with the compose plugin
systemctl, journalctl, ufw
```

Used when available: `jq` (`remove.sh` installs it if it is missing), `dig`, `ss`, `ip`, `openssl`, `python3` with `rich`, `tailscale` and `vcgencmd`. `pi-audit.sh` skips the checks that need a tool it does not find.

### Network requirements

- **Internet access** for package repositories, Docker, GitHub, container registries and `packages.ntop.org`, and for the Emerging Threats rules.
- **Working DNS** for those downloads.
- **SSH** from your computer, for `push_to_pi.sh` and `connect_to_pi.sh`.

| Port | What | Notes |
|------|------|-------|
| 22/tcp | SSH | Allowed by UFW |
| 53, 80 | Pi-hole DNS and web interface | Allowed by UFW |
| 3030 | Grafana | Allowed by UFW when monitoring is enabled |
| 9090 | Prometheus | Published by the monitoring stack, no login |
| 8085 | ntfy | The Pi's tailnet address only (`NTFY_BIND_ADDRESS`), no login |
| 8443 | Death Star Bridge | HTTPS only, behind a passkey login (localhost exempt); the firewall rule is yours; `setup.sh` keeps an existing one as it is and never creates it |
| 3000, 9093 | ntopng, Alertmanager | `127.0.0.1` only |
| 5335 | Unbound | Not published: reachable only by containers on the `internet-monitoring-back-tier` network (Pi-hole) |
| 8080 | Bridge plain HTTP | Open to the LAN for `/cast-announce.mp3` only (the UI and the APIs answer 403 to anything but localhost); the firewall rule is yours; `setup.sh` keeps an existing one as it is and never creates it; `pi-audit.sh` fails if the UI answers on the LAN address or the announcement does not |
| 49090 | Fing agent local API | Read-only; checked on `127.0.0.1` |

---

## Important Notes

### Script execution order

1. **On your computer**: `./push_to_pi.sh` puts the scripts on the Pi, and `./connect_to_pi.sh` opens a session there (see [../host/README.md](../host/README.md)).
2. **On the Pi**: `./setup.sh` for the first installation. After a reboot, run it again; it resumes.
3. **Afterwards**: `./status.sh` to check, `./update.sh` to update. `./push_to_pi.sh --check-drift` on your computer tells you whether the scripts on the Pi still match the repo.
4. **Last**: `./remove.sh` to take the setup down.

### Data and configuration persistence

- **Pi-hole** settings live in `~/pi-hole`; `update.sh` pulls the new image and keeps them.
- **Security stack files** (`unbound.conf`, `alertmanager.yml`, `ntfy/server.yml` and the ntopng build files) are only created when missing, so `setup.sh` and `update.sh` never overwrite your edits. `remove.sh` deletes them together with the monitoring stack.
- **Passwords**: Pi-hole's admin password is in `~/pi-hole/.env`, the Shelly password in `~/shelly-plug-prometheus/.env`. Once Grafana has started, only a hash of its password remains, in Grafana's own database. `~/.deathstar_config` never holds a password.
- **State**: `~/.deathstar_setup_state` and `~/.deathstar_config`.

### Security considerations

- `setup.sh`, `update.sh`, `status.sh` and `remove.sh` refuse to run as root and use `sudo` for the steps that need it. `pi-audit.sh` only reads, so it runs as any user.
- `setup.sh` turns on UFW (incoming traffic denied; SSH, Pi-hole, Grafana and Tailscale allowed; the Bridge's existing rules kept), enables unattended security upgrades and `fail2ban`, turns off SSH root login and turns on public-key login (password login stays on so you cannot lock yourself out), and applies sysctl hardening.
- No script stores the Fing API key or the Bridge's CA key. `pi-audit.sh` sends the Fing key to the local API on stdin, only to count devices, and checks the mode of the CA key without reading it; neither is ever printed. It never reads the Bridge's backdoor token, credential or session files either. The only secret a script prints is a password it generated for you when you left a password prompt blank. It is shown once, at that prompt (Pi-hole's is also saved in `~/pi-hole/.env`; to set a new Grafana password use `docker exec -it internet-monitoring-grafana-1 grafana cli admin reset-admin-password 'NewPassword'`).
- Prometheus, ntfy and the exporters have no login, as on the live Pi, and ntfy is bound to the Pi's tailnet address only. The Bridge's UI is HTTPS only, behind a passkey login (localhost exempt), and its plain HTTP port serves the LAN only the Cast announcement. Keep these ports on a network you trust.
- Everything the scripts log is in the files under `lib/` (see [lib/log_handler.sh](#liblog_handlersh)).
