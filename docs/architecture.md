# How dbctl is put together

This page explains what dbctl does when you run it, which machine does what, and why a few things
are done the way they are. If you only want to use the tool, the README and `docs/scenarios.md` are
enough. Read this one when you want to know what will happen to your servers before you let it run,
or when you want to change the code.

## What it is

dbctl is a set of Bash scripts. There is no daemon, no agent, no database of its own and no
package you have to install on the servers first. You keep one copy on a "control machine" (your
laptop, a jump host, or just the primary server) and it reaches the other servers over SSH. On each
server it copies itself into a directory in the SSH user's home, runs there, and leaves the files
behind so a second run can pick up where the first one stopped.

It never calls a cloud API. If you can SSH to a Linux server, dbctl can build on it, whether that
server is a physical box, a VMware guest or an instance in a cloud. It does not create the server,
the disks or the network rules. You do that part yourself.

## The machines involved

```
                       SSH (key based, no password prompts)
   +------------------+  ------------------------------->  +-----------+
   |  control machine |                                     |  server 1 |
   |                  |  ------------------------------->  +-----------+
   |  ./dbctl.sh ...  |                                     |  server 2 |
   +------------------+                                     +-----------+
          |
          |  Oracle Net (SELECT only, standby workflow only)
          v
   +------------------+
   | existing primary |   dbctl never logs in to this one over SSH
   +------------------+
```

The control machine can also be one of the servers. For example, in the standby workflow you can
run dbctl on the primary host, and it will SSH to the standby host. What you cannot do is run
`deploy --role standby` on the primary: that option tells the local copy to behave as the
standby, and dbctl will stop with a message that this machine is the primary.

Each command has a local form (`--local`, or `deploy`) that runs on the current machine only, and a
remote form (`remote deploy`, or one of the shortcuts `install`, `create`, `dataguard`, `standby`)
that runs it everywhere over SSH. The remote form is just the local form started over SSH, once
per server, with the right `--role` and `--index` options.

## Layout of the source

| Path | What is in it |
|---|---|
| `dbctl.sh` | Entry point. Parses the command line, loads the libraries, picks the command. |
| `lib/common.sh` | Logging, `die`, running commands as root or as the Oracle user, SQL helpers, template rendering. |
| `lib/config.sh` | Defaults, validation, the server model, which steps belong to which workflow. |
| `lib/preflight.sh` | The checks behind `analyze`, and the `--fixup` repairs for the operating system. |
| `lib/os_prep.sh`, `lib/software.sh` | Packages, users, kernel settings, volumes, hostname checks; media handling and the silent install. |
| `lib/network.sh`, `lib/cloud.sh` | Listener, tnsnames and firewall; platform detection and the hints per platform. |
| `lib/database.sh` | Database creation with `dbca`, ARCHIVELOG, the marker that says "dbctl created this". |
| `lib/primary.sh`, `lib/standby.sh`, `lib/broker.sh` | Data Guard: parameters on a new primary, the standby build (RMAN duplicate), the broker. |
| `lib/primary_check.sh` | Read-only audit of an existing primary, and the change script it writes. |
| `lib/jobstate.sh`, `lib/restore.sh` | The checkpointed "restore from backup" strategy for standbys. |
| `lib/remote.sh` | SSH orchestration: copying the tool, ordering the phases, running steps on each server. |
| `templates/` | Response files, listener.ora, tnsnames.ora, init files. `@@NAME@@` markers are filled in when rendered. |
| `conf/examples/` | One commented example config per workflow. |
| `tests/` | The automated suite and the mock Oracle tools it runs against. |
| `packaging/` | The RPM spec and the scripts that build it. |

## Workflows and steps

Everything dbctl does is a step. A workflow is just an ordered list of steps, and the list can be
overridden with `--steps`.

| Workflow | Steps, in order | Where each runs |
|---|---|---|
| `install` | `os_prep`, `software` | every server |
| `create` | `os_prep`, `software`, `database` | every server |
| `dataguard` | `os_prep`, `software`, `database`, `dg_primary`, `standby_db`, `broker`, `verify` | primary first, then each standby, then broker and verify from the primary |
| `standby` | `os_prep`, `software`, `primary_check`, `standby_db`, optionally `broker`, `verify` | standby servers only; the primary is external |

Two details that surprise people. First, "database creation only" is not a separate workflow. You
run the `create` workflow with `--steps database`, and it skips the OS and software steps. Second,
in the `standby` workflow the only servers in the config are the standbys. The primary is described
by a handful of settings (`PRIMARY_HOST`, `PRIMARY_UNIQUE_NAME` and so on) but is never a node, which is
why it is never touched by an SSH session.

A command that fails stops the run at once, with the command and the tail of the log on screen; there is no
"continue and hope" mode, apart from a few places that say so in a comment (for example, a package that may not
exist). Every step is written so that running it twice is harmless. Users that exist are left alone,
files that already have the right content are not rewritten, a database that exists is not
created again. A database that dbctl did not create is never restarted unless you pass
`--allow-restart`; the only thing that needs it is switching a database to ARCHIVELOG mode.

## What happens during a run

### install and create

The control machine copies the toolkit (and optionally the Oracle zip) to every server, then starts
the workflow on all servers at the same time, because the servers do not depend on each other.
`REMOTE_PARALLEL=0` makes it go one at a time.

```
phase 0   copy toolkit (and media) to every server
phase 1   deploy <workflow> on every server, in parallel
```

### dataguard (new primary and new standbys)

Here order matters, so the phases are sequential.

