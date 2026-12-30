# dbctl: Oracle Database deployment automation

`dbctl` installs Oracle Database, creates databases, and builds Data Guard, on one server or many,
on-premises or on any cloud. It targets Oracle Database **19c** and **26ai** on **RHEL** and
**Oracle Linux** (8/9). It is plain Bash plus the Oracle command-line tools, so a target server needs
nothing installed first, and it never calls a cloud API: if you can SSH to a Linux server, dbctl can
build on it.

dbctl is free, open-source software under the [Apache License 2.0](LICENSE). There are no paid editions,
no license keys and no limits on the number of servers.

> **Status.** The automated suite (`make test`) and ShellCheck pass, but the suite runs against mock Oracle
> binaries, so it proves dbctl's logic and not that Oracle accepts every command. A standby built from RMAN
> backup pieces (`BACKUP_STRATEGY=restore`) has been run successfully on one real pair of 26ai servers.
> Software install, database creation, active duplicate and 19c have not yet been verified on real systems by
> the author. Treat your first run as a lab exercise (see [Testing](#testing)), read
> [Known limitations](#known-limitations), and please report what you find in the issue tracker.
>
> dbctl is independent software. It is not affiliated with, endorsed by or supported by Oracle, and it does not
> include any Oracle software: you download the Oracle media yourself and you need your own Oracle licenses.

## Documentation

| Page | Read it for |
|---|---|
| `docs/scenarios.md` | Which command to use for which job, with the config and expected result |
| `docs/architecture.md` | What runs where, the phases of each workflow, what dbctl will and will not touch |
| `docs/standby-restore.md` | The standby-from-backup workflow, its 14 states, and troubleshooting |

## Workflows

Pick the workflow that matches the job. Set `WORKFLOW=` in the config, or use the command of the same name.

| Workflow | Steps (in order) | Use it to |
|---|---|---|
| `install` | `os_prep`, `software` | Prepare the OS and install the Oracle software on one or many servers. No database. |
| `create` | `os_prep`, `software`, `database` | Install, then create a standalone database on each server. |
| `dataguard` | `os_prep`, `software`, `database`, `dg_primary`, `standby_db`, `broker`, `verify` | Fully automatic Data Guard: primary, one or more physical standbys (RMAN active duplicate), broker, and a sync check. |
| `standby` | `os_prep`, `software`, `primary_check`, `standby_db` (`broker`, `verify` optional) | Add standbys to an **existing** primary: read-only audit, RMAN backup or active duplicate, primary untouched by default. |

```bash
./dbctl.sh workflows                     # list them
./dbctl.sh install   --dry-run           # = remote deploy for the install workflow
./dbctl.sh create    --dry-run
./dbctl.sh dataguard --dry-run
./dbctl.sh standby  --dry-run --pwfile FILE   # standbys for an existing primary
```

Each command runs on every server of the config over SSH. Add `--local` to run on this server only (the
server must be listed in the config, or pass `--role standalone --index N`).

## Quick start

```bash
tar -xzf dbctl-<version>.tar.gz && cd dbctl-<version>

# 1. write a starter config for the workflow (and optionally the platform)
./dbctl.sh init --workflow create --cloud oci        # or install / dataguard; aws, azure, gcp, ...
vi conf/dbctl.conf                                   # servers, paths, versions, database settings

# 2. the SYS password lives only in the environment (not needed for the install workflow)
read -rs -p 'SYS password: ' DB_SYS_PASSWORD; export DB_SYS_PASSWORD; echo

# 3. check the servers (read-only), then let dbctl fix the OS items
./dbctl.sh remote analyze
./dbctl.sh remote analyze --fixup

# 4. preview everything, then build
./dbctl.sh create --dry-run
./dbctl.sh create
```

## Customizing parameters

Every stage reads its settings from the config, and any of them can be overridden without editing it.
Precedence, lowest to highest:

1. built-in defaults
2. `conf/dbctl.conf`
3. `TARGET_DB_NAMES=(...)`: a database name per server
4. `conf/hosts.d/<short host name>.conf`: settings for one server only (copied to that server automatically)
5. `--set KEY=VALUE` on the command line (repeatable; never for passwords)

```bash
./dbctl.sh create --set DB_TOTAL_MEMORY_MB=8192 --set DB_ARCHIVELOG=1 --set FRA_SIZE_GB=100
./dbctl.sh config show --role standalone --index 2     # the effective settings for server 2
```

| Stage | Settings (all in the config) |
|---|---|
| OS | `OS_USER`, group names/IDs, `PACKAGES`, `EXTRA_PACKAGES`, `PREINSTALL_PKG`, `SYSCTL_EXTRA`, `MANAGE_HOSTS`, `OPEN_FIREWALL`, `SET_HOSTNAME`, `MOUNT_SPECS` |
| Software | `ORACLE_VERSION`, `ORACLE_BASE`, `ORACLE_HOME`, `INVENTORY_DIR`, `DB_EDITION`, `MEDIA_DIR`, `DB_ZIP`, `MEDIA_URL`, `MEDIA_SHA256`, `MEDIA_PUSH_FROM`, `APPLY_RU_DIR`, `CV_ASSUME_DISTID`, `INSTALL_RSP_EXTRA_FILE` |
| Database | `DB_NAME`, `DB_CDB`, `PDB_NAME`, `DB_PDB_COUNT`, `DB_CHARSET`, `DB_NCHARSET`, `DB_TEMPLATE`, `DB_TYPE`, `DB_TOTAL_MEMORY_MB`, `DATA_DEST`, `FRA_DEST`, `FRA_SIZE_GB`, `LISTENER_PORT`, `DB_ARCHIVELOG`, `DBCA_INIT_PARAMS`, `DBCA_EXTRA_ARGS` |
| Data Guard | `PRIMARY_HOST`, `PRIMARY_UNIQUE_NAME`, `STANDBY_HOSTS`, `STANDBY_UNIQUE_NAMES`, `PROTECTION_MODE`, `REDO_TRANSPORT`, `USE_BROKER`, `DG_CONFIG_NAME`, `RMAN_PARALLELISM` |
| Pre-flight | `MIN_CPU`, `MIN_MEM_MB`, `MIN_SW_GB`, `MIN_DATA_GB` |

`conf/examples/{install,create,dataguard}.conf` document every option. The config is sourced by Bash
(arrays hold the server lists), so keep it owned by the deploy user and not writable by others;
dbctl warns if it is.

## Cloud and platform support

dbctl is cloud-agnostic by construction: it needs only SSH to Linux servers. It detects the platform
from local hardware identifiers (no network calls), or you set `CLOUD_PROVIDER` explicitly.

| Platform | Detected | Default SSH user | Hints dbctl gives |
|---|---|---|---|
| OCI | yes | `opc` | VCN security list / NSG rule; block volumes via `MOUNT_SPECS`; chrony source |
| AWS | yes | `ec2-user` | security-group rule; EBS volumes; instance-store warning; Amazon Time Sync |
| Azure | yes | `azureuser` | NSG rule; managed data disks; temporary-disk (`/mnt`) warning |
| GCP | yes | `root` (set `SSH_USER` to your login) | VPC firewall rule; persistent disks; local-SSD warning |
| Alibaba Cloud, OpenStack | yes | `root` | security-group rule; volume hints |
| VMware, bare metal, anything else | yes / `other` | `root` | none needed |

Cloud-specific behaviour built in:

- **Mixed environments.** Per-server `TARGET_SSH_USERS`, `TARGET_SSH_ADDRS` (and `PRIMARY_SSH_USER`,
  `PRIMARY_SSH_ADDR`, `STANDBY_SSH_USERS`, `STANDBY_SSH_ADDRS` for Data Guard), so a primary on-premises
  and a standby on OCI, or servers across several clouds, are one config.
- **Private networks.** `SSH_JUMP=user@bastion` and `SSH_USE_IP=1` reach servers that have no public name.
- **Storage.** `MOUNT_SPECS=("/dev/sdb:/u02:xfs")` mounts data volumes and formats a device **only if it
  has no filesystem and is not in use**; anything holding data is refused. Pre-flight fails if
  database files would sit on tmpfs, and warns for the root filesystem or the Azure temporary disk.
- **Installation media.** Keep the gold image in `MEDIA_DIR`, or let each server download it from any
  HTTPS URL (`MEDIA_URL`: S3 pre-signed, OCI pre-authenticated request, Azure SAS, GCS signed URL;
  `{zip}` stands for the file name; set `MEDIA_SHA256` to verify it), or upload it from the control
  host with `MEDIA_PUSH_FROM`. The URL is passed to curl on stdin and shown redacted in logs.
- **Images.** Warns when cloud-init would rewrite `/etc/hosts` at boot, when Transparent HugePages is
  `always`, and when the clock is not synchronised (with the provider's time-source hint).

dbctl configures the guest operating system and Oracle. It does not create VMs, disks, networks or
security rules: open the listener port (1521 by default) between the servers in your cloud's network
rules yourself.

## Commands

| Command | Purpose |
|---|---|
| `init --workflow W [--cloud C] [-o FILE]` | Write a starter config (mode 600). |
| `workflows` | List the workflows and their steps. |
| `analyze [--fixup]` | Pre-flight on this server: privileges, OS, CPU, memory, swap, disk, storage, volumes, utilities, media, DNS, users, kernel, SELinux, firewall, peers, platform, clock. `--fixup` repairs the OS items. Exit 2 on failures. |
| `deploy [--steps LIST]` | Pre-flight (blocking), the steps, then post-checks, on this server. |
| `verify` | Data Guard health: broker status, role, log-switch test, apply check per standby. |
| `remote analyze\|deploy` | The same for every server in the config, over SSH. |
| `install` / `create` / `dataguard` / `standby` | Shortcuts for `remote deploy` with that workflow. |
| `config show\|get KEY` | The effective settings for this server. |

Options: `-c FILE`, `--workflow W`, `--role primary|standby|standalone`, `--index N`, `--steps LIST`,
`--set KEY=VALUE`, `--pwfile FILE`, `--skip-preflight`, `--allow-restart`, `--local`, `-n/--dry-run`.

Steps are idempotent: existing users, files, volumes, databases and broker members are detected and
skipped. A database that dbctl did not create is **never restarted** unless you pass `--allow-restart`
(needed only to enable ARCHIVELOG).

## Architecture

| Component | Where | What it does |
|---|---|---|
| Modular engine | `dbctl.sh`, `lib/*.sh` | One library per concern; runs as root or the Oracle user (`runuser` is applied automatically). |
| Workflows | `lib/config.sh` | Server model (`TARGET_HOSTS` or primary/standbys), step presets, per-server overrides, `--set`. |
| Platform layer | `lib/cloud.sh` | Platform detection, SSH defaults, network/storage/time hints. |
| OS and software | `lib/os_prep.sh`, `lib/software.sh` | Packages, users, volumes, kernel; media fetch; silent install. |
| Databases | `lib/database.sh`, `lib/primary.sh`, `lib/standby.sh`, `lib/broker.sh` | dbca, Data Guard parameters, RMAN duplicate, broker, verify. |
| Orchestration | `lib/remote.sh` | SSH to every server; parallel where safe, ordered for Data Guard. |
| Logging | `logs/` | One file per operation (`<time>_<host>_<operation>.log`, mode 600); passwords never written. |

## Testing

1. **Automated suite** (seconds; no root or Oracle needed): `make test`. Runs the real scripts against
   mock Oracle and OS tools. Covers workflows, overrides, cloud detection, SSH options, volumes, media
   download, idempotent re-runs, multi-standby Data Guard, and that secrets never reach a log or a
   command line. `make lint` runs ShellCheck; `make check` does both.
2. **Dry run with your real config** (changes nothing): `./dbctl.sh create --dry-run` prints every
   command, SQL statement, RMAN script and file.
3. **Lab build** on throw-away servers matching production: `remote analyze --fixup`, then the workflow,
   then `verify`, `dgmgrl / "show configuration"` (expect SUCCESS), a real switchover and back, and a
   second run that changes nothing.

## Deploying

1. Clone the repository (or `make dist` to build `dist/dbctl-<version>.tar.gz`) and use it on a control host.
2. Put the gold-image zip in `MEDIA_DIR` on every server, or configure `MEDIA_URL` / `MEDIA_PUSH_FROM`.
3. `./dbctl.sh init --workflow <w> --cloud <platform>` and edit `conf/dbctl.conf`.
4. Create the VMs and disks, and open port 1521 between them (Data Guard) in the network rules.
5. `export DB_SYS_PASSWORD=...`; `./dbctl.sh remote analyze --fixup`; then the workflow command.

Adding a standby later: append it to `STANDBY_HOSTS` / `STANDBY_UNIQUE_NAMES`, then
`./dbctl.sh deploy --role primary --steps dg_primary --skip-preflight`, build the new node with
`deploy --role standby --index N --steps os_prep,software,standby_db --pwfile <orapw file>`, then
`./dbctl.sh deploy --role primary --steps broker,verify --skip-preflight`.

## License and contributing

Copyright 2026 Preetam H Dalabanjan.

dbctl is licensed under the Apache License, Version 2.0 (see `LICENSE` and `NOTICE`). You may use, modify and
redistribute it, including commercially, under the terms of that license. It comes **without warranty**: test in a
non-production environment first, and review the change file before anything touches a production primary.

Bug reports, fixes and documentation improvements are welcome: see `CONTRIBUTING.md`. Security issues: see
`SECURITY.md`.

## RPM package (Oracle Linux / RHEL 8 and 9)

One `noarch` RPM installs on both OEL 8 and OEL 9.

```
sudo dnf install -y rpm-build            # once, on the build machine (OEL 8 or 9)
make rpm                                  # -> dist/dbctl-<version>-1.elN.noarch.rpm
sudo dnf install -y dist/dbctl-*.noarch.rpm
dbctl init --workflow create              # writes /etc/dbctl/dbctl.conf
dbctl analyze --fixup
dbctl create --local
```

Layout: the tool is in `/opt/dbctl`, the command is `/usr/bin/dbctl`, configuration is in `/etc/dbctl/`
(`dbctl.conf`, `hosts.d/`), logs are in `/var/log/dbctl`.

## Standby for an existing (production) primary

The `standby` workflow adds one or more physical standbys to a primary that **already exists**. dbctl does not
install, restart or log in (SSH) to the primary; it only connects over Oracle Net, and by default it changes nothing there.

```bash
export DB_SYS_PASSWORD=...                       # SYS password of the primary (never in a file)
./dbctl.sh init --workflow standby               # starter config: conf/examples/standby.conf
./dbctl.sh standby --pwfile /safe/orapwORCL --dry-run
./dbctl.sh standby --pwfile /safe/orapwORCL
```

Steps: `os_prep`, `software`, `primary_check`, `standby_db` (and optionally `broker`, `verify`).

| What | How |
|---|---|
| Backup build with checkpoints | `BACKUP_STRATEGY=restore` (opt-in): discovers and validates the backup, restores the standby control file first, catalogs, restores, recovers, in 14 recorded states with timeouts and safe resume. See `docs/standby-restore.md` |
| DBA pause | `WAIT_FOR_DBA=1` (default): dbctl writes the parameter-change file, shows it, and waits until the DBA types `Done`, then audits again before building. `STANDBY_PARALLEL=1` builds standbys at the same time. The host name is verified, never changed |
| Build method | `DUPLICATE_METHOD=backup` (from an RMAN backup; `BACKUP_SOURCE=target` (default) reads only the primary's backup records and needs the pieces at the same path on the standby; `BACKUP_SOURCE=location` searches `BACKUP_LOCATION` only, with no primary connection) or `active` (reads the whole primary; needs `CONFIRM_ACTIVE_DUPLICATE=1`, throttle with `RMAN_RATE=50M`) |
| Parameters and spfile (backup method) | `STANDBY_SPFILE=create` (default): dbctl writes the standby parameters first, creates the spfile itself, starts the instance, then restores from `BACKUP_LOCATION`. No SPFILE backup is needed. `STANDBY_SPFILE=backup` uses the SPFILE inside the backup. Tune with `STANDBY_SGA`, `STANDBY_PGA`, `STANDBY_COMPATIBLE` |
| Parameter check | `primary_check` runs SELECT statements only and checks ARCHIVELOG, force logging, password file, `log_archive_config`, redo destinations, `fal_server`, `standby_file_management`, `dg_broker_start`, standby redo logs, version, Enterprise Edition, RAC/ASM/TDE, recovery-area usage |
| Result | `primary_audit_<db>_<time>.txt` and `primary_changes_<db>_<time>.sql` in `REPORT_DIR`. Everything already set is left alone; only what is missing is listed |
| Listeners | The audit lists the listeners the primary reports and tests each configured address. Add more in `PRIMARY_LISTENERS=(host:port ...)` or `PRIMARY_LISTENERS_FILE`; the standby's `tnsnames.ora` then tries them in order |
| Changing the primary | Off by default. `PRIMARY_CHANGES=apply` + `CONFIRM_PRIMARY_CHANGES=1` + `CHANGE_TICKET=<id>` applies only the online-safe statements. Restart-only items (ARCHIVELOG, password-file parameter) are never applied |
| Broker | Adding a standby changes the primary's broker configuration, so it also needs `CONFIRM_PRIMARY_CHANGES=1` and a ticket; otherwise the `dgmgrl` commands are printed for the DBA |
| Several standbys | Built one after another, never in parallel, so the primary is not read by several duplicates at once |

If the primary is already configured, the standby server is the only one that is touched.

Compliance: the primary is accessed with one SYSDBA login that runs SELECT only (visible in the primary's own audit
trail); no password is written to any log, report or generated script; every change needs an explicit confirmation and a
change ticket that is recorded in the log; the audit report and change script are the evidence for your change board.
The duplicate copies the whole database to the standby: encrypt the standby's storage, restrict the backup location, and
copy the TDE wallet when TDE is used. Data Guard needs Enterprise Edition licensing.

## Run modes and output

Every command prints a banner that says what kind of run it is, and ends with a RESULT line:

| Mode | Command | What it does |
|---|---|---|
| **ANALYZE** | `./dbctl.sh analyze` | Read-only checks. Nothing is changed. |
| **ANALYZE + FIXUP** | `./dbctl.sh analyze --fixup` | Checks, then repairs operating-system items (users, groups, kernel parameters, volumes ...). |
| **DRY-RUN** | add `--dry-run` to any command | Prints every command that *would* run ("would run ..."). Nothing is executed or changed. |
| **DEPLOY** | `install`, `create`, `dataguard`, `deploy` | Live run: changes are made. |
| **VERIFY** | `./dbctl.sh verify` | Data Guard health check (one log switch). |

The screen shows results and actions only. Every command, SQL statement and dgmgrl command is always written to the
log file (`logs/`), and shown on screen in dry-run mode or with `-v` / `--verbose`. Colors appear on a terminal;
set `NO_COLOR=1` to switch them off.

## Security

- The SYS password comes only from `DB_SYS_PASSWORD` (the old `DG_SYS_PASSWORD` is still accepted),
  travels to remote servers on SSH stdin, and reaches `sqlplus`, `rman` and `dgmgrl` on stdin.
- Logs, dry-run output and `config` never show passwords; download URLs are reduced to host and file
  name because pre-authenticated URLs carry secrets in the path or query.
- `dbca`: by default passwords are piped on stdin; if your release does not accept that, set
  `DBCA_PASSWORD_MODE=arg` (visible in `ps` while dbca runs; acceptable only on a dedicated host).
- Passwords may not contain a double quote or newline.

## Known limitations

- **No live-Oracle test.** `dbca`, `runInstaller`, `rman duplicate` and `dgmgrl` calls follow documented
  syntax but were only exercised against mocks.
- **26ai defaults:** the preinstall package is `oracle-ai-database-preinstall-26ai` (checked against Oracle's
  documentation, Oracle Linux only); it and the response-file schema can be overridden (`PREINSTALL_PKG`,
  `RSP_SCHEMA`). 26ai supports container databases only (`DB_CDB=1`).
- **No start at boot.** dbctl does not create a systemd unit or any other startup script, so a created database
  and its listener do not come back by themselves after a reboot.
- **One password.** SYS, SYSTEM and the PDB admin account are all given the value of `DB_SYS_PASSWORD`. Change
  the others afterwards if you need different ones.
- **Scope:** single-instance databases on file-system storage; physical standbys only (no Active Data
  Guard, fast-start failover, RAC primaries). An ASM primary can feed a file-system standby (warned).
- **Backup-based duplicate is the least verified path:** the `DUPLICATE ... FOR STANDBY BACKUP LOCATION` syntax and the
  backup contents it needs (standby controlfile, archived logs) must be checked on your release; review it with `--dry-run`.
- **No infrastructure provisioning** on any platform.
- Detection of Alibaba Cloud, OpenStack and VMware relies on common hardware identifiers; if yours
  differ, set `CLOUD_PROVIDER` explicitly.
