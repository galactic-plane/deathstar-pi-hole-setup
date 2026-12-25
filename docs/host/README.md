# Host Environment Scripts Documentation

This directory documents all scripts designed to run on your **development/host machine** for managing Death Star Pi deployments.

---

## Script Overview

| Script | Purpose | Talks to the Pi? |
|--------|---------|------------------|
| [`push_to_pi.sh`](#push_to_pish) | Deploy files to Pi via rsync, with a drift check before and after | Yes (SSH, rsync) |
| [`connect_to_pi.sh`](#connect_to_pish) | SSH connection with setup | Yes (ping, SSH) |
| [`integrity-check.sh`](#integrity-checksh) | Pre-deployment validation, container versions and the unit tests | No by default; `--drift` reads the Pi over SSH, `--urls` fetches package headers |
| [`drift_check.sh`](#drift_checksh) | Drift-check library used by `push_to_pi.sh` and `integrity-check.sh` | Library |
| [`config_loader.sh`](#config_loadersh) | Configuration library | Library |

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
   - Reads the Pi's address and username from `.env` (`DEATHSTAR_PI_HOST`, `DEATHSTAR_PI_USER`; copy `.env.example`) and offers them as the defaults of its prompts: it asks for both every time, and Enter accepts the default. The address falls back to `config.json` (`network.pi.default_ip`), which ships with the owner's own lab address, so put yours in `.env`; the username has no `config.json` fallback
   - Stops (exit status 1) before it asks anything when no address is configured anywhere (the check is there, but the shipped default keeps it from firing), and again when the username is still blank after the prompt
   - There are no positional `[user] [ip]` arguments (a non-option argument is ignored); the options are listed under [Usage Examples](#usage-examples)
   - Rejects an unknown option (exit status 64) before it touches the Pi
   - Checks that the username looks like a Linux username (`^[a-z_][a-z0-9_-]*$`), which catches an IP address typed at the username prompt

3. **SSH Key Management**
   - Detects existing SSH keys (Ed25519, then RSA, then ECDSA)
   - Generates an Ed25519 key pair **with no passphrase** (`-N ""`) if none exists; make your own key first if you want a passphrase
   - Copies a key to the Pi with `ssh-copy-id` (your agent's keys, else your newest `~/.ssh/id*.pub`; the Pi's password may be asked twice; up to 3 tries), then exits `0` without deploying: run it again
   - Tests key login with `BatchMode=yes`, which never falls back to a password
   - Requires key login: it stops when a key cannot be installed. The `--quick`, `--ssh`, `--status` and `--check-drift` modes skip this step, so `ssh` may ask for the password. It does not switch password login off on the Pi; that stays your decision

4. **Connection Testing**
   - Validates network connectivity to Pi
   - Tests SSH service availability
   - On a changed host key, explains why that can happen and offers (default yes) to remove the old one with `ssh-keygen -R`. A changed key can also mean a different device on that address, so look before you agree
   - Provides troubleshooting hints on failures

5. **File Synchronization**
   - Creates remote directory structure (`~/Repo/deathstar-pi-hole-setup/`)
   - Compares the Pi with this repository first (see [Drift check](#drift-check)); a file changed on the Pi is never replaced silently
   - Syncs the deploy set - everything under `deathstar-pi-hole-setup/` plus `LICENSE`, so `pi-audit.sh`, `lib/security_stack.sh` and the security-stack assets under `stack/internet-monitoring/` travel with the other scripts - using `rsync --checksum --delete`
   - Files dropped from the repository are removed from the Pi. Nothing is removed outside the deployed directory, and caches, logs, `.env` files, keys (including `fing_api_key`), `backups/` and `MANIFEST.sha256` are never pushed, compared or deleted
   - Host-only files (the scripts at the repository root, `tests/`, `docs/`) are not in the deploy set
   - Validates successful transfer

6. **Post-Deploy Validation**
   - Sets script permissions (`chmod 755 *.sh` on the scripts in the deployed folder; `security.file_permissions.script_permissions` in `config.json`)
   - Verifies every deployed file on the Pi by SHA-256 against this repository
   - Records the verified push in `MANIFEST.sha256` on the Pi
   - Provides deployment summary and next steps

### System Requirements

#### Host System (Required)
- **Operating System**: Anything with Bash and the tools below. The owner's own host machines are an Omarchy (Arch Linux) box and a Windows 11 machine; how Bash is provided on Windows is not covered here
- **Shell**: Bash 4.0 or newer (`mapfile -t` and `${var,,}`; the 4.4 that `integrity-check.sh` needs does not apply here)
- **Network Tools**:
  - `ssh` client (OpenSSH)
  - `rsync` with SSH support
  - `ping` for connectivity testing
  - `ssh-keygen` for key generation
  - `ssh-copy-id` for key deployment
  - `sha256sum` (or `shasum`) for the drift check's checksums
- **JSON Parser**: `jq`, to read `config.json`. Without it the script prints an error and runs on the built-in defaults plus `.env` (see [config_loader.sh](#config_loadersh)), so install it

#### Optional Dependencies
- **Python 3** with the `rich` library for formatted output (plain coloured text without it; the host scripts never install it)

#### Network Requirements
- **Pi Accessibility**: Target Pi must be reachable on network
- **SSH Service**: Pi must have SSH server enabled (`sudo systemctl enable ssh`)
- **Firewall**: Port 22 open on Pi for SSH connections
- **User Account**: Valid user account on target Pi with sudo privileges

#### Disk Space
- **Remote**: about 1 MB for the deploy set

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

Short forms: `-q` for `--quick`, `-s` for `--ssh` and `-h` for `--help`. If you give more than one mode option (`--quick`, `--ssh`, `--status`, `--check-drift`) the first one wins; `--force` can be added to any of them. An unknown option stops the script with exit status 64 before it touches the Pi.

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
- `0` - Success (also: you declined the deployment, a run that only set up your SSH key, or `--help`)
- `1` - Error: configuration, connection, SSH setup, a refused or failed sync, or the Pi's files not matching after the push
- `2` - `--check-drift` only: the Pi could not be checked
- `64` - Unknown option

---

## connect_to_pi.sh

### Purpose
Opens an SSH session on the Pi, in the folder that `push_to_pi.sh` deployed, or runs one command there. It checks first that the Pi answers a ping and accepts your SSH key, and it sets the key up if it does not yet.

### What It Does Exactly
1. **Parameter Processing**
   - Takes `-h`/`--help`, `-i`/`--info` (show the connection details only) and an optional quoted command to run on the Pi. Any other argument, even one that looks like an option, is taken as that command (with several, the last one wins). There are no positional `[user] [ip]` arguments
   - Refuses to run as root (exit status 1)

2. **Configuration Loading**
   - Reads the Pi's address and username from `.env` (`DEATHSTAR_PI_HOST`, `DEATHSTAR_PI_USER`) and offers them as the defaults of its prompts: it asks for the address and the user every time, and Enter accepts the default. The address falls back to `config.json` (`network.pi.default_ip`), which ships with the owner's own lab address, so put yours in `.env`; the username has no `config.json` fallback
   - Stops (exit status 1) before it asks anything when no address is configured anywhere (the check is there, but the shipped default keeps it from firing), and again when the username is still blank after the prompt
   - Checks that the username looks like a Linux username, which catches an IP address typed at the username prompt
   - `--info` stops here: it prints the connection details and the commands to run on the Pi, and makes no connection

3. **Prerequisite question**
   - Asks `Have you already run './push_to_pi.sh' to deploy the project? (y/N)`. Only `y` or `Y` goes on (`yes` does not); anything else stops the script (exit status 1) and says to push first

4. **Connection Testing**
   - One `ping` of the Pi (timeout from `network.pi.ssh.connect_timeout` in `config.json`, 5 seconds by default)
   - Tries SSH with a key (`BatchMode=yes`, so no password prompt can sneak in)
   - If that fails, looks for a changed host key; it explains the possible causes and asks (default yes) before running `ssh-keygen -R`. A changed key can also mean a different device on that address, so look before you agree

5. **SSH Key Management**
   - When key login is not working: uses an existing key (Ed25519, then RSA, then ECDSA) or generates an Ed25519 one **with no passphrase** (`-N ""`)
   - Copies a key to the Pi with `ssh-copy-id` (your agent's keys, else your newest `~/.ssh/id*.pub`; the Pi's password may be asked twice; up to 3 tries), then tests key login again
   - Requires key login: it stops when a key cannot be installed. It never falls back to a password login, and it does not switch password login off on the Pi

6. **Session**
   - Checks that the deployed folder exists on the Pi (`~/Repo/deathstar-pi-hole-setup/`) and stops with "run './push_to_pi.sh' first" if not
   - Runs your command there (`cd <folder> && <command>`), or opens an interactive shell in it
   - Reports success or failure from the exit status of that ssh

### System Requirements

#### Host System (Required)
- **Operating System**: anything with Bash and the tools below (see the note under [push_to_pi.sh](#push_to_pish))
- **Shell**: Bash 4.0 or newer (`${var^^}`)
- **Network Tools**:
  - `ssh` client (OpenSSH)
  - `ping` for connectivity testing
  - `ssh-keygen` for key management
  - `ssh-copy-id` for key deployment
- **JSON Parser**: `jq`, to read `config.json`. Without it the script prints an error and runs on the built-in defaults plus `.env` (see [config_loader.sh](#config_loadersh)), so install it

#### Optional Dependencies
- **Python 3** with the `rich` library for formatted output (plain coloured text without it; the host scripts never install it)

#### Network Requirements
- **Target Pi**: Must be network accessible (and answer ping; a Pi that drops ICMP stops this script at the first test)
- **SSH Service**: Enabled on target Pi
- **Port Access**: SSH port 22 accessible
- **User Account**: Valid account on the Pi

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

### Exit Codes
- `0` - Success: connected and disconnected normally, or `--help`, or `--info`
- `1` - Error: run as root, no Pi address configured, a blank username, the push question not answered `y`, no reachable Pi, no working key, a missing project folder, or the remote command failed

---

## integrity-check.sh

### Purpose
Pre-deployment validation for the whole repository. It checks the shell scripts for syntax and structure problems, runs ShellCheck with the same options as the VS Code extension, and validates what the Pi setup installs and what `push_to_pi.sh` deploys: the shipped Unbound and compose configuration, the pinned container versions (and the copy of them in the README), the secret-file rules and the deploy set. It also runs the unit tests in `tests/`. It runs **offline and read-only** by default (the tests work in their own scratch directories) and installs nothing; two optional flags add network checks (still read-only). **It exits 1 when any check fails**, so it can gate a deploy; warnings are listed and do not fail the run.

### What It Does Exactly
1. **Script structure validation**
   - Runs on the scripts listed in `config.json` (`deployment.validation.host_scripts` and `pi_scripts`): the host scripts including `drift_check.sh`, the five Pi scripts (`setup.sh`, `status.sh`, `update.sh`, `remove.sh` and `pi-audit.sh`), the `lib/` libraries (`security_stack.sh`, `stack_hardening.sh`, `stack_versions.sh`, `stack_migration.sh`, `system_hardening.sh`, `boot_unlock.sh`), the Suricata rotation script, the ntopng `entrypoint.sh`, the Bridge's Python files and shell scripts (`restart.sh`, `cast-volume.sh`) in `bridge/` and the gatekeeper appliance's programs (`gatekeeper/gatekeeper_api.py`, `gatekeeper/unlock/unlock_server.py`). The other libraries (`config_loader.sh`, `log_handler.sh`, `rich_installer.sh`), the host `config_loader.sh` and the scripts in `tests/` are not in those lists, so they get no structure or syntax check here; ShellCheck (below) still reads them
   - Trap statements, unmatched delimiters, function boundaries and statement integrity
   - Syntax check (`bash -n`) of each `.sh` script in those lists, and a compile check by `python3` of each `.py` file in them (`lib/rich_helper.py`, the Bridge's `.py` files and the gatekeeper's two; it writes no `__pycache__`, and is a warning when `python3` does not run)

2. **ShellCheck integration**
   - `shellcheck --check-sourced --enable=all --severity=style`, the options of the VS Code ShellCheck extension
   - Reports counts by severity and examples for each script. The recursive scan covers every `*.sh` in the repository, `tests/` included
   - ShellCheck is only looked for: when it is missing the three ShellCheck categories say so and are skipped (a warning). The script never installs it, because that would need `sudo`
   - Two library files, `deathstar-pi-hole-setup/lib/config_loader.sh` and `lib/log_handler.sh`, and the imported `bridge/restart.sh` and `bridge/cast-volume.sh` (kept byte for byte) still have findings under these options. They are reported as warnings and are not fixed here

3. **Security stack configuration** (category *Security Stack*)
   - The shipped Unbound config is `unbound/custom.conf.d/deathstar.conf`: it listens on 5335, carries only our settings, and has `tcp-idle-timeout` with a comment naming the unit (milliseconds) and `incoming-num-tcp: 100`
   - It passes `unbound-checkconf`, through the pinned image (the same mounts a recreate loads) when Docker is usable, otherwise through the host's `unbound-checkconf` against a wrapper config; skipped with a warning when neither exists
   - `docker-compose.security.yml` renders with `docker compose config` and defines the five services (skipped with a warning without Docker Compose)
   - ntopng is built locally (`build:` and `pull_policy: never`) and no script ever pulls it
   - No key, certificate, `.env`, credential or database file, `known_hosts`, Bridge or unlock-page `local_config.json`, `gatekeeper/token`, private key block, token or literal password is among the files git would add (the sudoers tag `NOPASSWD:` alone is not read as a password, nor is an anchored regular expression that checks a token's shape, such as the Bridge's `_ANNOUNCE_TOKEN_RE`). File contents are never printed.
   - No personal email address, Tailscale name or real network address is in the repository. Placeholders, the documentation ranges, public resolvers, common router addresses and the two addresses that were already public before this check existed (the lab address in `config.json`, and the ntfy bind default in the files that already named it) are the exceptions, as are the tailnet ranges in the gatekeeper API's source check (in that file only); any other address is a failure
   - No script writes a sudoers rule or passes a password to `sudo`, and none creates a firewall rule for port 3000 (`tests/` is excluded: its fixtures contain that text on purpose)

4. **Container versions** (category *Container Versions*)
   - The tags in `docker-compose.security.yml` match the one version list, `DS_STACK_IMAGES` in `lib/stack_versions.sh`. The template is static YAML, so this test is what stops the two from drifting; it names the line that is out of step
   - The pinned-image table in the main README is the one `ds_stack_markdown_table` prints (between its two marker comments). A bumped version that the README does not show fails the check and prints the command that regenerates the table
   - No `:latest` tag for a service in the version table (the digest-pinned speedtest exporter and the Fing agent are the named exceptions)
   - Every image tag written anywhere in the shipped files (everything except `tests/` and this script) is the pinned one
   - The abandoned Unbound image (the one this repo replaced) is named only where the migration and the rollback need it, and in the README and the Pi documentation
   - Unbound's healthcheck is a `CMD` that runs `drill` (never `CMD-SHELL`: the image has no shell), and its arguments are in the order the image accepts (`-p 5335 @127.0.0.1`); no shipped file writes the reverse order
   - Every template service has log limits (json-file, `max-size: "10m"`, `max-file: "3"`), written out per service because the renderer copies services, not a top-level anchor. A commented-out limit does not count
   - The Pi scripts install Ansible and PADD only at the versions `lib/stack_versions.sh` pins (no PADD from a branch, no `pip install ansible` without its version, no `ansible-galaxy --upgrade`)

5. **Unit tests** (category *Unit Tests*)
   - Runs every `tests/*-tests.sh` side by side and reads the result line each prints. A failed suite, or one that runs longer than 600 seconds (when `timeout` is installed), fails the category, and a suite that skipped a check because a tool is missing on this machine is a warning
   - That includes `tests/integrity-tests.sh`, which runs this script against drifted copies of the repository and checks that it fails them (as a normal user: those checks are skipped when you run it as root)
   - `--skip-tests` leaves the category out, and the report then says the tests were left out. The suites take a few minutes (about five to six on a two-core machine, where the `swap` suite, which runs real Docker Compose when it is installed, is the slowest)
   - What the suites do not cover: the host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh` and `config_loader.sh`) have no suite of their own, and nothing tests `--drift` against a Pi. The drift logic gets the self-test described under *Deploy Set*. The Pi-side `status.sh` has a focused suite; `setup.sh`, `update.sh`, `remove.sh` and `pi-audit.sh` are tested only where the table in the main README's [Tests](../../README.md#tests) section says so

6. **Deploy set and drift logic** (category *Deploy Set*)
   - Lists what `push_to_pi.sh` deploys and compares it with `deployment.rsync.files_to_sync` and `validation.required_files` in `config.json` (a listed file that is not deployed is an error; a deployed file that is not listed is a warning)
   - Runs a self-test of the drift logic on a made-up comparison, including the ignore list that keeps secrets off the Pi

7. **Optional network checks** (off by default)
   - `--urls` - requests only the headers of the pinned ntopng packages to check that they can still be downloaded. A `.deb` committed under `stack/internet-monitoring/ntopng/` counts as shipped. Run it from a machine with internet access.
   - `--drift` - compares the scripts on the Pi with this repository over read-only SSH (see [Drift check](#drift-check)), by key only: it never asks for a password. It connects to the address in `.env` (`DEATHSTAR_PI_HOST`) or, when `.env` has none, to the `config.json` default, which is the owner's lab address, so set yours. The user is `DEATHSTAR_PI_USER` from `.env` (one exported in your shell counts when `.env` has no such line). Only when the user or the address ends up empty does it warn and make no SSH connection; with a user but no address in `.env` it aims at the `config.json` default, which is rarely your Pi

### System Requirements

#### Host System (Required)
- **Operating System**: anything with Bash and the tools below (see the note under [push_to_pi.sh](#push_to_pish))
- **Shell**: Bash 4.4 or newer (`mapfile -d` and associative arrays)
- **Core Tools**:
  - `find` and `grep` for file analysis
  - `git` (the secret-file check scans the files git would add; without git it scans every file)
  - `jq` for the `config.json` comparisons (without it they warn "not compared" and the script runs on its built-in script list; the `integrity` unit suite is skipped and the `remove` and `setup` suites skip their jq-dependent assertions)

#### Optional Tools (Enhanced Features)
- **ShellCheck**: for the script analysis. When it is missing, the checks that need it are skipped with a warning and nothing is installed
  - Installation, if you want it: `sudo apt install shellcheck`, `sudo dnf install ShellCheck` or `sudo pacman -S shellcheck`
- **`unbound-checkconf`** (package `unbound`) to validate the shipped Unbound config when Docker cannot run the pinned image
- **Docker with the Compose plugin** to render `docker-compose.security.yml`, and to run `unbound-checkconf` from the pinned `klutchell/unbound` image when that image is already present (the check never pulls it). A few unit tests that exercise Docker are skipped, with a warning, without it
- **`python3`**: compiles `lib/rich_helper.py` in the syntax check; the unit tests read JSON with it, and the `daemon.json` merge they exercise runs on it (the Pi's own scripts use it for that merge too)
- **`curl`** for `--urls`; **`ssh`** and `sha256sum` (or `shasum`) for `--drift`
- **`openssl`**: the Bridge suite makes a throwaway certificate with it for its HTTPS check (skipped without it)
- **Python 3** with `rich`: formatted output

A missing optional tool turns its check into a warning ("skipped"); it is never a failure, except for `python3`, which the unit tests need.

#### Analysis Capabilities
- **File System**: Read access to all project files
- **Network**: Only with `--urls` or `--drift`

### Validation Categories

| Category | Needs the network? | What it checks |
|---|---|---|
| Trap Statement, Delimiter Matching, Function Boundary, Statement Integrity | No | Structural problems in the scripts (including lines of more than 200 characters, which usually mean merged content) |
| Enhanced Syntax | No | `bash -n` on each shell script, a `python3` compile check of each `.py` file |
| ShellCheck, All Shell Scripts, VS Code ShellCheck | No | ShellCheck with `--check-sourced --enable=all --severity=style` (skipped with a warning without ShellCheck) |
| Security Stack | No | Unbound values and `unbound-checkconf`, the security compose file, ntopng built locally and never pulled, no private keys or key files, no personal address, no sudoers automation, no firewall rule for port 3000 |
| Container Versions | No | The template's tags and the README's pinned-image table against the one version list, no `:latest` for a pinned service, no stray tag, the replaced Unbound image only where it is needed, Unbound's `CMD` healthcheck and `drill` order, log limits on every service, Ansible and PADD installed only at their pins |
| Unit Tests | No | Every `tests/*-tests.sh` suite: the migration rewriter, the Unbound swap and the rollback images, the firewall preservation, system hardening (the image scan's cron jobs included), Suricata upkeep, the login guard, `setup.sh` and `remove.sh` pieces, `status.sh`, the audit, the Bridge's Cleanup, Versions tab, image monitor, model calls, announcements, Cast and HTTPS handshake, the gatekeeper API with the Bridge's tab for it, its unlock page and the appliance check, the unlock guard of an encrypted root, and this script itself |
| Deploy Set | No | `config.json` file lists against the real deploy set; self-test of the drift logic |
| ntopng Package URLs | `--urls` | The pinned ntopng packages for Debian 13 (trixie, arm64) can still be downloaded, or are committed |
| Pi Drift | `--drift` | The Pi's scripts match this repository (read-only SSH) |

### Usage Examples

```bash
# Full offline check (includes the unit tests in tests/, which take a few minutes)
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
- **Overall status**, which follows the exit status and what the run left out, so it never sounds surer than the run was:
  - `NEEDS ATTENTION` when any check failed (exit status 1)
  - `GOOD` when none failed (exit status 0) but there are warnings (a check that could not run here, such as ShellCheck or Docker Compose being missing, is a warning, never a pass) or `--skip-tests` left the unit tests out. The status then lists what was not verified
  - `EXCELLENT` only when nothing failed and nothing was left out
- **Failed Checks and Warnings**: The list of what needs attention
- **Script Status Table**: One row per file in `config.json`'s `host_scripts` and `pi_scripts` lists, by file name. A failed or warned check marks a row, whatever its extension, when the check's name holds that file name. The `.py` row is marked by its existence and compile check only; the structure and ShellCheck checks are for `.sh` files
- **Last line**: `Integrity check FAILED: N check(s) failed (exit status 1)`, or, for a pass with warnings or skipped tests, "finished with no failed check (exit status 0), but it was not a clean pass", or `Enhanced integrity check completed!` only for a clean pass
- **Visual Progress**: Rich terminal output when the `rich` library is installed, plain text otherwise

### Exit Codes
- `0` - No check failed (warnings do not fail the run; read the summary for them). It does not mean everything was checked: see the overall status above
- `1` - At least one check failed, or it was run as root or from the wrong directory
- `64` - Unknown option

The exit status follows the failed checks, so `./integrity-check.sh && ./push_to_pi.sh` deploys only a clean repository. The summary's success rate counts categories; the exit status counts failures, so a category the summary does not recognise can never turn a failure into a pass.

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
Shared configuration library for the host scripts (`push_to_pi.sh`, `connect_to_pi.sh`, `integrity-check.sh`). It reads `config.json` with `jq` and falls back to built-in defaults for anything it cannot read. The Pi has its own, separate `deathstar-pi-hole-setup/lib/config_loader.sh`.

### What It Does Exactly
1. **JSON Configuration Loading**
   - Reads `config.json` (next to the script) value by value with `jq`, each with a default for a missing or null key
   - Reads the Pi's address and user from the git-ignored `.env` (see [Configuration Hierarchy](#configuration-hierarchy)); the file is parsed line by line, never sourced

2. **Variable Setting**
   - `init_config` loads every section (colours, network, directories, deployment, display, security, and the banners when it is given a user, a target and a directory) and exports the results as shell variables such as `PI_IP`, `SSH_TIMEOUT`, `REMOTE_BASE_PATH` and `RSYNC_OPTIONS`
   - Replaces `{user}` in the remote path, and `{user}`, `{target}` and `{local_dir}` in the banner subtitles

3. **When something is missing**
   - A missing `config.json` or `jq` makes the section loaders print an error, use built-in defaults and return 1; the calling scripts carry on with those defaults and the `.env` values
   - A missing key returns its default

### System Requirements

#### Core Requirements
- **Shell**: Bash 4.0+
- **Tools**: `jq` for JSON parsing (install it first; it is not enforced, see the next section for what happens without it)
- **Files**: Read access to `config.json`

#### Dependency Notes
- **jq**: Needed to read host `config.json`, so install it first (`sudo apt install jq`, `sudo dnf install jq` or `sudo pacman -S jq`). The host scripts do not stop: without `jq`, the loader prints `Error: jq is required for configuration parsing but not installed.` and returns failure while the calling scripts continue with built-in defaults and `.env` values. The Pi-side loader is separate and also requires `jq`; without it, or without its `lib/config.json`, it prints an explicit error and returns failure, and the Pi scripts that load it stop with exit code `1` instead of running on empty settings (see [docs/pi](../pi/README.md#common-system-requirements)).
- **python3**: Not used by this loader. There is no `python3` or `grep`/`sed` fallback on the host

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

`default_ip` is the address the prompts offer when `.env` has none (the `config.json` in this repository carries the owner's lab address there; the loader's own built-in default is the same). `default_user` is read by no script: the username comes from `.env` (`DEATHSTAR_PI_USER`) or a prompt. `connect_timeout` is how long the ping and the SSH attempts wait.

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

`options` are the rsync options `push_to_pi.sh` uses. `files_to_sync` does **not** decide what is deployed: the deploy set is computed from the tree (see [Drift check](#drift-check) and `drift_check.sh`), and `integrity-check.sh` compares this list with that set so that a new Pi-side file does not go unlisted. `exclude_patterns` is read by no script.

#### Display Settings
```json
{
  "display": {
    "colors": { "red": "\\033[0;31m" },
    "rich_formatting": { "enabled": true }
  }
}
```

The colours are used; `rich_formatting` is loaded but changes nothing.

### Functions Provided

#### Core Functions
- `init_config()` - Load every section in one call; takes `username`, `target` and `local_dir`, and loads the banners only when all three are given
- `load_config()` - Read one value by jq path with an optional default, for example `load_config '.network.pi.default_ip' 'fallback'`
- `load_config_array()` - Read an array by jq path, one element per line
- `validate_config()` - Check that `config.json` exists, is valid JSON and that `jq` is installed (for use by hand; no script calls it)
- `show_config()` - Print the current configuration values, for debugging (also not called by a script)

#### Section Loaders
- `load_network_config()` - Pi address, SSH timeout and retry settings; applies the `.env` overrides
- `load_directory_config()` - Local and remote paths, with the Pi username substituted
- `load_deployment_config()` - rsync options and the expected file count
- `load_color_config()` - Terminal colors
- `load_display_config()` - Rich formatting switches
- `load_banner_config()` - Banner titles and subtitles
- `load_security_config()` - SSH batch mode, target validation, overwrite confirmation and script permissions (of these only the script permissions change what `push_to_pi.sh` does)

#### File Lists
- `get_files_to_sync()` - The `deployment.rsync.files_to_sync` list (no script calls it; the deploy set comes from the tree)
- `get_validation_files()` - One validation list: `host_scripts`, `pi_scripts` or `required_files` (`integrity-check.sh` uses the first two)

#### Helper Functions
- `check_jq_available()` - Succeeds when `jq` is installed; otherwise prints the "jq is required" error and fails
- `check_config_file()` - Succeeds when `config.json` exists; otherwise prints an error and fails
- `load_local_overrides()` - Reads `DEATHSTAR_PI_HOST` and `DEATHSTAR_PI_USER` from the git-ignored `.env` (parsed, never sourced). Nothing else is read from it

### Usage in Other Scripts

```bash
# Source the configuration loader
source "${SCRIPT_DIR}/config_loader.sh"

# Initialize with defaults; this sets $PI_IP (DEATHSTAR_PI_HOST from .env wins over config.json)
init_config "" "" ""

# Read values from config.json (jq path, optional default)
SSH_TIMEOUT=$(load_config '.network.pi.ssh.connect_timeout' '5')
```

### Error Handling
- **Missing `config.json` or `jq`**: the section loaders print an error, use built-in defaults and return 1; the scripts carry on
- **Invalid JSON**: `jq` fails quietly and every key falls back to its default
- **Missing keys**: the default passed to `load_config` is returned (a value of `null`, `false` or an empty string counts as missing)
- Every value comes back as a string (`jq -r`); there is no type conversion

---

## Configuration Files

### config.json
Master configuration file. Only some of it is read (the table in the [main README](../../README.md#host-side-configjson) lists which keys); the rest is descriptive and changing it does nothing:

#### Key Sections
- **Project**: Metadata and version information (not read)
- **Network**: Pi address and SSH timeout (read); `default_user`, the retry settings and the SSH option keys (not read)
- **Directories**: The remote base path (used); the other local and remote paths are not used by any script
- **Deployment**: Rsync options, and the file lists `integrity-check.sh` validates (`host_scripts`, `pi_scripts`) or compares with the real deploy set (`files_to_sync`, `required_files`). `exclude_patterns` is not read
- **Display**: Colours and banner texts (read); the Rich table and header styles (not read)
- **Security**: `file_permissions.script_permissions` (read); the other keys are loaded but change nothing
- **Integrity check, Features**: not read. That includes `integrity_check.shellcheck.auto_install`, which is `false` because `integrity-check.sh` never installs anything

### Configuration Hierarchy
1. **`.env`** (git-ignored; copy `.env.example`): `DEATHSTAR_PI_HOST` replaces the address, `DEATHSTAR_PI_USER` sets the username. These are the only two keys read from it. A `DEATHSTAR_PI_HOST` exported in your shell is **not** read; `DEATHSTAR_PI_USER` exported in your shell is used when `.env` has no such line
2. **`config.json`**
3. **Built-in defaults** in `config_loader.sh`, for a key that is missing and for everything when `jq` or `config.json` is missing

---

## Common Issues & Solutions

### SSH Connection Problems
**Issue**: "Permission denied" or "Connection refused"
**Solution**: 
1. Run `./connect_to_pi.sh` to setup SSH keys
2. Verify Pi SSH service: `sudo systemctl status ssh`
3. Check network connectivity: `ping <pi-address>`
4. Check that the address the prompt offered is yours: the `config.json` default is the owner's lab address, so set `DEATHSTAR_PI_HOST` in `.env`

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
3. Restore it from git: `git checkout -- config.json`

### Dependency Missing
**Issue**: "Command not found" errors
**Solution**:
1. Install the tool: `jq`, `rsync` and the OpenSSH client are the ones the scripts need (for example `sudo apt install jq rsync openssh-client`)
2. Check PATH environment variable
3. `./integrity-check.sh` names the optional tools it skipped a check for

### The Pi's Scripts Differ From the Repository
**Issue**: `./push_to_pi.sh` stops with "this push would overwrite changes made on the Pi", or `--check-drift` exits `1`
**Solution**:
1. Run `./push_to_pi.sh --check-drift` to see which files differ and why
2. Look at a Pi-side file: `ssh <user>@<pi> cat ~/Repo/deathstar-pi-hole-setup/<file>`
3. If the Pi's edit is worth keeping, copy it into this repository first. Otherwise push with `./push_to_pi.sh --force`; the Pi's copies are kept under `backups/` on the Pi
4. The first push to a Pi that has no `MANIFEST.sha256` asks once if any of its files differ or exist only there, because there is nothing to compare with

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
    A --> I[rich_helper.py]
    B --> I
    C --> I
```

---

## Best Practices

### Before Deployment
1. **Run the integrity check**: `./integrity-check.sh` exits 1 when a check fails (add `--urls` before relying on a fresh ntopng build; `--skip-tests` leaves out the unit tests, which take a few minutes, when you are only iterating on docs or config)
2. **Verify network connectivity**: Ping your Pi first
3. **Check for drift**: `./push_to_pi.sh --check-drift` shows whether somebody edited the Pi's scripts
4. **Know what a push keeps**: when a push goes ahead past files changed on the Pi, rsync keeps what it replaces under `backups/` on the Pi. The Pi's own scripts back a compose file up before they edit it

### During Development
1. **Prove changes away from the house DNS**: the Pi is the network's DNS server. The owner proved the 2026-12-19 upgrades on an isolated lab copy first; that is a habit, nothing here enforces it
2. **Version control**: Commit changes before deployment
3. **Monitor logs**: Check script output for warnings

### Security Considerations
1. **SSH keys**: `push_to_pi.sh` (interactive) and `connect_to_pi.sh` require key login and stop without it; the other push modes may ask for the password. They do not turn password login off on the Pi; that is yours to decide, and your key has no passphrase if the script generated it (create your own first if you want one). On the Pi, `setup.sh` later points sshd's `AuthorizedKeysFile` at `.ssh/authorized_keys`, which is where `ssh-copy-id` puts the key (see [System Hardening](../pi/README.md#system-hardening)); a key you keep somewhere else stops working for key login after that
2. **Limited permissions**: run the host scripts as your normal user. `connect_to_pi.sh` and `integrity-check.sh` refuse to run as root; `push_to_pi.sh` does not check, so the rule is yours to keep
3. **Regular updates**: Keep host tools updated
4. **Network security**: Use secure networks for deployment

---

For Pi-side script documentation, see [`../pi/README.md`](../pi/README.md).