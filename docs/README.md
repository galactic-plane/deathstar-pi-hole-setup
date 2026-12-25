# Death Star Pi-hole Setup Documentation

Reference documentation for the Death Star Pi-hole Setup project, organized by environment and script. The [main README](../README.md) is the overview; this is where each script's steps, requirements, exit statuses and undo instructions live. Where a document and a script disagree, the script is right and the document has a bug.

---

## Documentation Structure

```
docs/
├── README.md          # This file - Documentation index
├── host/              # Host environment scripts documentation
│   └── README.md      # Detailed docs for development/deployment scripts
└── pi/                # Raspberry Pi environment scripts documentation
    └── README.md      # Detailed docs for Pi installation/management scripts
```

---

## Quick Navigation

### Host Environment (Development Machine)
**Scripts that run on your development/host computer**

| Script | Purpose | Documentation |
|--------|---------|---------------|
| `push_to_pi.sh` | Deploy files to Pi via rsync, with a drift check before and after | [Host Scripts](host/README.md#push_to_pish) |
| `connect_to_pi.sh` | SSH connection with automated setup | [Host Scripts](host/README.md#connect_to_pish) |
| `integrity-check.sh` | Pre-deployment validation, container versions and unit tests (offline; `--urls` and `--drift` add network checks, `--skip-tests` leaves out the tests) | [Host Scripts](host/README.md#integrity-checksh) |
| `drift_check.sh` | Library: does the Pi's copy of the scripts match the repo? | [Host Scripts](host/README.md#drift_checksh) |
| `config_loader.sh` | Configuration management library | [Host Scripts](host/README.md#config_loadersh) |

### Raspberry Pi Environment (Target System)
**Scripts that run on your Raspberry Pi**

| Script | Purpose | Documentation |
|--------|---------|---------------|
| `setup.sh` | Complete installation: Pi-hole, monitoring stack and security stack | [Pi Scripts](pi/README.md#setupsh) |
| `status.sh` | System health and diagnostics, including the security stack | [Pi Scripts](pi/README.md#statussh) |
| `pi-audit.sh` | Read-only audit of the security services, Fing agent, Bridge, optional local AI, Tor, netscan and image CVE scan, system hardening and disk encryption (used by `status.sh`) | [Pi Scripts](pi/README.md#pi-auditsh) |
| `update.sh` | Update all installed services; brings an older install forward to the pinned images | [Pi Scripts](pi/README.md#updatesh) |
| `remove.sh` | Plan-based removal; removing the monitoring stack removes the security services | [Pi Scripts](pi/README.md#removesh) |

The security services (Unbound, Suricata, ntopng, Alertmanager and ntfy) are described in [Pi Scripts: Security Stack](pi/README.md#security-stack). What runs next to the stack and is set up by hand (the Bridge, whose source is mostly in [`bridge/`](../bridge/README.md), the [gatekeeper appliance](pi/README.md#the-gatekeeper-appliance-gatekeeper), whose API and unlock page are in [`gatekeeper/`](../gatekeeper/README.md), the [image CVE monitoring](pi/README.md#image-cve-monitoring), the local AI, Tor and netscan) is in [Outside This Repo](pi/README.md#outside-this-repo-the-bridge-local-ai-tor-and-netscan). How the twelve services in the version list are pinned from that one list (the Fing agent and the optional Shelly, AirGradient and Starlink exporters are not in it), and how `update.sh` moves an older install forward without breaking DNS, is in [Pinned Images and the Migration](pi/README.md#pinned-images-and-the-migration). What the scripts harden on the Pi itself (journal, SSH, firewall, Suricata upkeep, image scan jobs, console login, Raspberry Pi Connect) is in [System Hardening](pi/README.md#system-hardening). An encrypted root set up by hand, and what the scripts check and protect there, is in [Encrypted Root and Remote Unlock](../README.md#encrypted-root-and-remote-unlock).

---

## Getting Started

### New Users
1. **Start Here**: [Main Project README](../README.md)
2. **Host Scripts**: [Host Environment Documentation](host/README.md)
3. **Pi Scripts**: [Pi Environment Documentation](pi/README.md)

### Specific Use Cases

#### Setting Up Development Environment
- [Host Scripts: push_to_pi.sh](host/README.md#push_to_pish)
- [Host Scripts: connect_to_pi.sh](host/README.md#connect_to_pish)

#### Installing Pi-hole System
- [Pi Scripts: setup.sh](pi/README.md#setupsh)
- [Pi Scripts: Security Stack](pi/README.md#security-stack)
- [Pi Scripts: System Hardening](pi/README.md#system-hardening)

#### Monitoring and Maintenance
- [Pi Scripts: status.sh](pi/README.md#statussh)
- [Pi Scripts: pi-audit.sh](pi/README.md#pi-auditsh)
- [Pi Scripts: update.sh](pi/README.md#updatesh)
- [Pi Scripts: Pinned Images and the Migration](pi/README.md#pinned-images-and-the-migration) (bumping a version, the Unbound move and its rollback)

#### Troubleshooting Issues
- [Host Scripts: integrity-check.sh](host/README.md#integrity-checksh)
- [Host Scripts: drift_check.sh](host/README.md#drift_checksh) (does the Pi still match the repo?)
- [Pi Scripts: status.sh](pi/README.md#statussh)

#### Removing Installation
- [Pi Scripts: remove.sh](pi/README.md#removesh)

---

## Documentation Features

### Detailed Script Analysis
Each script documentation includes:
- **Exact functionality** - What the script does step-by-step
- **System requirements** - Prerequisites and dependencies
- **Usage examples** - Common use cases and command syntax
- **Configuration options** - Available settings and customization
- **Error handling** - Common issues and solutions
- **Exit codes** - Return codes and their meanings

### Environment-Specific Guidance
- **Host Environment**: Development tools and deployment scripts
- **Pi Environment**: Installation, monitoring, and maintenance scripts
- **Cross-Environment**: How scripts interact between environments

### Requirements
- **Pre-installation requirements** that scripts don't install themselves
- **Runtime dependencies** needed for execution
- **Optional tools** the scripts use when they are present
- **Network and security requirements**: the ports table and the notes on what the scripts never do (in [docs/pi](pi/README.md#common-system-requirements) and [docs/host](host/README.md))

---

## Related Documentation

### Project Documentation
- [Main README](../README.md) - Project overview and quick start
- [Configuration](../config.json) - Master configuration file
- [License](../LICENSE) - Project license information

### External Resources
- [Pi-hole Documentation](https://docs.pi-hole.net/)
- [Grafana Documentation](https://grafana.com/docs/)
- [Prometheus Documentation](https://prometheus.io/docs/)
- [Docker Documentation](https://docs.docker.com/)

---

## Documentation Stats

| Environment | Scripts | Lines of Code | Documentation |
|-------------|---------|---------------|---------------|
| Host | 5 scripts | ~5,200 lines | [Detailed docs](host/README.md) |
| Pi | 5 main + 10 lib | ~20,900 lines | [Detailed docs](pi/README.md) |
| **Total** | **20 components** | **~26,100 lines** | |

Counted with `wc -l` over the five host scripts, the Pi's five main scripts and the ten code files in `lib/` (`rich_helper.py` included, `config.json` and `pi.png` not), each row rounded to 100 and the total the sum of the two rows. The Bridge source in `bridge/`, the gatekeeper appliance's programs in `gatekeeper/` and the unit tests in `tests/` (sixteen suites, shared helpers and compose fixtures) are not counted: they are described in the [main README](../README.md#tests) and under [integrity-check.sh](host/README.md#integrity-checksh).

---

## Documentation Maintenance

### Keeping Docs Updated
- The scripts are the source of truth: when a document and a script disagree, fix the document (or the script, if the script is the one that is wrong) in the same change
- Image versions are written down once, in `deathstar-pi-hole-setup/lib/stack_versions.sh`; the [main README](../README.md#pinned-images) carries a generated copy that `./integrity-check.sh` fails on when it drifts, and these documents point at it instead of repeating tags
- Links and anchors between the four Markdown files are **not** checked automatically; check them by hand when you rename a heading

### Contributing to Documentation
- Follow the existing format and structure
- Say what a command does and what it exits with; do not describe what a script is "meant" to do
- Use placeholders (`<your-pi-ip>`, `<user>`) for addresses and names that are yours
- Update this index when you add a document

---

## Tips for Using Documentation

### Finding Information Quickly
- Use **Ctrl+F** to search within documentation files
- Use the quick-navigation tables above and the headings of each file: none of the READMEs has a table of contents
- Use **cross-references** between related scripts
- Refer to **exit codes** for troubleshooting

### Understanding Script Relationships
- **Host scripts** prepare and deploy to Pi
- **Pi scripts** install and manage services
- **Library scripts** provide shared functionality
- **Configuration** controls behavior across environments

### Getting Help
1. Check relevant documentation section
2. Look for **common issues** and solutions
3. Review **system requirements**
4. Check **exit codes** for error diagnosis
5. Use **status.sh** for system diagnostics

---

**Happy Death Star Pi building!**