# Changelog

## 2.7.0

First public release, under the Apache License 2.0.

- The whole tool is free and open source. The license-file system was removed: there are no keys, no limits and no
  `license` command.
- `analyze --fixup` now prints what it will change on the operating system before it starts, and says it installs no
  Oracle software and creates no database. `remote analyze` says that it copies the toolkit and config to each server.
- Tests: the mock primary no longer reports `/etc/passwd` as its backup piece, so the suite also passes for a normal
  user (it failed in CI on `/etc/sudoers`).
- Standby for an existing primary, including `BACKUP_STRATEGY=restore` (a checkpointed 14-state restore from RMAN
  backup pieces), with `USE_BROKER=0` supported.
- Fixed: a command that failed in the middle of a step was ignored, because steps run with `set -e` switched off.
  A failed `runInstaller` or `dbca` could be reported as success, and a failed installer was then marked as
  done. A failing command now stops the run with a clear message. The few places that carry on after a failure
  on purpose say so explicitly.
- Fixed: after a failed `runInstaller` the next run skipped the installer (the gold-image zip already contains
  `bin/oracle`). dbctl now treats a home as installed only when it is registered in the Oracle inventory or its own
  marker file exists.
- Fixed: the 26ai preinstall package name. It is `oracle-ai-database-preinstall-26ai` (the old default was
  `oracle-database-preinstall-26ai`, which does not exist).
- Fixed: an uninstallable preinstall package was shown as an `ERROR` line although the run carried on; it is now a
  warning with advice.
- New documentation: `docs/scenarios.md`, `docs/architecture.md`, `docs/standby-restore.md`.
