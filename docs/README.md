# Death Star Pi-hole Setup Documentation

Comprehensive documentation for the Death Star Pi-hole Setup project, organized by environment and script functionality.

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
| `pi-audit.sh` | Read-only audit of the security services, Fing agent, Bridge and system hardening (used by `status.sh`) | [Pi Scripts](pi/README.md#pi-auditsh) |
| `update.sh` | Update all installed services; brings an older install forward to the pinned images | [Pi Scripts](pi/README.md#updatesh) |
| `remove.sh` | Plan-based removal; removing the monitoring stack removes the security services | [Pi Scripts](pi/README.md#removesh) |

The security services (Unbound, Suricata, ntopng, Alertmanager and ntfy) are described in [Pi Scripts: Security Stack](pi/README.md#security-stack). How every image is pinned from one list, and how `update.sh` moves an older install forward without breaking DNS, is in [Pinned Images and the Migration](pi/README.md#pinned-images-and-the-migration). What the scripts harden on the Pi itself (journal, SSH, firewall, Suricata upkeep, console login, Raspberry Pi Connect) is in [System Hardening](pi/README.md#system-hardening).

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
- [Host Scripts: drift check](host/README.md#drift-check) (does the Pi still match the repo?)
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

### Comprehensive Coverage
- **Pre-installation requirements** that scripts don't install themselves
- **Runtime dependencies** needed for execution
- **Optional tools** for enhanced functionality
- **Network and security requirements**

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
| Host | 5 scripts | ~5,000 lines | [Detailed docs](host/README.md) |
| Pi | 5 main + 9 lib | ~16,000 lines | [Detailed docs](pi/README.md) |
| **Total** | **19 components** | **~21,100 lines** | **Complete coverage** |

The unit tests in `tests/` (nine suites, a shared harness and compose fixtures) are not counted: they are documented under [integrity-check.sh](host/README.md#integrity-checksh).

---

## Documentation Maintenance

### Keeping Docs Updated
- Documentation reflects current script functionality
- Examples tested with actual script versions
- Requirements verified with target systems
- Links validated and functional

### Contributing to Documentation
- Follow existing format and structure
- Include practical examples
- Test all commands and procedures
- Update index files when adding new docs

---

## Tips for Using Documentation

### Finding Information Quickly
- Use **Ctrl+F** to search within documentation files
- Check the **Table of Contents** in each README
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