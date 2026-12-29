# Scenarios: which command for which job

Find the line that matches what you want to do, then follow that section. Every scenario assumes
the same groundwork, which is listed once below instead of in each section.

## Groundwork (all scenarios)

- Linux servers running Oracle Linux or RHEL 8 or 9, reachable over SSH from the control machine with a
  key (no password prompts). Log in as root, or as a user with passwordless sudo and set `SSH_USER`.
- The Oracle Database gold image zip, which dbctl does not include. Put it in `MEDIA_DIR` on every
  server, or point `MEDIA_URL` at it, or push it from the control machine with `MEDIA_PUSH_FROM`.
- The SYS password in the environment, never in a file:
  ```
  read -rs -p 'SYS password: ' DB_SYS_PASSWORD; export DB_SYS_PASSWORD; echo
  ```
  (Not needed for install only.)
- A config file: `./dbctl.sh init --workflow <name>` writes a starter `conf/dbctl.conf` from the
  matching example in `conf/examples/`. Edit it.
- Before any real run: `./dbctl.sh remote analyze`, and `--fixup` if it lists operating-system items
  you want repaired. Then the same command with `--dry-run`. Nothing is changed by either.

## Which scenario do I need?

| I want to... | Scenario |
|---|---|
| Get the Oracle software onto one or more servers, nothing else | 1 |
| Software and a database, on one or several servers | 2 |
| A database on a server that already has the software | 3 |
| A brand new primary and standby, built together | 4 |
| A standby for a database that already exists, built from my RMAN backups | 5 |
| A standby for a database that already exists, copied live from the primary | 6 |
| One more standby later | 7 |
| See what dbctl would do first | 8 |
| Recover after a failed or interrupted run | 9 |

## 1. Install only

Prepares the operating system (users, groups, packages, kernel settings, limits, firewall port)
and installs the Oracle software silently. No database is created.

```
./dbctl.sh init --workflow install
vi conf/dbctl.conf          # TARGET_HOSTS, ORACLE_VERSION, ORACLE_HOME, MEDIA_DIR, DB_ZIP
./dbctl.sh remote analyze --fixup
./dbctl.sh install --dry-run
./dbctl.sh install
```

All servers in `TARGET_HOSTS` are built at the same time. When it finishes, `$ORACLE_HOME/bin/sqlplus`
exists and the inventory is registered. Running it again changes nothing.

## 2. Install and create a database

The same as scenario 1, then one database per server with `dbca`.

```
./dbctl.sh init --workflow create
vi conf/dbctl.conf          # add DB_NAME, DATA_DEST, FRA_DEST, DB_TOTAL_MEMORY_MB, ...
./dbctl.sh create --dry-run
./dbctl.sh create
```

`DB_NAME` is the default for every server. To give each server its own name, use
`TARGET_DB_NAMES=(ORCL1 ORCL2)`, or a file `conf/hosts.d/<short host name>.conf` for server-specific
settings. Container databases are the default and 26ai requires them (`DB_CDB=1`). Set `DB_ARCHIVELOG=1`
to switch to ARCHIVELOG after creation; that needs one restart, so it also needs `--allow-restart`
when the database was not created by this run.

## 3. Create a database only

The software is already there and you only want the database. Use the create workflow and limit it to
the one step:

```
./dbctl.sh create --steps database --dry-run
./dbctl.sh create --steps database
```

`ORACLE_HOME` in the config must point at the existing installation, because dbctl runs `dbca` from
there. dbctl does not install anything in this mode, so if the software is missing you will see an error from
`dbca`, not a friendly message. Run `./dbctl.sh remote analyze` first.

## 4. New primary and new standby, together (Data Guard)

For when nothing exists yet. dbctl installs both servers, creates the primary, builds the standby
with an RMAN active duplicate, and sets up the broker.

```
./dbctl.sh init --workflow dataguard
vi conf/dbctl.conf          # PRIMARY_HOST, PRIMARY_UNIQUE_NAME, STANDBY_HOSTS, STANDBY_UNIQUE_NAMES
./dbctl.sh dataguard --dry-run
./dbctl.sh dataguard
./dbctl.sh verify
```

Order of work: software on every server at once, then the primary, then each standby in turn, then the
broker. `verify` does a log switch and confirms the standby applied it. Several standbys are supported:
list them all in `STANDBY_HOSTS` and `STANDBY_UNIQUE_NAMES` in the same order. Port 1521 must be open
between the servers, in the operating-system firewall (dbctl can do that part) and in the network
rules of your cloud or data center (it cannot).

## 5. Standby for an existing primary, from backups you already have