```
phase 0   copy toolkit and media
phase 1   pre-flight, OS preparation and software, all servers in parallel
phase 2   primary: create the database, set the Data Guard parameters
phase 3   fetch the primary's password file, then build each standby with an RMAN
          active duplicate, one after another
phase 4   broker configuration, then verify (log switch and apply check)
```

### standby (standbys for a primary that already exists)

This is the careful one, because the primary may be a production system.

```
phase 0   copy toolkit and media to the standby servers
phase 1   pre-flight, OS preparation and software on the standbys
phase 2   audit the primary over Oracle Net (SELECT statements only)
          - writes primary_audit_<db>_<time>.txt  and  primary_changes_<db>_<time>.sql
          - if something is missing, stops and waits until the DBA says "Done", then audits again
phase 3   build the standby: by RMAN restore from backup pieces, by backup-based duplicate,
          or by active duplicate; one standby at a time unless STANDBY_PARALLEL=1
phase 4   broker and verify, from the first standby; only with CONFIRM_PRIMARY_CHANGES=1
          and a change ticket, otherwise the dgmgrl commands are printed for the DBA
```

The rules behind that are worth stating plainly, because they are the reason the workflow looks
cautious.

- dbctl does not log in to the primary's operating system. All it does there is connect with
  SQL*Net as SYSDBA and run SELECT statements. That shows in the primary's own audit trail.
- Anything the primary needs (force logging, standby redo logs, parameters) goes into the change
  script. By default that script is only written. It is applied by dbctl only if you set
  `PRIMARY_CHANGES=apply`, `CONFIRM_PRIMARY_CHANGES=1` and a `CHANGE_TICKET`. Things that need a
  restart are never applied.
- An active duplicate reads every datafile of the primary over the network, so it needs
  `CONFIRM_ACTIVE_DUPLICATE=1`. Using `RMAN_RATE` to throttle it is strongly advised.
- The standby host name is checked and never changed. If the machine you are on is the primary,
  dbctl refuses to continue.

### The restore strategy

With `BACKUP_STRATEGY=restore` the standby is built from existing backup pieces instead of a
duplicate command. The work is split into 14 named states, from backup discovery through control
file restore, datafile restore and recovery to a check that managed recovery is running. Each state
writes a small record under `<REPORT_DIR>/jobs/<primary>_<standby>/states/`. If a state fails, you fix
the cause and run the same command; completed states are skipped and the failed one starts again.
RMAN output goes to one log per state, and a watchdog stops RMAN if its log has not grown for
`RMAN_STALL_MINUTES` (30 by default). The details are in `docs/standby-restore.md`.

## Configuration

Settings are shell variables in `conf/dbctl.conf`, which dbctl sources, so keep that file owned by
the deploy user and not writable by others. A setting can come from five places; later ones win.

1. built-in defaults
2. `conf/dbctl.conf`
3. `TARGET_DB_NAMES=(...)`, a database name per server
4. `conf/hosts.d/<short host name>.conf`, for one server only
5. `--set KEY=VALUE` on the command line

`./dbctl.sh config show --role standalone --index 2` prints the effective values for one server.

The SYS password is the one value that is never in a file. It is read from the environment
variable `DB_SYS_PASSWORD`, sent to remote servers on the SSH standard input, and given to
`sqlplus`, `rman` and `dgmgrl` on their standard input. It does not appear in a process list, a
log, a report or a generated script. Download URLs for installation media are reduced to host and
file name in logs, because pre-signed URLs carry secrets.

## Logs and files left behind

| What | Where |
|---|---|
| Run log, one per operation | `logs/<time>_<host>_<operation>.log` (mode 600) |
| Primary audit and change script | `REPORT_DIR` (defaults to the log directory) |
| Restore job state | `<REPORT_DIR>/jobs/<primary>_<standby>/` |
| Toolkit copy on a server | `~/dbctl/` of the SSH user (`REMOTE_DIR`) |
| "dbctl created this database" marker | `$ORACLE_HOME/dbs/.dbctl_created_<SID>` |

Every command, SQL statement and dgmgrl command goes to the log. The screen only shows results,
unless you add `-v` or `--dry-run`.

## Dry run, analyze and verify

`analyze` is read-only. It checks the operating system, memory, disks, users, kernel settings,
firewall and so on, and with `--fixup` it repairs the operating-system items. `--dry-run` can be
added to any command; it prints every command, SQL statement, RMAN script and file that would be
used and changes nothing. `verify` checks a Data Guard configuration by asking the broker, doing a
log switch and comparing apply on each standby.

## How it is tested, and what that does and does not prove

The automated suite (`bash tests/run_tests.sh`, about four minutes) runs the real scripts against mock
versions of `sqlplus`, `rman`, `dbca`, `dgmgrl`, `runuser` and the operating-system tools. It checks
workflows, step ordering, overrides, SSH handling, the restore state machine, that secrets never
reach a log or a command line. `make lint` runs ShellCheck.

What the mocks cannot tell you is whether Oracle accepts the commands. dbctl follows the
documented syntax for 19c and 26ai, and the standby build from backup pieces has been run
successfully on one real pair of 26ai servers. Everything else (install and create on real
systems, active duplicate, 19c, other storage layouts) should be treated as untested until you
have tried it on a lab pair. That is why the first thing the README recommends is a dry run and a
throw-away build.

## Limits by design

Single-instance databases on file-system storage, physical standbys only. No RAC primaries, no
Active Data Guard, no fast-start failover. An ASM primary can feed a file-system standby, with a
warning. dbctl does not provision machines or networks, and it does not ship Oracle software.
