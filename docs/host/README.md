# Host guide

The scripts that run on your computer. Run them from the repository root, as your normal user.
Operating the Pi itself is in [../pi/README.md](../pi/README.md).

| Script | Does | Talks to the Pi |
|---|---|---|
| [`push_to_pi.sh`](#push_to_pish) | Deploys the Pi-side scripts, with a [drift check](#drift-check) | SSH, rsync |
| [`connect_to_pi.sh`](#connect_to_pish) | Opens a shell, or runs one command, in the deployed folder | ping, SSH |
| [`integrity-check.sh`](#integrity-checksh) | Validates the repository and runs the [tests](#tests) | Only with `--drift` |
| `drift_check.sh` | Library for the drift check; not run directly, not deployed | |
| [`config_loader.sh`](#config_loadersh) | Library that reads `config.json` and `.env` | |

## Requirements

- Bash 4.0 or newer; `integrity-check.sh` needs 4.4. On Windows you need a Bash environment with these tools.
- `ssh`, `ssh-keygen`, `ssh-copy-id`, `ping`, `rsync`, and `sha256sum` or `shasum`.
- `jq` (`sudo apt install jq`, `sudo dnf install jq` or `sudo pacman -S jq`).
- Python 3 (the unit tests need it; with `rich`, output is formatted). The host scripts never install anything.
- A Pi that answers ping, runs SSH, and has your user account (with sudo for the Pi-side scripts).

## Configuration

```bash
cp .env.example .env   # then set DEATHSTAR_PI_HOST and DEATHSTAR_PI_USER
```

`.env` is git-ignored. Those are the only two keys read from it, and it is parsed, never sourced.

- `push_to_pi.sh` and `connect_to_pi.sh` ask for the address and user every time; Enter accepts the default.
- **Put your address in `.env`.** Otherwise the default is `config.json`'s, which is the owner's own lab address.
- The username has no `config.json` fallback. An exported `DEATHSTAR_PI_USER` is used when `.env` has no such
  line; an exported `DEATHSTAR_PI_HOST` is ignored.

### config.json

Only these keys have an effect. Changing the rest of the file does nothing.

| Key | Used for |
|---|---|
| `network.pi.default_ip` | Address default when `.env` has none |
| `network.pi.ssh.connect_timeout` | Ping and SSH timeout, in seconds |
| `directories.remote.base_path` | Deploy folder, default `/home/{user}/Repo/deathstar-pi-hole-setup/` |
| `deployment.rsync.options` | rsync options for a push |
| `security.file_permissions.script_permissions` | Mode set on the deployed top-level `*.sh` |
| `deployment.validation.host_scripts`, `.pi_scripts` | Files that `integrity-check.sh` syntax and structure checks |
| `deployment.rsync.files_to_sync`, `deployment.validation.required_files` | Only compared with the real deploy set |
| `display.colors`, `display.banners` | Terminal colours and the push and connect banners |

The Pi scripts have their own `deathstar-pi-hole-setup/lib/config.json` and loader.

### config_loader.sh

It reads `config.json` with `jq`; a missing key gets a built-in default. Without `jq` or `config.json`, the
host scripts print an error and **carry on** with built-in defaults (the lab address included) plus `.env`.
Check the file with `jq . config.json`.

## Deploy process

**Merged is not deployed.** Code reaches the live Pi only after it passes a full-script test on a throwaway
Debian 13 replica (on stormtrooper). No script enforces this.
[Tested status](../../README.md#tested-status) says what has and has not passed.

1. `./integrity-check.sh` must exit 0. Commit, so the push record names a clean commit.
2. Run `./push_to_pi.sh` and type the **replica's** address at the prompt.
3. On the replica, run `./setup.sh`, `./status.sh`, `./update.sh`, `./pi-audit.sh` and `./remove.sh`.
   `remove.sh` only writes a plan until you enable items in it and run it again.
4. Only then, against the live Pi: `./push_to_pi.sh --check-drift`, then `./push_to_pi.sh`.
5. On the Pi, run `./pi-audit.sh`.

`setup.sh` and `update.sh` can reboot. On an encrypted root a rebooted Pi waits for its passphrase. The
gatekeeper's page has unlocked it after one deliberate restart (2026-12-29); keep SSH to the initramfs working
as the fallback. Read about [remote unlock](../pi/README.md#encrypted-root-and-remote-unlock) first.

**Not in the deploy set:** `bridge/` and `gatekeeper/`. Their source is imported byte for byte from the live
devices: fix on the device first, then re-import. See [bridge](../../bridge/README.md) and
[gatekeeper](../../gatekeeper/README.md). **Never push to the gatekeeper appliance:** `push_to_pi.sh` does not
check what it is pushing to (`setup.sh`, `update.sh` and `remove.sh` do refuse to run there).

## SSH keys

Both connection scripts require key login in their normal mode; neither falls back to a password login.

- They use an existing Ed25519, RSA or ECDSA key, or generate an Ed25519 key **with no passphrase**. Make your
  own first if you want one.
- `ssh-copy-id` installs your agent's keys, else your newest `~/.ssh/id*.pub`. It is tried up to three times and
  may ask for the Pi's password twice.
- `push_to_pi.sh` with `--quick`, `--ssh`, `--status` or `--check-drift` skips key setup, so `ssh` may prompt.
- They never switch password login off on the Pi. `setup.sh` points sshd's `AuthorizedKeysFile` at
  `.ssh/authorized_keys`, so a key kept anywhere else stops working.
- On a changed host key they offer, **default yes**, to remove the old one (`ssh-keygen -R`). Answer no until you
  know why: it can be another device, or the Pi [waiting to be unlocked](#troubleshooting).

## push_to_pi.sh

| Command | Result |
|---|---|
| `./push_to_pi.sh` | Lists the files, asks to deploy, pushes, verifies, offers a shell |
| `./push_to_pi.sh --quick` (`-q`) | No preview or deploy confirmation; stops rather than overwrite Pi changes |
| `./push_to_pi.sh --force` | Replaces files changed on the Pi without asking; combines with other modes |
| `./push_to_pi.sh --check-drift` | Compares only; changes nothing |
| `./push_to_pi.sh --status` | Drift result and the Pi's `*.sh` listing |
| `./push_to_pi.sh --ssh` (`-s`) | Shell in the deployed folder; no push |
| `./push_to_pi.sh --help` (`-h`) | Help |

The first mode option wins. There are no positional user or address arguments. Exit status: `0` success (also a
declined deploy, or a run that only set up your key: **run it again to deploy**), `1` error, `2`
`--check-drift` could not check the Pi, `64` unknown option.

**What is deployed:** everything under `deathstar-pi-hole-setup/` plus `LICENSE`, computed from the tree.
The push uses `rsync --checksum --delete`, so files dropped from the repository are removed from the Pi's
deployed folder. These are never pushed, compared or deleted: caches and editor leftovers, `*.log`, `*.tmp`,
`*.bak`, `*.orig`, `.env` files, `*.key`, `*.pem`, `fing_api_key`, `backups/` and `MANIFEST.sha256`.

### Drift check

It runs before every push, with `--check-drift` and `--status`, and in `./integrity-check.sh --drift`. It
compares SHA-256 sums, using the `MANIFEST.sha256` of the last verified push to tell who changed a file.

| Class | Meaning | Blocks a push |
|---|---|---|
| `same` | Identical | No |
| `behind` | Repo changed; Pi copy untouched | No |
| `missing` | Not on the Pi yet | No |
| `retired` | Dropped from the repo; Pi copy untouched | No |
| `pi-changed` | Changed on the Pi since the last push | **Yes** |
| `differs` | Differs, and there is no push record | **Yes** |
| `pi-only` | Only on the Pi | **Yes** |

- A blocking file is never replaced silently: interactive mode asks (default no), `--quick` stops, `--force`
  proceeds. What gets replaced or deleted is then kept in `backups/<UTC time>/` on the Pi.
- After a push every file is verified, then `MANIFEST.sha256` is written. To recheck on the Pi:
  `cd ~/Repo/deathstar-pi-hole-setup && sha256sum -c --quiet MANIFEST.sha256`
- The first push to a Pi with no manifest treats every differing file as `differs`.
- A push refuses a remote folder that is `/`, the home directory or a parent of it, or has files but no
  `setup.sh`.
- An unreadable file on the Pi fails the check, unless it is on the never-compared list above.
- A symlink pointing to no file stops the check if it is in the repository, and counts as different on the Pi.
- `--check-drift` exits `0` matching, `1` different or nothing deployed, `2` could not check.

## connect_to_pi.sh

```bash
./connect_to_pi.sh                  # shell in the deployed folder
./connect_to_pi.sh "./status.sh"    # run one quoted command there
./connect_to_pi.sh --info           # (-i) show connection details, connect to nothing
./connect_to_pi.sh --help           # (-h)
```

It asks whether you have run `./push_to_pi.sh` and goes on only for `y` or `Y`. Then it pings the Pi, sets up
[key login](#ssh-keys) if needed, and checks that the deployed folder exists. Any argument other than the
options above is taken as the command (the last one wins). Exit status: `0` success; `1` for any failure,
including a failed remote command or running as root.

## integrity-check.sh

```bash
./integrity-check.sh                 # offline, read-only, tests included
./integrity-check.sh --skip-tests    # without the unit tests (they take a few minutes)
./integrity-check.sh --urls          # also check the pinned ntopng package URLs
./integrity-check.sh --drift         # also compare the Pi with the repo (read-only SSH)
./integrity-check.sh --online        # --urls and --drift
./integrity-check.sh --help          # (-h)
./integrity-check.sh && ./push_to_pi.sh   # deploy only a passing tree
```

| Category | Checks |
|---|---|
| Syntax and structure | `bash -n`, Python compile, and structure checks on the scripts listed in `config.json` |
| ShellCheck | All checks, style severity. Errors fail; milder findings warn |
| Security Stack | Unbound settings and `unbound-checkconf`, the security compose file, ntopng built and never pulled, no secrets or key files, no personal email or real network address, no sudoers automation, no port 3000 firewall rule |
| Container Versions | Compose template and the main README's image table against `lib/stack_versions.sh`, no stray or floating tags, log limits, the Unbound healthcheck, no Ansible install without a version, no floating PADD |
| Deploy Set | `config.json` lists against the real deploy set; self-test of the drift logic |
| Unit Tests | Every `tests/*-tests.sh`, in parallel, 600 s limit each |
| `--urls`, `--drift` | Package URLs (headers only); Pi drift over key-only SSH |

- Exit status: `0` no failed check; `1` a failed check, or run as root or from the wrong directory; `64` unknown
  option. Warnings do not fail the run.
- A check that cannot run (no ShellCheck, Docker Compose and so on) is a **warning, not a pass**. The final
  status is `EXCELLENT` only when nothing failed, warned or was skipped; otherwise `GOOD` or `NEEDS ATTENTION`.
- Optional tools: `shellcheck`, `jq`, `git`, `python3`, `openssl`, `node`, `visudo`, `curl` (`--urls`), Docker
  with Compose, `unbound-checkconf`. The unit tests need `python3`.
- `--drift` uses the same address default as above. It fails on `pi-changed` and `pi-only`, and only warns on
  `differs`, although a push blocks on that too.

## Tests

```bash
bash tests/migration-tests.sh   # one suite; ends "migration: N passed, M failed", plus any skips
```

`./integrity-check.sh` runs them all. Suites use fake system commands and scratch directories, so **a green run
says nothing about a real Pi or appliance**.

| Suite | Covers |
|---|---|
| `audit` | `pi-audit.sh`: vitals, firewall, hardening, encryption, Bridge and add-ons, watchdog, unlock allowlist, image scan coverage, age limits |
| `bridge` | Versions tab and its cache refresh, image monitor, honest unknown states, model calls, announcements, Cast, HTTPS with stalled clients |
| `cleanup` | The Bridge's Cleanup: allowlist, dry run, what each category may remove |
| `command` | Command tab, enrollment proxy, local builds and the Fing derivative, orphan watchdog, page logs and layout, Prometheus rules |
| `firewall` | UFW rules kept across the reset, and the stale port 3000 rule |
| `gatekeeper` | API token, source and throttle checks, one allowlist across tab, API, helper and sudoers, enrollment, protected files, update never reboots, the Bridge tab and its update buttons, the appliance fence |
| `gatekeeper-unlock` | Enrolled devices only, enroll.py, fail-closed database, rate limit, passphrase handling, terminal and outcomes, core status, stalled TLS clients, the page |
| `integrity` | `integrity-check.sh` itself: exit status, summary, secret rules |
| `login` | The console autologin guard |
| `migration` | Compose migration on sample files, known local builds and the fresh-install render |
| `remove` | `remove.sh`: restores, exit status, cron cleanup, Docker cleanup keeping rollback and local-build images, encryption untouched |
| `setup` | `setup.sh`: state and resume, prompts, reboots, hardening, `DRY_RUN=1` |
| `status` | `status.sh` container names, inventory path and verdicts |
| `suricata` | Cron jobs, log rotation and the first rule load |
| `swap` | The checked Unbound move, rollback, playbook guard, ntopng rebuilds and package pins, local builds never pulled or pruned |
| `system` | Journal, SSH X11, Docker log defaults, ModemManager, tools, image scan and Versions refresh cron |
| `unlock` | Boot-file guard on an encrypted root; the Ansible version floor and pinned PADD |

- A suite names what it skips when a tool is missing, such as `jq`, `node`, `openssl`, `python3`, `visudo` or
  Docker Compose.
- `push_to_pi.sh`, `connect_to_pi.sh`, `drift_check.sh` and `config_loader.sh` have no suite of their own, and
  nothing tests `--drift` against a Pi. The Bridge and Pi scripts are only partly covered.
- A new suite is `tests/<area>-tests.sh` built on `tests/lib/harness.sh`; `.gitignore` excludes `test_*`.
- A new Pi-side file goes in `files_to_sync` and `required_files`, and in `pi_scripts` if it is a script.
  Bridge and gatekeeper programs go in `pi_scripts` only.

## Troubleshooting

| Symptom | Do |
|---|---|
| `Cannot reach` the Pi | Check the address offered is yours. Both scripts ping first (`--check-drift` does not) |
| Key login fails | Run `./connect_to_pi.sh`; on the Pi, `sudo systemctl status ssh` |
| Host key changed | On an encrypted root, a Pi waiting for unlock answers on the same LAN address with Dropbear's own key. **Answer no**, unlock it, retry |
| "run './push_to_pi.sh' first" | Deploy, then answer `y` |
| Push would overwrite Pi changes | `./push_to_pi.sh --check-drift`; read with `ssh <user>@<pi> cat ~/Repo/deathstar-pi-hole-setup/<file>`; copy keepers into the repo, then `--force` |
| `Refusing to deploy` | Check `directories.remote.base_path` |
| Config will not load | `jq . config.json`; `git checkout -- config.json` restores it and discards your edits |
| Template and version list disagree | Edit `DS_STACK_IMAGES` in `lib/stack_versions.sh` or the named `image:` line. On a bump, add the old tag to `DS_RETIRED_IMAGES` |
| README image table is stale | `source deathstar-pi-hole-setup/lib/stack_versions.sh && ds_stack_markdown_table`, and paste between the markers |
| A unit suite fails | Run it alone and read its `FAIL:` lines |
