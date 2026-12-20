# Death Star Pi-hole Setup

![Death Star Pi-hole Setup](pihole.png)

A comprehensive, themed Raspberry Pi management system for deploying and managing Pi-hole, Grafana, Prometheus, internet monitoring, and a local security stack (Unbound, Suricata, ntopng, Alertmanager and ntfy). Features dual-environment operation with development tools for your host machine and deployment scripts for your Raspberry Pi.

## Features

### Host Development Environment
- **One-click deployment** - Push scripts to Pi with `./push_to_pi.sh`
- **Drift detection** - `./push_to_pi.sh` compares the Pi's copy of the scripts with this repo before it overwrites anything; `./integrity-check.sh --drift` runs the same check read-only
- **Interactive SSH connection** - Connect to Pi with `./connect_to_pi.sh`
- **Comprehensive validation** - Pre-deployment integrity checks with `./integrity-check.sh`
- **Rich terminal output** - Enhanced visuals with Python Rich library integration
- **Smart configuration** - Centralized JSON configuration with automatic fallbacks

### Raspberry Pi Target Environment
- **Pi-hole in Docker** - Network-wide ad blocking DNS server, deployed by the [internet-pi](https://github.com/geerlingguy/internet-pi) playbook
- **Monitoring stack** - Grafana + Prometheus for system and network monitoring
- **Security stack** - Unbound (local recursive resolver), Suricata (intrusion detection), ntopng (traffic view), Alertmanager and ntfy (alert push), installed next to Prometheus and Grafana
- **Pinned, contained containers** - every image is pinned from one list, every container's log is capped, and the exporters publish nothing to the network
- **Progress tracking** - Resumable installation process that survives reboots
- **Status monitoring** - Health checks for the services above, the Fing agent and the Death Star Bridge
- **Easy maintenance** - Update (which also brings an older install forward, without breaking DNS), status check, and removal scripts

### Advanced Features
- **Enhanced logging** - Multi-level logging with performance tracking
- **Error resilience** - Graceful fallbacks and detailed error reporting
- **Security validation** - ShellCheck integration and permission validation
- **Modular design** - Organized library structure for maintainability

## Project Structure

```
deathstar-pi-hole-setup/
├── HOST ENVIRONMENT (Development Tools)
│   ├── connect_to_pi.sh      # SSH connection with failover
│   ├── push_to_pi.sh         # Deploy scripts to Pi via rsync (drift-aware)
│   ├── drift_check.sh        # Library: compares the Pi's scripts with this repo
│   ├── integrity-check.sh    # Pre-deployment validation (also runs the unit tests)
│   ├── tests/                # Unit-style test suites, fixtures and a shared harness (run by integrity-check.sh)
│   ├── config.json           # Master configuration file
│   ├── config_loader.sh      # Configuration loading system
│   └── .env.example          # Template for your private Pi address and user
│
└── PI ENVIRONMENT (Target Scripts, deployed to ~/Repo/deathstar-pi-hole-setup/)
    ├── setup.sh              # Main installation script (resumable)
    ├── status.sh             # System status and diagnostics
    ├── update.sh             # Update all services; brings an older install forward
    ├── remove.sh             # Complete system removal
    ├── pi-audit.sh           # Read-only security audit (status.sh uses it)
    ├── stack/internet-monitoring/   # Files for the five security services
    │   ├── docker-compose.security.yml  # Unbound, Suricata, ntopng, Alertmanager, ntfy
    │   ├── unbound/          # custom.conf.d/deathstar.conf and ROLLBACK.txt
    │   ├── suricata/         # rotate-suricata-logs.sh (log rotation)
    │   ├── ntopng/           # Dockerfile (built locally) and entrypoint.sh
    │   ├── alertmanager/     # alertmanager.yml
    │   └── ntfy/             # server.yml
    └── lib/                  # Shared library components
        ├── config.json       # Pi-side configuration
        ├── config_loader.sh  # Configuration system
        ├── log_handler.sh    # Advanced logging system
        ├── rich_helper.py    # Enhanced terminal output
        ├── rich_installer.sh # Rich library installation
        ├── stack_versions.sh # The one list of pinned container images
        ├── stack_migration.sh # Brings known-old compose definitions forward
        ├── security_stack.sh # Installs and updates the five security services
        ├── stack_hardening.sh # Keeps passwords in .env files, hardens Pi-hole and Grafana
        └── system_hardening.sh # Journal, SSH, UFW, Suricata upkeep, Docker log defaults, autologin
```

## Quick Start

### Prerequisites

**Host System Requirements:**
- Linux-based system (tested on Fedora 42)
- Bash 4.0+
- SSH client
- rsync
- `sha256sum` (or `shasum`) for the drift check
- Python 3.6+ (for enhanced output)

**Raspberry Pi Requirements:**
- Targets Debian 13 (trixie), aarch64, on a Raspberry Pi 5 (not yet tested on a Pi)
- SSH access enabled
- Internet connection (the ntopng packages are downloaded from `packages.ntop.org` when its image is built)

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
Values in `.env` override `config.json`. You can still edit `config.json` instead:
```json
{
  "network": {
    "pi": {
      "default_ip": "<your-pi-ip>",  # Your Pi's IP
      "default_user": ""             # Your Pi username
    }
  }
}
```

### 3. Deploy to Raspberry Pi

**Automated SSH Setup:** The push and connect scripts automatically handle SSH key setup and authentication. They will guide you through the process if keys aren't already configured, making deployment seamless and secure.

#### Simple Deployment Process
Validate and deploy in one step:
```bash
# Run integrity check first (recommended)
./integrity-check.sh

# Deploy scripts to Pi - handles SSH setup automatically
./push_to_pi.sh

# Connect to Pi for installation - uses established SSH connection
./connect_to_pi.sh
```

**What the scripts handle automatically:**
- SSH key generation and setup (if needed)
- Directory structure creation (`~/Repo/deathstar-pi-hole-setup/`)
- Secure file transfer via rsync over SSH
- A drift check before anything on the Pi is overwritten (see below)
- Connection testing and failover mechanisms
- Interactive prompts if credentials aren't provided

**Pro Tip:** Both scripts read the Pi's address and username from `.env` (or `config.json`) and show them as the default at their prompts, so you can just press Enter. First-time users will be guided through the SSH key setup process automatically.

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

Once connected to your Pi, navigate to the project directory and run:
```bash
cd ~/Repo/deathstar-pi-hole-setup
./setup.sh
```

The installation is **resumable** - if it gets interrupted, simply run `./setup.sh` again to continue where it left off.

The security services (see [Security Stack](#security-stack)) are installed after the monitoring stack is up. They are checked and completed on **every** `./setup.sh` run, not only the first, so re-running it never removes them and a Pi installed before they existed gets them on its next run.

## Available Commands

### Host Environment Commands

| Command | Description | Usage |
|---------|-------------|-------|
| `./push_to_pi.sh` | Deploy scripts to Pi (checks for drift first) | `./push_to_pi.sh` |
| `./push_to_pi.sh --check-drift` | Compare the Pi's scripts with this repo, change nothing | `./push_to_pi.sh --check-drift` |
| `./push_to_pi.sh --status` | Show the Pi's deployment state and drift summary | `./push_to_pi.sh --status` |
| `./push_to_pi.sh --quick` | Non-interactive push; stops on drift unless `--force` | `./push_to_pi.sh --quick [--force]` |
| `./connect_to_pi.sh` | SSH to Pi with connection testing | `./connect_to_pi.sh` |
| `./integrity-check.sh` | Validate scripts, configs, the security-stack files, the container versions and the unit tests before deployment (offline) | `./integrity-check.sh` |
| `./integrity-check.sh --skip-tests` | The same checks without the unit tests in `tests/` (they add about half a minute) | `./integrity-check.sh --skip-tests` |
| `./integrity-check.sh --drift` | Also compare the Pi's scripts with this repo (read-only, over SSH) | `./integrity-check.sh --drift` |
| `./integrity-check.sh --urls` | Also check that the pinned ntopng package URLs resolve | `./integrity-check.sh --urls` |
| `./integrity-check.sh --online` | `--drift` and `--urls` together | `./integrity-check.sh --online` |

### Pi Environment Commands

| Command | Description | Usage |
|---------|-------------|-------|
| `./setup.sh` | Install all components (resumable; re-runs converge the security services) | `./setup.sh [--status \| --reset \| --debug]` |
| `./status.sh` | Check system status and health, including the security services | `./status.sh` |
| `./pi-audit.sh` | Read-only security audit (what `status.sh` uses for the security stack) | `./pi-audit.sh [--security] [--no-color]` |
| `./update.sh` | Update all installed services (menu: Docker Compose or Ansible playbook) | `./update.sh` |
| `./remove.sh` | Remove components (writes a removal plan first; see below) | `./remove.sh` |

## Detailed Documentation

For comprehensive information about each script, including exact functionality, system requirements, and usage examples, see the detailed documentation:

### Documentation Structure

| Environment | Scripts Covered | Documentation Link |
|-------------|-----------------|-------------------|
| **Host Environment** | Development & deployment tools | [`docs/host/README.md`](docs/host/README.md) |
| **Pi Environment** | Installation & management scripts | [`docs/pi/README.md`](docs/pi/README.md) |
| **Documentation Index** | Complete overview & navigation | [`docs/README.md`](docs/README.md) |

### What's Included

The detailed documentation provides:

- **Exact Functionality**: Step-by-step breakdown of what each script does
- **System Requirements**: Prerequisites and dependencies that scripts don't install themselves
- **Usage Examples**: Practical command examples and common scenarios
- **Configuration Options**: Available settings and customization details
- **Troubleshooting**: Common issues, solutions, and diagnostic procedures
- **Security Considerations**: SSH setup, permissions, and best practices

### Quick Links by Use Case

| Need Help With... | Go To Documentation |
|-------------------|-------------------|
| **Setting up development environment** | [Host Scripts: push_to_pi.sh](docs/host/README.md#push_to_pish) |
| **SSH connection issues** | [Host Scripts: connect_to_pi.sh](docs/host/README.md#connect_to_pish) |
| **Pre-deployment validation** | [Host Scripts: integrity-check.sh](docs/host/README.md#integrity-checksh) |
| **Pi-hole installation process** | [Pi Scripts: setup.sh](docs/pi/README.md#setupsh) |
| **System health monitoring** | [Pi Scripts: status.sh](docs/pi/README.md#statussh) |
| **Updating services** | [Pi Scripts: update.sh](docs/pi/README.md#updatesh) |
| **Removing installation** | [Pi Scripts: remove.sh](docs/pi/README.md#removesh) |
| **Configuration management** | [Host Scripts: config_loader.sh](docs/host/README.md#config_loadersh) |

### Documentation Features

- **Complete script analysis** with exact functionality breakdowns
- **Environment-specific guidance** (host vs Pi requirements)
- **Cross-referencing** between related scripts and processes
- **Practical examples** tested with actual deployments
- **Troubleshooting integration** with specific solutions

**Tip**: Start with the [Documentation Index](docs/README.md) for an overview, then dive into environment-specific guides as needed.

## Configuration

### Master Configuration (`config.json`)

The system uses a comprehensive JSON configuration file that controls:

- **Network settings** - Pi IP, SSH configuration, connection timeouts
- **Deployment options** - File sync patterns, validation requirements
- **Display preferences** - Colors, Rich formatting, banner text
- **Security settings** - SSH options, file permissions, validation levels
- **Feature toggles** - Rich tables, auto-validation, interactive prompts

### Key Configuration Sections

```json
{
  "network": {
    "pi": {
      "default_ip": "<your-pi-ip>",
      "default_user": "",
      "ssh": {
        "connect_timeout": 5,
        "batch_mode": true
      }
    }
  },
  "deployment": {
    "rsync": {
      "options": ["-avz", "--progress"],
      "files_to_sync": ["LICENSE", "deathstar-pi-hole-setup/setup.sh", "..."],
      "exclude_patterns": ["integrity-check*", "drift_check*", "..."]
    },
    "validation": {
      "required_files": ["..."],
      "host_scripts": ["..."],
      "pi_scripts": ["..."]
    }
  }
}
```

`deployment.rsync.files_to_sync` lists the **deploy set**: the files `./push_to_pi.sh` copies to the Pi and `./drift_check.sh` compares. That is everything under `deathstar-pi-hole-setup/` (apart from caches, logs, `.env` files and keys) plus `LICENSE`, including `pi-audit.sh`, `lib/security_stack.sh` and the security-stack assets under `stack/internet-monitoring/`. `./integrity-check.sh` compares the list (and `validation.required_files`) with the files that are really deployed, so a new Pi-side file that nobody listed, or a listed file that is gone, is reported.

## Enhanced Terminal Output

The system features rich terminal output powered by Python's Rich library:

- **Colored output** - Error/warning/success color coding
- **Progress bars** - Visual feedback during long operations
- **Formatted tables** - Organized status and diagnostic information
- **Panels and boxes** - Enhanced visual structure
- **Automatic fallback** - Works with or without Rich library


## Installation Components

`./setup.sh` installs and configures the following. Pi-hole and the monitoring stack come from the [internet-pi](https://github.com/geerlingguy/internet-pi) Ansible playbook, which setup clones to `~/Repo/internet-pi` and runs for you.

### Core Services
- **Pi-hole** - Network-wide ad blocking DNS server, in Docker (`~/pi-hole`)
- **PADD** - Pi-hole statistics display, installed inside the Pi-hole container

### Monitoring Stack (`~/internet-monitoring`)
- **Grafana** - Web-based analytics and monitoring dashboards (port 3030)
- **Prometheus** - Time-series database and monitoring system
- **Node Exporter** - System metrics collection
- **Blackbox and speedtest exporters** - Ping and internet speed measurements
- **Pi-hole exporter** - Pi-hole metrics for Prometheus (part of the Pi-hole stack)
- **Shelly plug, Starlink and AirGradient exporters** - only if you choose them during setup

### Security Stack (added to the monitoring stack)
- **Unbound, Suricata, ntopng, Alertmanager and ntfy** - see [Security Stack](#security-stack)

### System Enhancements
- **Raspberry Pi 5 tuning** - memory cgroups, 16 MB GPU memory and a console boot target (timestamped backups of `cmdline.txt` and `config.txt` are kept)
- **Hardening** - unattended security upgrades, fail2ban for SSH, a UFW firewall (rules for the Bridge, Tor and the Fing agent survive its reset, and none is created), SSH X11 forwarding off, sysctl hardening, a persistent journal, and Docker's default log limits. A console autologin is only offered for removal after your password and SSH key login are verified. See [docs/pi/README.md](docs/pi/README.md#system-hardening)
- **Raspberry Pi Connect is opt-in** - a fresh install neither installs nor enables it (`DS_ENABLE_RPI_CONNECT=yes`, or a `y` at the prompt, turns it on); `./pi-audit.sh` reports its state
- **Tailscale** (optional) - see [Tailscale](#tailscale-optional)

## Security Stack

Five security services run in the `internet-monitoring` stack, next to Prometheus and Grafana. `./setup.sh` installs them, `./update.sh` keeps them current, `./status.sh` checks them (through `./pi-audit.sh`), and `./remove.sh` removes them together with the stack.

| Service | Image | Role | Listens on |
|---|---|---|---|
| Unbound | `klutchell/unbound:1.26.3` (distroless: no shell in the image) | Local recursive DNS resolver with DNSSEC | No host port (Docker network only; Pi-hole reaches it at `unbound#5335`) |
| Suricata | `jasonish/suricata:8.0.9` | Intrusion detection (IDS only, never inline; host network) | No port |
| ntopng | `ntopng-arm64:7.1`, built on the Pi | Traffic and flow view | `127.0.0.1:3000` |
| Alertmanager | `prom/alertmanager:v0.35.1` | Routes Prometheus alerts | `127.0.0.1:9093` |
| ntfy | `binwiederhier/ntfy:v2.38.4` | Push notifications, topic `deathstar-alerts` | The Pi's tailnet address, port `8085` (no login; see below) |

Every image the Pi runs is pinned, from one list (`lib/stack_versions.sh`), and every container's log is capped at 3 files of 10 MB. The exporters are contained: `ping` and `speedtest` publish nothing, `nodeexp` and `pihole-exporter` bind `127.0.0.1`. Prometheus (9090), Grafana (3030) and Pi-hole (53, 80, 443) stay reachable from the LAN and the tailnet on purpose. `./update.sh` brings an older install forward to these versions and layouts, and Unbound gets a checked move with DNS verification and an automatic rollback. See [Pinned images and the migration](docs/pi/README.md#pinned-images-and-the-migration).

How it works:
- **Added next to the playbook's file, never inside it.** internet-pi rewrites `~/internet-monitoring/docker-compose.yml` on every playbook run, so any service missing from it is described in `~/internet-monitoring/docker-compose.override.yml` (it starts with a `Generated by deathstar-pi-hole-setup` marker; a file without that marker is never touched). A service the main file already defines is never added or replaced. The one exception is moving a *known-old* definition forward (a floating tag, a published exporter port, missing log limits, the old Unbound image): anything that matches no known pattern is reported and left alone, volumes are never renamed, and Unbound's own definition is only ever edited inside its checked move.
- **Safe to re-run.** Config files (`unbound/custom.conf.d/deathstar.conf` with its `ROLLBACK.txt`, `alertmanager/alertmanager.yml`, `ntfy/server.yml`, the ntopng `Dockerfile` and `entrypoint.sh`, and `suricata/rotate-suricata-logs.sh`) are only created when missing and never overwritten, so your edits survive. Running `./setup.sh` again only adds what is missing.
- **ntopng is built, never pulled.** There is no registry image. The build downloads pinned ntopng packages for Debian 13 (trixie, arm64) from `https://packages.ntop.org/apt/trixie_pi`. A `.deb` already in `~/internet-monitoring/ntopng/`, or committed under `stack/internet-monitoring/ntopng/`, is used instead of downloading. Check that the pinned URLs resolve with `./integrity-check.sh --urls`.
- **Unbound** replaces the abandoned `mvance/unbound-rpi` image. Its settings are `unbound/custom.conf.d/deathstar.conf`, mounted at `/etc/unbound/custom.conf.d` (the image's own config supplies the root hints and the DNSSEC trust anchor). It ships with `tcp-idle-timeout: 300000` and `incoming-num-tcp: 100`; Unbound caps the idle timeout at 120000 ms (2 minutes), so 120000 is what applies, and that is the value the audit wants. Unbound publishes no port on the Pi: ask it from inside its container, `docker exec internet-monitoring-unbound-1 drill -p 5335 @127.0.0.1 cloudflare.com A` (the port goes before the server). `./update.sh` runs the image's `unbound-checkconf` directly (there is no shell) before it restarts or recreates Unbound.
- **ntfy has no login, so it is published on the Pi's tailnet address only** (`NTFY_BIND_ADDRESS` in `~/internet-monitoring/.env`, which `./setup.sh` fills in from `tailscale ip -4`; the template's default is the live Pi's `100.115.237.31`). Details: [docs/pi/README.md](docs/pi/README.md#alerts-prometheus-alertmanager-and-ntfy).
- **Pi-hole is not switched to Unbound for you.** Pi-hole looks an upstream's hostname up once, when it starts, so a recreated Unbound could leave it pointing at a stale address. To opt in: `docker exec pihole pihole-FTL --config dns.upstreams '["unbound#5335"]'`, and run `docker restart pihole` whenever Unbound is recreated (`./update.sh` does that itself when it moves Unbound to the new image). Until you do, `./status.sh` shows a warning for it.
- **ntopng sees only what reaches the Pi** (traffic to and from it, plus broadcasts). It is not a whole-network view, and this project does not set up port mirroring or make the Pi your gateway. Its web UI listens on the Pi only: `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`, then open `http://127.0.0.1:3000` and set the admin password at first login. No firewall rule is created for port 3000, and `./update.sh` removes a stale one.
- **Suricata is kept up by two cron jobs**, installed by `./setup.sh` and `./update.sh` when you have none: rule updates (`suricata-update`, then a rule reload) at 04:00 and log rotation at 04:30 (`eve.json`, `fast.log`, `suricata.log` and `stats.log`, seven gzipped days kept). A job of your own wins and is never duplicated. [docs/pi/README.md](docs/pi/README.md#suricata-upkeep) has the details.

### Fing agent and the Death Star Bridge

Two more services run on the live Pi outside this installer. This repo does not install them; `./status.sh` checks both, and `./update.sh` also pulls the Fing agent image:

- **Fing agent** (container `FingAgent`, image `fing/fing-agent:latest`, local API on port 49090). `./update.sh` pulls its image; recreate the container yourself to use it. `./remove.sh` leaves it alone (only the "remove Docker completely" option takes every container with it). Its API key lives in `~/network-dashboard/fing_api_key` (mode 600) and is never printed or committed.
- **Death Star Bridge** (`~/network-dashboard/app.py`, HTTPS only on port 8443 with a private CA). `./status.sh` checks it; `./remove.sh` leaves it alone. Its CA key stays on the Pi, and this repo never touches it.
- **Firewall rules for them.** When `./setup.sh` rebuilds the firewall rules it keeps, exactly as written, the rules for the Bridge (ports 8443 and 8080), the Tor SOCKS proxy (9050) and the Fing agent (44444), and it never creates them.

## Router Configuration (Final Setup Step)

**Important**: After completing the Pi-hole installation and verifying all services are running properly, you must configure your router to use the Pi-hole as your network's DNS server for network-wide ad blocking to take effect.

### Required Router Settings

To enable network-wide ad blocking, configure your router's DNS settings to point to your Pi-hole:

#### Primary DNS Configuration
1. **Router DNS Settings**: Set your router's DNS servers to your Pi-hole IP address
   ```
   Primary DNS: <your-pi-ip>    (Your Pi's IP address)
   Secondary DNS: <your-pi-ip>  (Your Pi's IP address - Pi-hole handles upstream DNS)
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
- **DNS over HTTPS (DoH)**: Disable this feature if enabled, as it bypasses Pi-hole (you can setup this in pihole)
- **DNS Rebind Protection**: May need to be disabled or configured to allow Pi-hole
- **Custom DNS per device**: Some routers allow per-device DNS configuration

### Verification Steps

After configuring your router, verify the setup is working:

#### 1. Check DNS Resolution
```bash
# From any device on your network
nslookup doubleclick.net
# Should return 0.0.0.0 or similar (blocked)

nslookup google.com
# Should return actual IP address (allowed)
```

#### 2. Verify Pi-hole Usage
```bash
# On your Pi, check the query log
./status.sh
# Or access Pi-hole admin panel: http://your-pi-ip/admin
```

#### 3. Test Device Connectivity
- Browse the web from different devices
- Check that ads are blocked on websites
- Verify internet connectivity is maintained

### Important Notes

- **Backup Current Settings**: Before making changes, note your current router DNS settings
- **Pi-hole Handles Upstream**: Pi-hole manages upstream DNS servers (Cloudflare, Google, etc.) internally
- **Consistent Ad Blocking**: Using Pi-hole for both primary and secondary ensures all queries are filtered
- **Device-Specific DNS**: Some devices may have manual DNS settings that override DHCP
- **Router Restart**: Most routers require a restart for DNS changes to take effect
- **Propagation Time**: Allow 5-10 minutes for changes to propagate to all devices

### Troubleshooting Router Configuration

**If ad blocking isn't working:**
1. Verify Pi-hole is running: `./status.sh`
2. Check if devices are using Pi-hole: Pi-hole admin > Query Log
3. Confirm router DNS settings are saved and applied
4. Restart router and wait for full boot
5. Check individual device DNS settings

**If internet stops working:**
1. Verify Pi-hole services are running
2. Check Pi-hole upstream DNS servers in admin panel
3. Temporarily set router DNS back to ISP defaults
4. Ensure Pi has stable network connection

## Monitoring and Diagnostics

### Status Monitoring

The `status.sh` script provides comprehensive system diagnostics:

```bash
./status.sh
```

**Checks include:**
- Service health (Pi-hole, Grafana, Prometheus)
- **Security stack: Unbound, Suricata, ntopng, Alertmanager and ntfy**
- **The Fing agent and the Death Star Bridge**
- Network connectivity and DNS resolution
- System resources (CPU, memory, disk)
- Log file analysis and error detection
- Configuration validation

### Security Audit

`status.sh` gets the security-stack, Fing and Bridge results from `pi-audit.sh`. That script is **read-only**: it restarts nothing, changes no configuration, firewall or file, and writes no files. Run it on its own when you want just those checks, or from cron:

```bash
./pi-audit.sh               # everything: Pi vitals (NVMe, throttling, EEPROM), containers, Pi-hole,
                            # Prometheus/Grafana, security services, Fing agent, Bridge,
                            # system hardening, Tailscale, OS updates
./pi-audit.sh --security    # only the security services, the Fing agent, the Bridge and the
                            # system-hardening checks
```

Each line is `[PASS]`, `[WARN]`, `[FAIL]` or `[INFO]`, and a `[FIX]` line names the command that resolves the line above it. The exit status is `0` when everything passed, `1` for warnings, `2` for failures and `64` for bad usage. The system-hardening checks cover the persistent journal, console autologin (a **failure** when present, louder next to a passwordless sudo rule), Raspberry Pi Connect's state, a stale firewall rule for port 3000, SSH X11 forwarding and ModemManager. Pi-hole blocking is shown as information only: it is your own switch. The repo's copy lives in `~/Repo/deathstar-pi-hole-setup/`. None of the scripts touches a `~/pi-audit.sh` you already run from cron, so that one stays as it is.

### Performance Monitoring

Access monitoring dashboards:
- **Grafana**: `http://your-pi-ip:3030`
- **Pi-hole Admin**: `http://your-pi-ip/admin`
- **Prometheus**: `http://your-pi-ip:9090`
- **ntfy**: `http://<the Pi's tailnet address>:8085` (topic `deathstar-alerts`); it is not published on any other address
- **ntopng**: `http://127.0.0.1:3000` on the Pi itself (from your computer: `ssh -L 3000:127.0.0.1:3000 <user>@<pi>`)
- **Death Star Bridge**: `https://your-pi-ip:8443` (HTTPS only, private CA)

## Secrets and Private Settings

This is a public repository, so nothing about your own network or passwords is
stored in it. On the Pi, every password is kept out of the config files:

| Service | Where its password lives | Notes |
|---|---|---|
| Pi-hole and pihole-exporter | `~/pi-hole/.env` (mode 600) | Compose file reads `${PIHOLE_PASSWORD}` |
| Grafana | Grafana's own database (hashed) | Used once for first start, then deleted from `config.monitoring` and `config.yml` |
| Shelly plug exporter | `~/shelly-plug-prometheus/.env` (mode 600) | Compose file reads `${SHELLY_HTTP_PASSWORD}` |
| ntopng | Its own data volume | You set the admin password at first login; nothing is stored in this repo |
| Prometheus, node exporter, blackbox, speedtest, AirGradient, Starlink, Unbound, Suricata, Alertmanager, ntfy | - | No credentials |
| Tailscale | Tailscale admin console | Browser login; no key stored on the Pi |

| Other private item | Where it lives | Committed? |
|---|---|---|
| internet-pi `config.yml` | `~/Repo/internet-pi/` on the Pi (mode 600, no passwords) | Never |
| Your Pi's address and username | `.env` in this repo folder (git-ignored, see `.env.example`) | Never |
| Fing API key | `~/network-dashboard/fing_api_key` on the Pi (mode 600) | Never. It is git-ignored, flagged by `./integrity-check.sh`, and never pushed by `./push_to_pi.sh` |
| Death Star Bridge CA key | `~/network-dashboard/ca/ca.key` on the Pi (mode 600) | Never. It does not leave the Pi, and `*.key` and `*.pem` are git-ignored and never pushed |

After the first deploy, the scripts also keep the Pi-hole stack hardened:
DNS listening mode `all` (so devices on a VPN such as Tailscale can use it), no
DHCP port, pihole-exporter's port bound to `127.0.0.1` (Prometheus reads it over
the Docker network), and `pihole_enable: false` in internet-pi's `config.yml` so
the playbook can never overwrite `~/pi-hole/docker-compose.yml`. The Pi-hole
scrape job is kept in `prometheus_extra_scrape_configs` so Pi-hole metrics
survive a playbook run, and the template basic-auth password that the playbook
copies into Grafana's provisioned datasource is removed again. `./update.sh`
re-checks all of this every time it runs, and `./status.sh` reports it.

No script in this repo creates or edits a sudoers rule, or asks for a password to be piped anywhere. If you want passwordless sudo, create the rule yourself; [docs/pi/README.md](docs/pi/README.md#passwordless-sudo) explains the manual step and the revoke command.

Handy commands on the Pi:
```bash
# Show the Pi-hole password
grep PIHOLE_PASSWORD ~/pi-hole/.env

# Reset the Grafana admin password
docker exec -it internet-monitoring-grafana-1 grafana cli admin reset-admin-password 'NewPassword'
```

## Tailscale (Optional)

`./setup.sh` can install Tailscale and join the Pi to your tailnet so your devices
can use Pi-hole and reach your home network from anywhere. It:

- runs `tailscale up --accept-dns=false` (the Pi *is* the DNS server)
- optionally enables Tailscale SSH, advertises your home subnet (detected
  automatically), and offers the Pi as an exit node
- adds UFW rules for `tailscale0`

Then, in the Tailscale admin console: approve the routes, disable key expiry (or tag
the Pi), add the Pi's `100.x` address as a custom nameserver with **Override DNS
servers** on, and add your local domain as a search domain.

## Security Features

- **ShellCheck validation** - All scripts validated for security issues
- **Permission management** - Proper file permissions enforcement
- **SSH security** - Public-key login, root login off, X11 forwarding off; password authentication stays whatever you set, so you cannot lock yourself out
- **Console login** - A passwordless console autologin is only removed after your password and SSH key login are verified, and never by `./update.sh`
- **Persistent journal** - Log history survives reboots (`/etc/systemd/journald.conf.d/99-persistent.conf`)
- **Input validation** - Parameter validation and sanitization
- **Secure defaults** - Security-first configuration options; Raspberry Pi Connect and passwordless sudo are never set up for you
- **Security services** - Unbound, Suricata, ntopng, Alertmanager and ntfy, checked by `./status.sh` (see [Security Stack](#security-stack))
- **Secret hygiene** - The Fing API key, the Bridge CA key and `.env` files are git-ignored, never pushed to the Pi, and flagged by `./integrity-check.sh` if git would add them

## Development and Maintenance

### Development Workflow

1. **Edit scripts** on host system
2. **Validate changes** with `./integrity-check.sh`
3. **Deploy updates** with `./push_to_pi.sh` (it compares the Pi's copy first, see [Drift Check](#drift-check))
4. **Test remotely** via `./connect_to_pi.sh`

### Maintenance Tasks

```bash
# Update all services
./update.sh

# Check system health
./status.sh

# Read-only security audit
./pi-audit.sh

# Complete removal (if needed)
./remove.sh
```

`./update.sh` asks which method to use (Docker Compose, recommended, or the Ansible playbook). Either way it also refreshes Pi-hole's blocklists (gravity), brings the security services up to date (ntopng is rebuilt, not pulled; Unbound's config is validated before any restart) and pulls the Fing agent image. It brings an older install forward to the pinned images, contained ports and log limits, and moves an old Unbound to the current image with DNS checked before and after and an automatic rollback ([how](docs/pi/README.md#pinned-images-and-the-migration)); a second run changes nothing. One service failing does not stop the rest; what needs your attention is listed at the end.

`./remove.sh` writes a removal plan to `~/deathstar_removal_config.json` on its first run. Set `"enabled": true` for what you want gone and run it again. Removing `internet_monitoring` **removes the whole stack, including Unbound, Suricata, ntopng, Alertmanager and ntfy**. The Death Star Bridge, the Fing agent and `pi-audit.sh` are never removed. If Pi-hole uses Unbound as its upstream, point it elsewhere first.

### Logging

Advanced logging system features:
- **Multiple log levels** (DEBUG, INFO, WARNING, ERROR, CRITICAL)
- **Performance timing** - Track operation durations
- **Structured logging** - JSON-compatible log format
- **Automatic rotation** - Size-based log management
- **Error context** - Detailed error information and stack traces

## Troubleshooting

### Common Issues

**Connection Problems:**
```bash
# Test connectivity (uses the address and user from .env or config.json)
./connect_to_pi.sh

# Check SSH configuration
ssh -v username@<your-pi-ip>
```

**Deployment Issues:**
```bash
# Run integrity check
./integrity-check.sh

# Does the Pi's copy of the scripts still match this repo?
./push_to_pi.sh --check-drift

# Verify file permissions
ls -la deathstar-pi-hole-setup/
```

**Pi-side Issues:**
```bash
# Check service status (includes the security services)
./status.sh

# View detailed logs (Pi-hole runs in Docker)
docker logs -f pihole

# Re-run setup: it is safe to repeat and also completes the security services
./setup.sh

# Start setup over from the first step (forgets its saved progress; removes nothing)
./setup.sh --reset
```

**A security service will not start:** `./status.sh` names it and prints a `[FIX]` line. For ntopng, the usual cause is that its image could not be built because the `.deb` packages could not be downloaded; see the ntopng item under [Security Stack](#security-stack).

### Log Locations

- **Script logs** (`setup.sh`, `update.sh`, `status.sh`, `remove.sh`): `deathstar-pi.log`, `deathstar-pi-debug.log`, `deathstar-pi-errors.log` and `deathstar-pi-performance.log` in the `lib/` folder of the scripts on the Pi (`~/Repo/deathstar-pi-hole-setup/lib/`)
- **Container logs**: `docker logs <container>`, for example `docker logs pihole` or `docker logs internet-monitoring-unbound-1`
- **System logs**: `journalctl -u service-name`

## Contributing

Contributions are welcome! Please:

1. Fork the repository
2. Create a feature branch
3. Run `./integrity-check.sh` before committing
4. Submit a pull request with detailed description

### Code Standards

- All scripts must pass ShellCheck validation (No errors)
- Follow existing naming conventions
- Include comprehensive error handling
- Add logging for significant operations
- Update configuration schema as needed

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