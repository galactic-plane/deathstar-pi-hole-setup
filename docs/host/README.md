# Host Environment Scripts Documentation

This directory documents all scripts designed to run on your **development/host machine** for managing Death Star Pi deployments.

---

## Script Overview

| Script | Purpose | Complexity | Duration |
|--------|---------|------------|----------|
| [`push_to_pi.sh`](#push_to_pish) | Deploy files to Pi via rsync, with a drift check before and after | Moderate | 2-5 minutes |
| [`connect_to_pi.sh`](#connect_to_pish) | SSH connection with setup | Simple | 30 seconds |
| [`integrity-check.sh`](#integrity-checksh) | Pre-deployment validation, container versions and the unit tests (offline; optional Pi and package checks) | High | 1-4 minutes |
| [`drift_check.sh`](#drift_checksh) | Drift-check library used by `push_to_pi.sh` and `integrity-check.sh` | Library | N/A |
| [`config_loader.sh`](#config_loadersh) | Configuration library | Library | N/A |

---

## push_to_pi.sh

### Purpose
Primary deployment script that synchronizes local development files to your Raspberry Pi using rsync over SSH. Handles automated SSH key setup and secure file transfer. It also keeps the Pi's copy honest: before it replaces anything it compares the Pi with this repository, and afterwards it verifies the result by SHA-256 checksum (see [Drift check](#drift-check)).

### What It Does Exactly
1. **Configuration Loading**
   - Loads settings from `config.json` and `config_loader.sh`
   - Loads the drift-check library, `drift_check.sh`
   - Sets up color codes and display formatting
   - Configures rsync options and file patterns

2. **Parameter Processing**
   - Reads the Pi's address and username from `.env` (`DEATHSTAR_PI_HOST`, `DEATHSTAR_PI_USER`; copy `.env.example`) or `config.json`, and offers them as the defaults of its prompts
   - There are no positional `[user] [ip]` arguments (a non-option argument is ignored); the options are listed under [Usage Examples](#usage-examples)
   - Rejects an unknown option (exit status 64) before it touches the Pi
   - Validates input format and accessibility

3. **SSH Key Management (Automated)**
   - Detects existing SSH keys (RSA, Ed25519, ECDSA)
   - Generates new SSH key pairs if none exist
   - Automatically copies public key to Pi using `ssh-copy-id`
   - Tests passwordless authentication
   - **Forces** secure key-based authentication (no passwords)

4. **Connection Testing**
   - Validates network connectivity to Pi
   - Tests SSH service availability
   - Resolves SSH host key conflicts automatically
   - Provides detailed troubleshooting on failures

5. **File Synchronization**
   - Creates remote directory structure (`~/Repo/deathstar-pi-hole-setup/`)
   - Compares the Pi with this repository first (see [Drift check](#drift-check)); a file changed on the Pi is never replaced silently
   - Syncs the deploy set - everything under `deathstar-pi-hole-setup/` plus `LICENSE`, so `pi-audit.sh`, `lib/security_stack.sh` and the security-stack assets under `stack/internet-monitoring/` travel with the other scripts - using `rsync --checksum --delete`
   - Files dropped from the repository are removed from the Pi. Nothing is removed outside the deployed directory, and caches, logs, `.env` files, keys (including `fing_api_key`), `backups/` and `MANIFEST.sha256` are never pushed, compared or deleted
   - Excludes host-only development files
   - Validates successful transfer

6. **Post-Deploy Validation**
   - Sets script permissions (`chmod 755 *.sh` in the deployed folder)
   - Verifies every deployed file on the Pi by SHA-256 against this repository
   - Records the verified push in `MANIFEST.sha256` on the Pi
   - Provides deployment summary and next steps

### System Requirements

#### Host System (Required)
- **Operating System**: Linux-based (tested on Fedora 42)
- **Shell**: Bash 4.0 or higher
- **Network Tools**:
  - `ssh` client (OpenSSH)
  - `rsync` 3.0+ with SSH support
  - `ping` for connectivity testing
  - `ssh-keygen` for key generation
  - `ssh-copy-id` for key deployment
  - `sha256sum` (or `shasum`) for the drift check's checksums
- **JSON Parser**: `jq` to read `config.json` (required; see [config_loader.sh](#config_loadersh))

#### Optional Dependencies
- **Python 3.6+** with `rich` library for enhanced output
- **nc` (netcat) for advanced connectivity testing

#### Network Requirements
- **Pi Accessibility**: Target Pi must be reachable on network
- **SSH Service**: Pi must have SSH server enabled (`sudo systemctl enable ssh`)
- **Firewall**: Port 22 open on Pi for SSH connections
- **User Account**: Valid user account on target Pi with sudo privileges

#### Disk Space
- **Local**: Minimal (script calculates sync size)
- **Remote**: ~1MB for all project files

### Usage Examples

```bash
# Interactive mode: asks for the Pi's address and user (defaults come from
# .env / config.json), shows what will change, then asks before deploying
./push_to_pi.sh

# No preview or confirmation. Stops if the Pi has changes a push would overwrite
./push_to_pi.sh --quick

# Same, but replace those files anyway (the Pi's copies are kept in backups/)
./push_to_pi.sh --quick --force

# Compare the Pi with this repository and change nothing
./push_to_pi.sh --check-drift

# Remote file status plus the drift result
./push_to_pi.sh --status

# SSH straight into the deployed folder
./push_to_pi.sh --ssh
```

### Drift check

The Pi's scripts are deployed by rsync, so nothing stops someone from editing them on the Pi, or from forgetting to push a change. The drift check makes that visible. It runs before every push, on its own with `--check-drift`, as part of `--status`, and in `./integrity-check.sh --drift`.

It compares SHA-256 checksums of the deploy set with what is on the Pi, and uses the `MANIFEST.sha256` written after the last verified push to tell *the repo moved on* from *the Pi copy was edited*:

| Class | Meaning | Blocks a push? |
|---|---|---|
| `same` | Identical on both sides | No |
| `behind` | The repo changed since the last push; the Pi's copy is untouched | No |
| `missing` | In the repo, not on the Pi yet | No |
| `retired` | On the Pi, dropped from the repo since the last push, untouched | No |
| `pi-changed` | Changed on the Pi since the last push | **Yes** |
| `differs` | Differs and there is no push record to compare with | **Yes** |
| `pi-only` | Only on the Pi, and not a retired file | **Yes** |

- **A blocking file is never replaced silently.** Interactive mode asks, `--quick` stops, and `--force` goes ahead. When a push goes ahead past blocking files, rsync keeps what it replaces or deletes under `backups/<UTC time>/` in the deployed folder on the Pi.
- **After a push** every file is verified by SHA-256, and only then is `MANIFEST.sha256` written. On the Pi, `cd ~/Repo/deathstar-pi-hole-setup && sha256sum -c --quiet MANIFEST.sha256` checks it again.
- **The first push to a Pi that has no `MANIFEST.sha256`** has no baseline, so every file that differs is `differs`: confirm once, or use `--force`.
- **Never pushed, compared or deleted:** caches, editor leftovers, `*.log`, `.env` files, `*.key`, `*.pem`, `fing_api_key`, `backups/` and `MANIFEST.sha256`.
- **Ignored paths are never read on the Pi.** The ignore list is sent with the check, and the Pi prunes those paths before it hashes anything. An ignored file that the SSH user cannot read, such as a root-owned `.env` with mode 600, therefore cannot make the check fail or block a push, `--force` included. A file that is *not* ignored and cannot be read still fails the check, so a partial answer is never taken for a clean one.
- **Symlinks are listed on both sides**, because rsync deploys a link as a link and `--delete` removes one. In this repository a symlink in the deploy set that points to no regular file stops the check with an error that names it: fix or remove it before deploying. On the Pi, a symlink that points to no regular file (broken, or pointing at a directory) cannot be hashed. The check names it in a warning on standard error, counts it as a file that differs, and completes; a confirmed push (or `--force`) replaces it.
- **Refuses an unsafe remote directory:** the Pi user's home directory, one of its parents, or an existing directory that has files but no `setup.sh`. A push deletes the files in that directory that the repo has dropped, so it must be the Death Star scripts folder.
- `--check-drift` exits `0` when the Pi matches, `1` when it differs or nothing is deployed, and `2` when the Pi could not be checked (for example, SSH failed).

### Configuration Files Used
- `config.json` - Master configuration
- `config_loader.sh` - Configuration loading library
- `drift_check.sh` - Drift-check library
- `.env` - Pi address and user (`DEATHSTAR_PI_HOST`, `DEATHSTAR_PI_USER`)
- `~/.ssh/` - SSH key management

### Exit Codes
- `0` - Success (also: you declined the deployment, or `--help`)
- `1` - Error: configuration, connection, SSH setup, a refused or failed sync, or the Pi's files not matching after the push
- `2` - `--check-drift` only: the Pi could not be checked
- `64` - Unknown option

---

## connect_to_pi.sh

### Purpose
Intelligent SSH connection script that provides seamless access to your Raspberry Pi with automatic connection testing, failover mechanisms, and SSH key setup.

### What It Does Exactly
1. **Configuration Loading**
   - Loads connection settings from `config.json`
   - Sets up terminal formatting and colors
   - Configures SSH connection parameters

2. **Parameter Processing**
   - Reads the Pi's address and username from `.env` or `config.json` and offers them as the defaults of its prompts
   - Takes `-h`/`--help`, `-i`/`--info` (show the connection details only) and an optional quoted command to run on the Pi; there are no positional `[user] [ip]` arguments
   - Validates format

3. **Connection Testing & Failover**
   - Tests network connectivity with ping
   - Attempts SSH connection with multiple methods
   - Resolves SSH host key conflicts automatically
   - Handles known_hosts file updates

4. **SSH Key Management**
   - Detects if SSH keys are configured
   - Automatically sets up SSH keys if missing
   - Tests passwordless authentication
   - Forces secure key-based connections

5. **Interactive SSH Session**
   - Establishes secure SSH connection
   - Provides terminal banner with connection info
   - Maintains session until user disconnects
   - Shows connection summary on exit

### System Requirements

#### Host System (Required)
- **Operating System**: Linux-based system
- **Shell**: Bash 4.0+
- **Network Tools**:
  - `ssh` client (OpenSSH)
  - `ping` for connectivity testing
  - `ssh-keygen` for key management
  - `ssh-copy-id` for key deployment
- **JSON Parser**: `jq` to read `config.json` (required; see [config_loader.sh](#config_loadersh))

#### Optional Dependencies
- **Python 3.6+** with `rich` library for enhanced terminal output
- **nc` (netcat) for advanced port testing

#### Network Requirements
- **Target Pi**: Must be network accessible
- **SSH Service**: Enabled on target Pi
- **Port Access**: SSH port 22 accessible
- **User Account**: Valid account on Pi with appropriate permissions

### Usage Examples

```bash
# Interactive connection (prompts for details)
./connect_to_pi.sh

# Run one command on the Pi (quote it)
./connect_to_pi.sh "./status.sh"
./connect_to_pi.sh "docker ps"

# Show the connection details only
./connect_to_pi.sh --info
```

### Features
- **Automatic Failover**: Multiple connection methods
- **Host Key Management**: Resolves SSH conflicts automatically
- **Security Enforcement**: SSH keys required for connections

### Exit Codes
- `0` - Success: Connected and disconnected normally
- `1` - Error: Connection failed or SSH issues

---

## integrity-check.sh

### Purpose
Pre-deployment validation for the whole repository. It checks the shell scripts for syntax and structure problems, runs ShellCheck with the same options as the VS Code extension, and validates what the Pi setup installs and what `push_to_pi.sh` deploys: the shipped Unbound and compose configuration, the pinned container versions, the secret-file rules and the deploy set. It also runs the unit tests in `tests/`. It runs **offline and read-only** by default (the tests work in their own scratch directories); two optional flags add network checks (still read-only).

### What It Does Exactly
1. **Script structure validation**
   - Trap statements, unmatched delimiters, function boundaries and statement integrity
   - Syntax check of every script (`bash -n`)
   - Runs on the scripts listed in `config.json` (`deployment.validation.host_scripts` and `pi_scripts`): the host scripts including `drift_check.sh`, the four Pi scripts, `pi-audit.sh`, the `lib/` libraries (`security_stack.sh`, `stack_hardening.sh`, `stack_versions.sh`, `stack_migration.sh`, `system_hardening.sh`), the Suricata rotation script and the ntopng `entrypoint.sh`

2. **ShellCheck integration**
   - `shellcheck --check-sourced --enable=all --severity=style`, the options of the VS Code ShellCheck extension
   - Reports counts by severity and examples for each script. The recursive scan covers every `*.sh` in the repository, `tests/` included

3. **Security stack configuration** (category *Security Stack*)
   - The shipped Unbound config is `unbound/custom.conf.d/deathstar.conf`: it listens on 5335, carries only our settings, and has `tcp-idle-timeout` with a comment naming the unit (milliseconds) and `incoming-num-tcp: 100`
   - It passes `unbound-checkconf`, through the pinned image (the same mounts a recreate loads) when Docker is usable, otherwise through the host's `unbound-checkconf` against a wrapper config; skipped with a warning when neither exists
   - `docker-compose.security.yml` renders with `docker compose config` and defines the five services (skipped with a warning without Docker Compose)
   - ntopng is built locally (`build:` and `pull_policy: never`) and no script ever pulls it
   - No private key or key file (`fing_api_key`, `*.key`, `*.pem`, or a `BEGIN ... PRIVATE KEY` block) is among the files git would add. File contents are never printed.
   - No personal email address or real network address is in the repository (the Pi's tailnet address that the template already exposes, in the files that name it, is the one allowed exception)
   - No script writes a sudoers rule or passes a password to `sudo`, and none creates a firewall rule for port 3000 (`tests/` is excluded: its fixtures contain that text on purpose)

4. **Container versions** (category *Container Versions*)
   - The tags in `docker-compose.security.yml` match the one version list, `DS_STACK_IMAGES` in `lib/stack_versions.sh`. The template is static YAML, so this test is what stops the two from drifting; it names the line that is out of step
   - No `:latest` tag for a service in the version table (the digest-pinned speedtest exporter and the Fing agent are the named exceptions)
   - Every image tag written anywhere in the repository (scripts and docs) is the pinned one
   - The abandoned Unbound image (the one this repo replaced) is named only in the files the migration and rollback need
   - Unbound's healthcheck is a `CMD` that runs `drill` (never `CMD-SHELL`: the image has no shell), and its arguments are in the order the image accepts (`-p 5335 @127.0.0.1`)
   - Every template service has log limits (json-file, `max-size: "10m"`, `max-file: "3"`), written out per service because the renderer copies services, not a top-level anchor

5. **Unit tests** (category *Unit Tests*)
   - Runs every `tests/*-tests.sh` side by side and reads the result line each prints. A failed or timed-out suite fails the category, and a suite that skipped a check because a tool is missing on this machine is a warning
   - `--skip-tests` leaves the category out (the suites add about half a minute)

6. **Deploy set and drift logic** (category *Deploy Set*)
   - Lists what `push_to_pi.sh` deploys and compares it with `deployment.rsync.files_to_sync` and `validation.required_files` in `config.json` (a listed file that is not deployed is an error; a deployed file that is not listed is a warning)
   - Runs a self-test of the drift logic on a made-up comparison, including the ignore list that keeps secrets off the Pi

7. **Optional network checks** (off by default)
   - `--urls` - requests only the headers of the pinned ntopng packages to check that they can still be downloaded. A `.deb` committed under `stack/internet-monitoring/ntopng/` counts as shipped. Run it from a machine with internet access.
   - `--drift` - compares the scripts on the Pi with this repository over read-only SSH (see [Drift check](#drift-check)). It needs `DEATHSTAR_PI_HOST` and `DEATHSTAR_PI_USER` in `.env`; without them it only warns and makes no SSH connection.

### System Requirements

#### Host System (Required)
- **Operating System**: Linux-based system
- **Shell**: Bash 4.0+
- **Core Tools**:
  - `bash` with associative arrays support
  - `find` and `grep` for file analysis
  - `git` (the secret-file check scans the files git would add; without git it scans every file)
  - `jq` for the `config.json` comparisons

#### Optional Tools (Enhanced Features)
- **ShellCheck**: For comprehensive script analysis
  - Installation: `sudo apt install shellcheck` or `sudo dnf install ShellCheck`
  - Provides detailed syntax and security analysis
- **`unbound-checkconf`** (package `unbound`) to validate the shipped Unbound config when Docker cannot run the pinned image
- **Docker with the Compose plugin** to render `docker-compose.security.yml`, and to run `unbound-checkconf` from the pinned `klutchell/unbound` image when that image is already present (the check never pulls it). A few unit tests that exercise Docker are skipped, with a warning, without it
- **`python3`**: the unit tests read JSON with it, and the `daemon.json` merge they exercise runs on it
- **`curl`** for `--urls`; **`ssh`** and `sha256sum` (or `shasum`) for `--drift`
- **Python 3.6+** with `rich`: For enhanced visual output

A missing optional tool turns its check into a warning ("skipped"); it is never a failure.

#### Analysis Capabilities
- **File System**: Read access to all project files
- **Network**: Only with `--urls` or `--drift`
- **Processing**: Can handle large scripts (2000+ lines)

### Validation Categories

| Category | Needs the network? | What it checks |
|---|---|---|
| Trap Statement, Delimiter Matching, Function Boundary, Statement Integrity | No | Structural problems in the scripts |
| Enhanced Syntax | No | `bash -n` on each script |
| ShellCheck, All Shell Scripts, VS Code ShellCheck | No | ShellCheck with `--check-sourced --enable=all --severity=style` |
| Security Stack | No | Unbound values and `unbound-checkconf`, the security compose file, ntopng built locally and never pulled, no private keys or key files, no personal address, no sudoers automation, no firewall rule for port 3000 |
| Container Versions | No | The template's tags against the one version list, no `:latest` for a pinned service, no stray tag, the replaced Unbound image only where the migration needs it, Unbound's `CMD` healthcheck and `drill` order, log limits on every service |
| Unit Tests | No | Every `tests/*-tests.sh` suite: the migration rewriter, the Unbound swap, the firewall preservation, system hardening, Suricata upkeep, the login guard, `setup.sh` and `remove.sh` pieces, and the audit |
| Deploy Set | No | `config.json` file lists against the real deploy set; self-test of the drift logic |
| ntopng Package URLs | `--urls` | The pinned ntopng packages for Debian 13 (trixie, arm64) can still be downloaded, or are committed |
| Pi Drift | `--drift` | The Pi's scripts match this repository (read-only SSH) |

### Usage Examples

```bash
# Full offline check (includes the unit tests in tests/, about half a minute)
./integrity-check.sh

# The same checks without the unit tests
./integrity-check.sh --skip-tests

# Run one test suite on its own (a header per section, any failure, and a final "N passed, M failed" line)
bash tests/migration-tests.sh

# Also check that the pinned ntopng packages can still be downloaded
./integrity-check.sh --urls

# Also compare the scripts on the Pi with this repository (read-only)
./integrity-check.sh --drift

# Both of the above
./integrity-check.sh --online

# Show the options
./integrity-check.sh --help
```

It refuses to run as root and must be started from the repository root.

### Output Format
- **Summary Statistics**: Pass, warning and failed *categories* and a success rate (individual findings, such as ShellCheck issues, are counted inside their category)
- **Failed Checks and Warnings**: The list of what needs attention
- **Script Status Table**: One row per script
- **Visual Progress**: Rich terminal output when the `rich` library is installed, plain text otherwise

### Exit Codes
- `0` - The run completed. **The status does not reflect the results**; read the summary
- `1` - Refused to run as root
- `64` - Unknown option

---

## drift_check.sh

### Purpose
A library that is sourced by `push_to_pi.sh` and `integrity-check.sh`. It tells whether the scripts on the Pi still match this repository by comparing SHA-256 checksums of the deploy set, and separates "the repo moved on" from "the Pi copy was edited" with the `MANIFEST.sha256` file that a verified push writes on the Pi. It prints nothing by itself and is not deployed to the Pi.

### What It Provides
- The deploy set: everything under `deathstar-pi-hole-setup/` plus `LICENSE`, minus the ignored names (caches, editor leftovers, `*.log`, `.env` files, `*.key`, `*.pem`, `fing_api_key`, and at the top `backups/` and `MANIFEST.sha256`)
- A read-only snapshot of the Pi's files over SSH, and the classification of each file (`same`, `behind`, `missing`, `retired`, `pi-changed`, `differs`, `pi-only`; see [Drift check](#drift-check))
- A safety check that refuses to mirror into the Pi user's home directory, a parent of it, or a directory that does not look like the Death Star scripts
- `drift_write_manifest`, the only function that writes to the Pi: it uploads `MANIFEST.sha256` under a temporary name and renames it, so a cut connection never leaves a half-written record

---

## config_loader.sh

### Purpose
Shared configuration loading library that provides centralized configuration management for all Death Star Pi scripts.

### What It Does Exactly
1. **JSON Configuration Loading**
   - Parses master `config.json` file
   - Provides fallback defaults for missing values
   - Handles configuration hierarchy and inheritance
   - Supports environment-specific overrides

2. **Dynamic Variable Setting**
   - Sets global variables from configuration
   - Provides configuration accessor functions
   - Handles data type conversion (strings, numbers, booleans, arrays)
   - Manages configuration validation

3. **Environment Handling**
   - Loads appropriate configuration sections
   - Handles path translations between environments
   - Provides environment-specific defaults

4. **Error Handling**
   - Graceful fallback when config files missing
   - Validation of configuration values
   - Error reporting for invalid configurations
   - Safe defaults for critical settings

### System Requirements

#### Core Requirements
- **Shell**: Bash 4.0+ with associative arrays
- **Tools**: `jq` for JSON parsing (**required**; install it first)
- **Files**: Read access to `config.json`

#### Dependency Notes
- **jq**: Required, not optional; install it first (`sudo apt install jq` or `sudo dnf install jq`). `push_to_pi.sh`, `connect_to_pi.sh` and `integrity-check.sh` all load this library, and without `jq` it prints `Error: jq is required for configuration parsing but not installed.` and cannot read `config.json`
- **python3**: Not used by this loader. There is no `python3` or `grep`/`sed` fallback on the host; the `grep`/`sed` fallback exists only in the Pi-side `deathstar-pi-hole-setup/lib/config_loader.sh`

### Configuration Structure

#### Network Settings
```json
{
  "network": {
    "pi": {
      "default_ip": "<your-pi-ip>",
      "default_user": "",
      "ssh": { "connect_timeout": 5 }
    }
  }
}
```

#### Deployment Settings
```json
{
  "deployment": {
    "rsync": {
      "options": ["-avz", "--progress"],
      "files_to_sync": ["LICENSE", "deathstar-pi-hole-setup/setup.sh", "..."],
      "exclude_patterns": ["integrity-check*", "drift_check*", "..."]
    }
  }
}
```

`files_to_sync` lists the deploy set (see [Drift check](#drift-check)); `integrity-check.sh` compares it with the files that are really deployed. The host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `integrity-check.sh`, `drift_check.sh`) are in `exclude_patterns` because they never go to the Pi.

#### Display Settings
```json
{
  "display": {
    "colors": { "red": "\\033[0;31m" },
    "rich_formatting": { "enabled": true }
  }
}
```

### Functions Provided

#### Core Functions
- `init_config()` - Load every section in one call; takes `username`, `target` and `local_dir`, and loads the banners only when all three are given
- `load_config()` - Read one value by jq path with an optional default, for example `load_config '.network.pi.default_ip' 'fallback'`
- `load_config_array()` - Read an array by jq path, one element per line
- `validate_config()` - Check that `config.json` exists, is valid JSON and that `jq` is installed
- `show_config()` - Print the current configuration values (for debugging)

#### Section Loaders
- `load_network_config()` - Pi address, SSH timeout and retry settings; applies the `.env` overrides
- `load_directory_config()` - Local and remote paths, with the Pi username substituted
- `load_deployment_config()` - rsync options and the expected file count
- `load_color_config()` - Terminal colors
- `load_display_config()` - Rich formatting switches
- `load_banner_config()` - Banner titles and subtitles
- `load_security_config()` - SSH batch mode, target validation, overwrite confirmation and script permissions

#### File Lists
- `get_files_to_sync()` - The deploy set, from `deployment.rsync.files_to_sync`
- `get_validation_files()` - One validation list: `host_scripts`, `pi_scripts` or `required_files`

#### Helper Functions
- `check_jq_available()` - Succeeds when `jq` is installed; otherwise prints the "jq is required" error and fails
- `check_config_file()` - Succeeds when `config.json` exists; otherwise prints an error and fails
- `load_local_overrides()` - Reads `DEATHSTAR_PI_HOST` and `DEATHSTAR_PI_USER` from the git-ignored `.env` (parsed, never sourced)

### Usage in Other Scripts

```bash
# Source the configuration loader
source "${SCRIPT_DIR}/config_loader.sh"

# Initialize with defaults
init_config "" "" ""

# Read values from config.json (jq path, optional default)
PI_IP=$(load_config '.network.pi.default_ip')
SSH_TIMEOUT=$(load_config '.network.pi.ssh.connect_timeout' '5')
```

### Error Handling
- **Missing Files**: Provides safe defaults
- **Invalid JSON**: Falls back to hardcoded values
- **Missing Keys**: Returns default values
- **Type Conversion**: Handles string/number conversion safely

---

## Configuration Files

### config.json
Master configuration file containing all system settings:

#### Key Sections
- **Project**: Metadata and version information
- **Network**: Pi connection and SSH settings
- **Directories**: Local and remote path configuration
- **Deployment**: Rsync options, the deploy set (`files_to_sync`, `exclude_patterns`) and the file lists `integrity-check.sh` validates (`required_files`, `host_scripts`, `pi_scripts`)
- **Display**: Colors and formatting preferences
- **Security**: SSH and permission settings
- **Features**: Feature toggles and capabilities

### Configuration Hierarchy
1. **Environment variables** (highest priority)
2. **config.json settings**
3. **Script defaults** (lowest priority)

---

## Common Issues & Solutions

### SSH Connection Problems
**Issue**: "Permission denied" or "Connection refused"
**Solution**: 
1. Run `./connect_to_pi.sh` to setup SSH keys
2. Verify Pi SSH service: `sudo systemctl status ssh`
3. Check network connectivity: `ping [pi-ip]`

### File Transfer Failures
**Issue**: Rsync fails or times out
**Solution**:
1. Run `./integrity-check.sh` first
2. Verify disk space on Pi: `df -h`
3. Check network stability

### Configuration Errors
**Issue**: Scripts fail to load configuration
**Solution**:
1. Validate JSON: `jq . config.json`
2. Check file permissions: `ls -la config.json`
3. Restore from backup or regenerate

### Dependency Missing
**Issue**: "Command not found" errors
**Solution**:
1. Install required tools: `sudo apt install ssh rsync`
2. Check PATH environment variable
3. Verify tool versions meet requirements

### The Pi's Scripts Differ From the Repository
**Issue**: `./push_to_pi.sh` stops with "this push would overwrite changes made on the Pi", or `--check-drift` exits `1`
**Solution**:
1. Run `./push_to_pi.sh --check-drift` to see which files differ and why
2. Look at a Pi-side file: `ssh <user>@<pi> cat ~/Repo/deathstar-pi-hole-setup/<file>`
3. If the Pi's edit is worth keeping, copy it into this repository first. Otherwise push with `./push_to_pi.sh --force`; the Pi's copies are kept under `backups/` on the Pi
4. The first push to a Pi that has no `MANIFEST.sha256` always asks once, because there is nothing to compare with

### The Integrity Check Says the Template and the Version List Disagree
**Issue**: *Container Versions* fails with "Compose template tags match the version list"
**Solution**:
1. `DS_STACK_IMAGES` in `deathstar-pi-hole-setup/lib/stack_versions.sh` is the one list of image versions. The compose template is static YAML, so its tag is written twice and this check keeps the two equal
2. The failure names the template line that is out of step. Edit that `image:` line to the version in the list, or change the list if the list is what is wrong
3. After a bump, the old tag can be added to `DS_RETIRED_IMAGES` in the same file so `./update.sh` recognises it as old and moves it forward

### A Unit Test Suite Fails
**Issue**: *Unit Tests* fails for one suite, for example `Unit tests: migration`
**Solution**:
1. Run that suite on its own: `bash tests/migration-tests.sh`. It prints the failing check (`FAIL: ...`) and a final `N passed, M failed` line
2. The suites change nothing outside their own scratch directory and use fake system commands, so they are safe to run on any machine
3. A suite that needs Docker or a tool this machine lacks names what it skipped and shows as a warning, not a failure

---

## Script Dependencies

```mermaid
graph TD
    A[push_to_pi.sh] --> D[config_loader.sh]
    B[connect_to_pi.sh] --> D[config_loader.sh]
    C[integrity-check.sh] --> D[config_loader.sh]
    A --> J[drift_check.sh]
    C --> J
    C --> T[tests/ suites]
    C --> V[lib/stack_versions.sh]
    A --> E[config.json]
    B --> E[config.json]
    C --> E[config.json]
    A --> F[SSH Tools]
    B --> F[SSH Tools]
    A --> G[rsync]
    C --> H[ShellCheck]
    All --> I[rich_helper.py]
```

---

## Best Practices

### Before Deployment
1. **Always run integrity check**: `./integrity-check.sh` (add `--urls` before relying on a fresh ntopng build; `--skip-tests` leaves out the unit tests when you are only iterating on docs or config)
2. **Verify network connectivity**: Ping your Pi first
3. **Check for drift**: `./push_to_pi.sh --check-drift` shows whether somebody edited the Pi's scripts
4. **Backup configurations**: Save current settings before changes

### During Development
1. **Test on staging Pi**: Don't test on production systems
2. **Version control**: Commit changes before deployment
3. **Monitor logs**: Check script output for warnings

### Security Considerations
1. **SSH keys only**: Never use password authentication
2. **Limited permissions**: Use non-root accounts when possible
3. **Regular updates**: Keep host tools updated
4. **Network security**: Use secure networks for deployment

---

For Pi-side script documentation, see [`../pi/README.md`](../pi/README.md).