The primary exists and may be in production. This is the gentlest way to build a standby: the standby
server restores from backup pieces and never reads datafiles from the primary.

What you need first: a recent RMAN backup of the whole database, a control file backup, the archived
logs since then, and the backup files copied to the standby server. dbctl looks in `BACKUP_LOCATION` and in
the paths the primary recorded for the pieces (the simplest way is the same folder path on both servers).
The backup files must be readable by the `oracle` user:

```
chown -R oracle:oinstall /u01/app/oracle/backup
chmod -R u+rX,g+rX /u01/app/oracle/backup
```

Config, in the standby workflow:

```
WORKFLOW=standby
PRIMARY_HOST=server1
PRIMARY_UNIQUE_NAME=orcl
DB_NAME=orcl
STANDBY_HOSTS=(server2)
STANDBY_UNIQUE_NAMES=(orcldg)
DUPLICATE_METHOD=backup
BACKUP_STRATEGY=restore
```

Run it from the primary or another control machine, handing over the primary's password file:

```
./dbctl.sh standby --pwfile /root/orapworcl --dry-run
./dbctl.sh standby --pwfile /root/orapworcl
```

dbctl audits the primary first. If something is missing, it writes `primary_changes_<db>_<time>.sql`,
shows it, and waits. Your DBA applies it on the primary and types `Done`; dbctl audits again and goes on.
The build then runs as 14 recorded states. At the end the standby is mounted and managed recovery is
running. The broker step changes the primary's Data Guard configuration, so it only runs with
`CONFIRM_PRIMARY_CHANGES=1` and a `CHANGE_TICKET`; without them dbctl prints the `dgmgrl` commands and
your DBA runs them:

```
DGMGRL> create configuration dg_cfg as primary database is orcl connect identifier is orcl;
DGMGRL> add database orcldg as connect identifier is orcldg maintained as physical;
DGMGRL> enable configuration;
```

Then run `./dbctl.sh verify`. Two things to expect: the standby's online redo logs may need to be
dropped and re-added after the restore (the alert log shows ORA-00313 until then), and the primary's
`log_archive_dest_2` stays empty until the broker adds the standby. Details and the full list of
states are in `docs/standby-restore.md`.

## 6. Standby for an existing primary, by active duplicate

Same as scenario 5 but without a backup: RMAN copies every datafile from the running primary over the
network. Use it for small databases or a quiet network, and think about the load on the primary first.

```
DUPLICATE_METHOD=active
RMAN_RATE=50M                 # throttle each channel
```
```
CONFIRM_ACTIVE_DUPLICATE=1 CHANGE_TICKET=CHG12345 ./dbctl.sh standby --pwfile /root/orapworcl
```

dbctl refuses to start an active duplicate without `CONFIRM_ACTIVE_DUPLICATE=1`. There is no resume:
if the network drops, the run fails and you start it again from the beginning. For a large database,
scenario 5 is a better choice.

## 7. Add another standby later

Add the host and unique name to `STANDBY_HOSTS` and `STANDBY_UNIQUE_NAMES`, then run the standby
command again. Servers that are already built are detected and left alone. The broker step then adds
the new member, again only with the confirmation and ticket, or by printing the commands.

## 8. Look before you leap

| Command | What it does | Changes anything? |
|---|---|---|
| `./dbctl.sh remote analyze` | Checks OS, memory, disk, users, DNS, firewall on every server | No |
| `./dbctl.sh remote analyze --fixup` | Same, then repairs the operating-system items | Yes, OS only |
| any command with `--dry-run` | Prints every command, SQL, RMAN script and file it would use | No |
| `./dbctl.sh config show` | Shows the effective settings (passwords never shown) | No |
| `./dbctl.sh verify` | Data Guard health, includes one log switch | A log switch |

## 9. When a run fails or is interrupted

Read the last lines of the log file named in the output; the real cause is usually the first error,
not the last one. Fix the cause and run the same command again. All steps are safe to repeat.

- The restore strategy resumes from the state that failed. `RESET_JOB=1` clears its records and starts over.
- The active duplicate and the backup-based duplicate start clean every time. If the instance was left
  half built, dbctl stops and tells you to remove it (`shutdown abort`, delete the spfile and the
  files under `DATA_DEST/<unique name>`) before running again.
- If your SSH connection to a server dropped in the middle of a build, first check on that server whether
  RMAN is still running (`ps -ef | grep rman`) before starting anything. For long builds, run dbctl
  inside `tmux` or `screen` on the control machine.
- Nothing in the standby workflow changes the primary unless you confirmed it with a change ticket.
