#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: database - create a database (standalone, or the Data Guard primary).
# shellcheck shell=bash

# A marker file records that dbctl itself created this database.
db_marker() { echo "${ORACLE_HOME}/dbs/.dbctl_created_${ORACLE_SID}"; }

# A database that exists but was not created by dbctl is "adopted": dbctl will not restart it
# unless the operator consents (--allow-restart / ALLOW_RESTART=1).
db_adopted() { db_exists && [[ ! -f "$(db_marker)" ]]; }

require_restart_consent() {
  local why="$1"
  if (( ALLOW_RESTART )); then return 0; fi
  if (( DRY_RUN )); then
    if db_adopted; then log_warn "database ${ORACLE_SID} was not created by dbctl: a real run needs --allow-restart to ${why}"; fi
    return 0
  fi
  if db_adopted; then
    die "refusing to restart database ${ORACLE_SID} to ${why}: it was not created by dbctl. Re-run with --allow-restart (or ALLOW_RESTART=1) if a restart is acceptable."
  fi
}

create_database() {
  local fra_mb=$((FRA_SIZE_GB * 1024)) init="db_unique_name=${THIS_UNIQUE}"
  local -a extra=()
  if [[ -n "$DBCA_INIT_PARAMS" ]]; then init+=",${DBCA_INIT_PARAMS}"; fi
  local -a args=(
    dbca -silent -createDatabase
    -templateName "$DB_TEMPLATE"
    -gdbName "$DB_NAME" -sid "$ORACLE_SID"
    -characterSet "$DB_CHARSET" -nationalCharacterSet "$DB_NCHARSET"
    -databaseType "$DB_TYPE" -automaticMemoryManagement false
    -totalMemory "$DB_TOTAL_MEMORY_MB"
    -storageType FS -datafileDestination "$DATA_DEST"
    -recoveryAreaDestination "$FRA_DEST" -recoveryAreaSize "$fra_mb"
    -emConfiguration NONE -ignorePreReqs
    -initParams "$init"
  )
  if [[ "$DB_CDB" == "1" ]]; then
    args+=(-createAsContainerDatabase true -numberOfPDBs "$DB_PDB_COUNT" -pdbName "$PDB_NAME")
  else
    args+=(-createAsContainerDatabase false)
  fi
  if [[ -n "$DBCA_EXTRA_ARGS" ]]; then
    read -ra extra <<<"$DBCA_EXTRA_ARGS"
    args+=("${extra[@]}")
  fi

  log_info "creating database ${DB_NAME} (db_unique_name ${THIS_UNIQUE}); this takes several minutes"
  if [[ "$DBCA_PASSWORD_MODE" == "arg" ]]; then
    log_warn "DBCA_PASSWORD_MODE=arg: passwords are visible in the process list during dbca"
    args+=(-sysPassword "$DB_SYS_PASSWORD" -systemPassword "$DB_SYS_PASSWORD")
    if [[ "$DB_CDB" == "1" ]]; then args+=(-pdbAdminPassword "$DB_SYS_PASSWORD"); fi
    as_oracle "${args[@]}"
  else
    # dbca prompts for SYS, SYSTEM (and PDB admin) passwords when none are given
    if (( DRY_RUN )); then
      as_oracle "${args[@]}"
    else
      printf '%s\n%s\n%s\n' "$DB_SYS_PASSWORD" "$DB_SYS_PASSWORD" "$DB_SYS_PASSWORD" | as_oracle "${args[@]}"
    fi
  fi
}

ensure_instance_open() {
  local st=""
  st="$(sql_value 'select status from v$instance;')" || st=""
  case "$st" in
    OPEN) log_info "instance ${ORACLE_SID} is open" ;;
    MOUNTED) sql_exec "alter database open;" ;;
    *) sql_exec "startup;" ;;
  esac
}

enable_archivelog() {
  local v=""
  v="$(sql_value 'select log_mode from v$database;')" || v=""
  if [[ "$v" != "ARCHIVELOG" ]]; then
    require_restart_consent "enable ARCHIVELOG mode"
    log_info "enabling ARCHIVELOG mode (restarts the database)"
    sql_exec "shutdown immediate
startup mount
alter database archivelog;
alter database open;"
  else
    log_info "database already in ARCHIVELOG mode"
  fi
}

step_database() {
  log_section "database on ${THIS_HOST} (${THIS_UNIQUE})"
  [[ -n "$DB_NAME" ]] || die "DB_NAME is required for the database step"
  require_password
  net_config
  if db_exists; then
    log_info "database ${ORACLE_SID} already exists; skipping dbca"
    if db_adopted; then log_warn "database ${ORACLE_SID} was not created by dbctl; it will not be restarted without --allow-restart"; fi
  else
    create_database
    as_oracle touch "$(db_marker)"
  fi
  ensure_instance_open
  if [[ "$WORKFLOW" != "dataguard" && "$DB_ARCHIVELOG" == "1" ]]; then enable_archivelog; fi
}
