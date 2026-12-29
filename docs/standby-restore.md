# Backup-based standby with checkpoints (`BACKUP_STRATEGY=restore`)

Version 2.6.0. Opt-in: nothing changes unless you set `BACKUP_STRATEGY=restore`. Installation, database
creation, primary + standby (`dataguard`), "existing primary, new standby" with active duplicate, and the
one-command backup duplicate (`BACKUP_STRATEGY=duplicate`, the default) work exactly as before.

## When to use it

The standby is built from RMAN backup pieces already on the standby server. The primary supplies only
metadata (the read-only audit) and later redo. Use it for large databases, or when a single RMAN
`duplicate` failed with "SPFILE not found" or "controlfile backup not found".

## Settings (workflow `standby`)

```
DUPLICATE_METHOD=backup
BACKUP_STRATEGY=restore
BACKUP_LOCATION=/u01/backup        # folder with the pieces (optional when primary_check has run: it reads the recorded paths)
PRIMARY_DBID=                      # optional; read from the primary audit when empty
RESTORE_PARALLELISM=4              # RMAN channels
RESTORE_NEWNAME=omf                # omf = files go to DATA_DEST with Oracle-managed names | none = same paths as the primary
RESTORE_VALIDATE=preview           # full = also read every piece (restore validate; slow)
RESTORE_CONTROLFILE_PIECE=         # force one piece as the standby control file backup
STANDBY_WALLET_DIR=                # TDE: folder with the copied wallet
RMAN_STALL_MINUTES=30              # stop RMAN when its log does not grow for this long (0 = never)
RMAN_TIMEOUT_MINUTES=0             # overall RMAN limit (0 = none)
RESTORE_SQL_TIMEOUT=600            # seconds per SQL*Plus call
RESET_JOB=0                        # 1 = forget the recorded states and start over (Oracle files are not touched)
```

## Run

```
./dbctl.sh standby --pwfile /path/to/orapw<SID>                 # all steps, including the primary audit and the DBA pause
./dbctl.sh deploy --role standby --index 1 --steps primary_check --pwfile ...   # audit only
./dbctl.sh deploy --role standby --index 1 --steps standby_db --pwfile ...      # restore (resumes automatically)
```

Run `primary_check` first (the `standby` command does): it saves the DBID, datafile and archived-log backup
coverage, size and encryption facts that the validation state uses. Without it the restore still runs, but
completeness, space and encryption are not checked up front.

## The 14 states

| # | State | What it does |
|---|---|---|
| 1 | BACKUP_DISCOVERY | Lists the backup folders (BACKUP_LOCATION and the paths the primary recorded), writes `backup_inventory.txt`, ranks control file candidates. File names are hints only. |
| 2 | BACKUP_VALIDATION | DBID (config, audit, or control-file-backup name; any disagreement stops), datafile coverage, archived log backups, version, free space, encryption wallet. |
| 3 | TARGET_ENVIRONMENT_CHECK | Oracle software present, backup files readable by the Oracle user, destination writable. |
| 4 | ORACLE_ENVIRONMENT_PREPARATION | Directories, password file, listener and tnsnames. |
| 5 | PFILE_GENERATION | Standby parameter file from the target environment (not copied from the primary). |
| 6 | AUXILIARY_INSTANCE_START | spfile from pfile, `startup nomount`. Never stops an instance it cannot identify. |
| 7 | CONTROLFILE_RESTORE | `set dbid; restore standby controlfile from '<piece>'; alter database mount;` Each candidate is tried until RMAN accepts one; the result must be a physical standby. |
| 8 | CATALOG_VALIDATION | `catalog start with` each folder, `list backup summary`, `report schema`, `restore database preview` (optionally `validate`). RMAN, not the file names, says whether the restore can complete. |
| 9 | DATAFILE_RESTORE | `restore database` (with `set newname for database to new` and `switch datafile all` when RESTORE_NEWNAME=omf). |
| 10 | DATABASE_RECOVERY | `recover database`. The final "unknown archived log" message (RMAN-06054) is the expected end; any other error fails the state. |
| 11 | STANDBY_CONFIGURATION | oratab, standby redo logs, redo destination back to the primary. |
| 12 | REDO_TRANSPORT_VALIDATION | Archive gap check; tells you what the primary must ship. |
| 13 | MANAGED_RECOVERY_VALIDATION | Starts managed recovery and requires the MRP process. |
| 14 | STANDBY_CREATION_COMPLETED | Writes `summary.txt`. |

Statuses: PENDING, RUNNING, COMPLETED, FAILED. Records live in `<REPORT_DIR>/jobs/<primary>_<standby>/`
(`states/<STATE>.rec`, one log per state, `backup_inventory.txt`, `summary.txt`). A failed state stops all later states.

## Resume

Run the same command again. Completed states are skipped. The control file is not restored again if the
instance is already a mounted standby; RMAN's `restore database` skips datafiles that are already restored.
dbctl refuses to overwrite datafiles it did not restore in this job and never stops a running instance it
cannot identify. `RESET_JOB=1` clears only the records.

## Primary

The primary is never changed by this workflow. Redo transport needs the parameter-change file from
`primary_check` (applied by the DBA at the `Done` prompt) or the broker step.

## Rollback

* Switch back: remove `BACKUP_STRATEGY` (default `duplicate`). The original sources are in `orig/`.
* Undo a failed restore: `shutdown abort` the standby instance, delete its spfile and the files under
  `DATA_DEST/<db_unique_name>`, remove the `jobs/<job>` folder or set `RESET_JOB=1`, run again.

## Not verified on a real system

The RMAN commands follow the Oracle 19c Backup and Recovery documentation, but the automated tests use mock
RMAN and SQL*Plus; they prove dbctl's sequencing, state handling, resume and error paths, not Oracle's
behaviour. Verify on a non-production 19c pair and a 26ai pair before relying on it, in particular:
`set newname for database to new` with `switch datafile all`; the exact `restore database preview` output;
the `RMAN-06054` end of recovery; and name conversion when the primary and standby paths differ.
No Oracle-version-specific RMAN differences between 19c and 26ai were identified, so the same commands are
used for both. ASM is not supported yet.
