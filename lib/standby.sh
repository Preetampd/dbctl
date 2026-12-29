#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: standby_db - build a physical standby with RMAN active duplicate.
# shellcheck shell=bash

# Place the primary's password file on this node (staged by `dbctl remote` or supplied by --pwfile).
standby_place_pwfile() {
  local dest="${ORACLE_HOME}/dbs/orapw${ORACLE_SID}"
  if [[ -f "$dest" ]]; then log_info "password file present: ${dest}"; return 0; fi
  if (( DRY_RUN )); then
    log_info "would install password file from ${PWFILE_SRC:-<--pwfile>} to ${dest}"
    return 0
  fi
  [[ -n "${PWFILE_SRC:-}" && -r "$PWFILE_SRC" ]] \
    || die "no password file at ${dest}. Copy the primary's orapw${ORACLE_SID} here or pass --pwfile <file>."
  as_root install -D -m 640 -o "$OS_USER" -g "$OINSTALL_GROUP" "$PWFILE_SRC" "$dest"
}

standby_prepare_dirs() {
  ensure_tree "$DATA_DEST" 750
  ensure_tree "$FRA_DEST" 750
  ensure_tree "${ORACLE_BASE}/admin/${THIS_UNIQUE}/adump" 750
  # the standby gets its own control files (the copied spfile would point at the primary's paths)
  ensure_tree "${DATA_DEST}/${THIS_UNIQUE}" 750
  ensure_tree "${FRA_DEST}/${THIS_UNIQUE}" 750
}

# True when the standby gets its parameters from a pfile that dbctl writes before the restore.
standby_spfile_created() {
  [[ "$WORKFLOW" == "standby" && "$DUPLICATE_METHOD" == "backup" && "$STANDBY_SPFILE" == "create" ]]
}

# Values for init_standby.ora.tpl
standby_pfile_vars() {
  local u
  STBY_DG_CONFIG="$PRIMARY_UNIQUE_NAME"; STBY_FAL="$PRIMARY_UNIQUE_NAME"
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    STBY_DG_CONFIG+=",${u}"
    if [[ "$u" != "$THIS_UNIQUE" ]]; then STBY_FAL+=",${u}"; fi
  done
  STBY_DEST2="$(standby_dest_to_primary)"
  STBY_EXTRA=""
  if [[ "$DB_CDB" == "1" ]]; then STBY_EXTRA+="enable_pluggable_database=TRUE"$'\n'; fi
  if [[ -n "$STANDBY_COMPATIBLE" ]]; then STBY_EXTRA+="compatible='${STANDBY_COMPATIBLE}'"$'\n'; fi
  STBY_EXTRA="${STBY_EXTRA%$'\n'}"
  if [[ -z "$STBY_EXTRA" ]]; then STBY_EXTRA="# (no extra parameters)"; fi
}

standby_start_aux() {
  local pfile="${ORACLE_HOME}/dbs/init${ORACLE_SID}.ora" l
  if standby_spfile_created; then
    # parameters first, then the spfile, then the instance: RMAN restores into it and needs no SPFILE backup
    standby_pfile_vars
    if (( DRY_RUN )); then
      init_workdir
      render_template "${DBCTL_HOME}/templates/init_standby.ora.tpl" "${WORK_DIR}/init_standby.preview"
      log_info "parameter file that would be written to ${pfile}:"
      while IFS= read -r l; do log_info "    | ${l}"; done <"${WORK_DIR}/init_standby.preview"
    else
      install_file "${DBCTL_HOME}/templates/init_standby.ora.tpl" "$pfile" 640 "$OS_USER" "$OINSTALL_GROUP"
    fi
    sql_exec "shutdown abort;
create spfile from pfile='${pfile}';
startup nomount;"
    return 0
  fi
  install_file "${DBCTL_HOME}/templates/init_aux.ora.tpl" "$pfile" 640 "$OS_USER" "$OINSTALL_GROUP"
  sql_exec "startup force nomount pfile='${pfile}';"
}

# log_archive_dest_2 on a standby: ship redo back to the primary (used after a switchover).
standby_dest_to_primary() {
  local d="SERVICE=${PRIMARY_UNIQUE_NAME} ${REDO_TRANSPORT}"
  if [[ "$REDO_TRANSPORT" == "SYNC" ]]; then d+=" AFFIRM"; fi
  printf '%s VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=%s' "$d" "$PRIMARY_UNIQUE_NAME"
}

standby_rman_script() {
  local cfg="$PRIMARY_UNIQUE_NAME" fal="$PRIMARY_UNIQUE_NAME" u n i ch="" clear="" nstby=${#STANDBY_UNIQUE_NAMES[@]}
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    cfg+=",${u}"
    if [[ "$u" != "$THIS_UNIQUE" ]]; then fal+=",${u}"; fi
  done
  local rate="" conn dup tail=""
  if [[ -n "$RMAN_RATE" ]]; then rate=" rate ${RMAN_RATE}"; fi
  for (( i=1; i<=RMAN_PARALLELISM; i++ )); do
    if [[ "$DUPLICATE_METHOD" == "backup" ]]; then
      # backup-based: the primary is not contacted at all, so only auxiliary channels exist
      ch+="  allocate auxiliary channel a${i} type disk;
"
    else
      # RMAN_RATE throttles what the primary reads, to protect a busy production server
      ch+="  allocate channel p${i} type disk${rate};
  allocate auxiliary channel a${i} type disk;
"
    fi
  done
  if [[ "$DUPLICATE_METHOD" == "backup" && "$BACKUP_SOURCE" == "location" ]]; then
    # no connection to the primary: RMAN learns where the backups are from the BACKUP LOCATION clause
    conn=""
    dup="duplicate database for standby"
    tail="    backup location '${BACKUP_LOCATION}'
"
  elif [[ "$DUPLICATE_METHOD" == "backup" ]]; then
    # target connection (metadata only, no datafile is read from the primary): RMAN takes the list of backups from
    # the primary's control file; the pieces must be readable here under the same path they have on the primary
    conn="connect target sys/\"${DB_SYS_PASSWORD}\"@${PRIMARY_UNIQUE_NAME}
"
    dup="duplicate target database for standby dorecover"
  else
    conn="connect target sys/\"${DB_SYS_PASSWORD}\"@${PRIMARY_UNIQUE_NAME}
"
    dup="duplicate target database for standby from active database dorecover"
  fi
  # the spfile is copied from the primary: reset the destinations that point at standbys.
  # dest_2 is then set to point back at the primary (see below); dest_3.. stay empty.
  for (( n=3; n<=nstby+1; n++ )); do
    clear+="    set log_archive_dest_${n}=''
"
  done
  if standby_spfile_created; then
    # the spfile already exists (written by dbctl before this script): nothing to set here
    cat <<EOF
${conn}connect auxiliary sys/"${DB_SYS_PASSWORD}"@${THIS_UNIQUE}
run {
${ch}  ${dup}
${tail}    nofilenamecheck;
}
EOF
    return 0
  fi
  # Active duplicate: the channel runs on the PRIMARY and connects to this standby with the string given here.
  # The primary resolves it with ITS tnsnames.ora, which dbctl does not manage, so use a plain host:port/service
  # string (no alias needed on the primary).
  local aux="${THIS_UNIQUE}"
  if [[ "$DUPLICATE_METHOD" == "active" && "$WORKFLOW" == "standby" ]]; then
    aux="${THIS_IP:-${THIS_HOST}}:${LISTENER_PORT}/${THIS_UNIQUE}"
  fi
  # A smaller server than the primary: the SGA copied from the primary may not fit. STANDBY_SGA/STANDBY_PGA replace it.
  local mem=""
  if [[ "$STANDBY_SGA_EXPLICIT" == "1" ]]; then
    mem="    set memory_target='0'
    set sga_max_size='${STANDBY_SGA}'
    set sga_target='${STANDBY_SGA}'
    set pga_aggregate_target='${STANDBY_PGA}'
"
  fi
  cat <<EOF
${conn}connect auxiliary sys/"${DB_SYS_PASSWORD}"@${aux}
run {
${ch}  ${dup}
${tail}    spfile
    set db_unique_name='${THIS_UNIQUE}'
    set log_archive_config='DG_CONFIG=(${cfg})'
    set log_archive_dest_1='LOCATION=USE_DB_RECOVERY_FILE_DEST VALID_FOR=(ALL_LOGFILES,ALL_ROLES) DB_UNIQUE_NAME=${THIS_UNIQUE}'
    set log_archive_dest_2='$(standby_dest_to_primary)'
    set log_archive_dest_state_2='ENABLE'
${clear}    set fal_server='${fal}'
    set standby_file_management='AUTO'
${mem}    set audit_file_dest='${ORACLE_BASE}/admin/${THIS_UNIQUE}/adump'
    set control_files='${DATA_DEST}/${THIS_UNIQUE}/control01.ctl','${FRA_DEST}/${THIS_UNIQUE}/control02.ctl'
    set dg_broker_start='TRUE'
    set db_create_file_dest='${DATA_DEST}'
    set db_recovery_file_dest='${FRA_DEST}'
    set db_recovery_file_dest_size='${FRA_SIZE_GB}G'
    nofilenamecheck;
}
EOF
}

# Existing production primary: an active duplicate reads every datafile of the primary over the network.
# Make that an explicit, recorded decision. A backup-based duplicate does not touch the primary.
# Cheap look at the backup folder before RMAN starts (piece names are chosen by the DBA, so this is a heuristic:
# an SPFILE backup piece is small and contains the parameter text).
standby_backup_precheck() {
  local n spf unreadable
  n="$(find "$BACKUP_LOCATION" -maxdepth 1 -type f 2>/dev/null | wc -l)"
  unreadable="$(find "$BACKUP_LOCATION" -maxdepth 1 -type f ! -readable 2>/dev/null | wc -l)"
  log_info "backup folder ${BACKUP_LOCATION}: ${n} file(s)"
  if (( unreadable > 0 )); then
    log_warn "${unreadable} file(s) in ${BACKUP_LOCATION} cannot be read by $(id -un): chown -R ${OS_USER}:${OS_GROUP:-oinstall} ${BACKUP_LOCATION}"
  fi
  # Without a connection to the primary RMAN finds the control file backup by its autobackup name c-<DBID>-<date>-<nn>
  if find "$BACKUP_LOCATION" -maxdepth 1 -type f -name 'c-[0-9]*-[0-9]*-[0-9A-Fa-f][0-9A-Fa-f]*' 2>/dev/null | grep -q .; then
    chk PASS ctl-backup "control file backup with an autobackup name (c-<DBID>-...) found"
  else
    chk WARN ctl-backup "no control file backup named like c-<DBID>-<date>-<nn> in ${BACKUP_LOCATION}; RMAN may stop with a control-file-backup-not-found error. On the primary: RMAN> backup current controlfile for standby format '${BACKUP_LOCATION}/%F';  and copy it here"
  fi
  if standby_spfile_created; then
    log_info "STANDBY_SPFILE=create: dbctl writes the parameters and the spfile itself; no SPFILE backup is needed"
    return 0
  fi
  spf="$(find "$BACKUP_LOCATION" -maxdepth 1 -type f -size -20M -print0 2>/dev/null | xargs -0 -r grep -als -m1 'db_name' 2>/dev/null | head -n1 || true)"
  if [[ -n "$spf" ]]; then
    chk PASS spfile-backup "SPFILE backup piece found: ${spf##*/}"
  else
    chk WARN spfile-backup "no SPFILE backup piece found in ${BACKUP_LOCATION}; the duplicate would stop. On the primary: RMAN> backup spfile format '${BACKUP_LOCATION}/spfile_%U';  and copy it here"
  fi
}

standby_duplicate_gate() {
  [[ "$WORKFLOW" == "standby" ]] || return 0
  if [[ "$DUPLICATE_METHOD" == "backup" && "$BACKUP_SOURCE" == "target" ]]; then
    log_info "backup-based duplicate: RMAN reads the primary's backup records (no datafile is read from the primary) and the pieces from this server, at the paths recorded on the primary. primary_check verifies that they are here"
    return 0
  fi
  if [[ "$DUPLICATE_METHOD" == "backup" ]]; then
    log_info "backup-based duplicate from ${BACKUP_LOCATION}: the primary is not read by RMAN"
    if (( ! DRY_RUN )); then
      compgen -G "${BACKUP_LOCATION}/*" >/dev/null || die "BACKUP_LOCATION ${BACKUP_LOCATION} is empty or unreadable on this server"
      standby_backup_precheck
    fi
    return 0
  fi
  if [[ -z "$RMAN_RATE" ]]; then log_warn "RMAN_RATE is not set: the active duplicate will read the primary at full speed (set e.g. RMAN_RATE=50M)"; fi
  if (( DRY_RUN )); then log_info "an active duplicate needs CONFIRM_ACTIVE_DUPLICATE=1 (and ideally CHANGE_TICKET) on a real run"; return 0; fi
  if [[ "$CONFIRM_ACTIVE_DUPLICATE" != "1" ]]; then
    die "active duplicate reads the whole primary (${PRIMARY_UNIQUE_NAME}) over the network. Use DUPLICATE_METHOD=backup, or confirm with CONFIRM_ACTIVE_DUPLICATE=1 (CHANGE_TICKET=<id> is recorded in the log)."
  fi
  log_warn "active duplicate from production primary ${PRIMARY_UNIQUE_NAME} confirmed${CHANGE_TICKET:+ under change ${CHANGE_TICKET}}${RMAN_RATE:+, throttled to ${RMAN_RATE}/s per channel}"
}

standby_duplicate() {
  log_info "RMAN ${DUPLICATE_METHOD} duplicate ${PRIMARY_UNIQUE_NAME} -> ${THIS_UNIQUE}; this can take a long time"
  if (( DRY_RUN )); then
    log_cmd "RUN(${OS_USER}): rman  (script on stdin, password not shown)"
    DB_SYS_PASSWORD="<hidden>" standby_rman_script | sed 's/^/    | /' | while IFS= read -r l; do log_info "$l"; done
    return 0
  fi
  if ! standby_rman_script | RUN_TOLERATE=1 as_oracle rman; then
    standby_rman_hint
    die "RMAN duplicate failed (details above and in ${CUR_LOG:-the log}). Nothing on the primary was changed; fix the cause and run the standby step again (it starts clean)."
  fi
}

# Translate the usual RMAN failures into an action. Reads the log, never prints connect strings.
standby_rman_hint() {
  local errs l
  [[ -n "${CUR_LOG:-}" && -r "$CUR_LOG" ]] || return 0
  errs="$(grep -E 'RMAN-[0-9]+|ORA-[0-9]+' "$CUR_LOG" | tail -n 8 || true)"
  [[ -n "$errs" ]] || return 0
  log_error "RMAN reported:"
  while IFS= read -r l; do log_error "  ${l}"; done <<<"$errs"
  case "$errs" in
    *RMAN-05579*) log_error "  => RMAN cannot identify the control file backup by searching ${BACKUP_LOCATION:-the backup folder}. Oracle's documented, more reliable way: BACKUP_SOURCE=target (default). RMAN then takes the backup list from the primary's records, and the pieces must be on this server under the SAME path as on the primary (copy /u01/backup/* to /u01/backup here). With BACKUP_SOURCE=location the folder must hold: a full backup of every datafile, a control file backup, the archived logs and backups of ONE database only" ;;
    *RMAN-05569*|*"SPFILE backup not found"*) log_error "  => RMAN found no SPFILE backup there. Preferred: BACKUP_SOURCE=target (pieces at the same path on this server). Otherwise, on the primary run: RMAN> backup spfile format '${BACKUP_LOCATION:-<BACKUP_LOCATION>}/spfile_%U';  then copy it to ${BACKUP_LOCATION:-BACKUP_LOCATION} on this server" ;;
    *RMAN-05501*RMAN-05517*|*RMAN-05517*) log_error "  => files already exist on the standby: clear DATA_DEST/FRA_DEST of ${THIS_UNIQUE} from a failed earlier attempt" ;;
    *ORA-01017*) log_error "  => wrong SYS password, or the password file on the standby is not the primary's (use --pwfile with the primary's orapw file)" ;;
    *ORA-27104*|*ORA-27102*|*ORA-00845*) log_error "  => the standby instance cannot start with the SGA copied from the primary: this server's shared memory limits or RAM are too small. Check kernel.shmmax, kernel.shmall (pages), /dev/shm and free RAM, or set STANDBY_SGA=<size that fits> (and STANDBY_PGA) in the config" ;;
    *ORA-32004*) log_error "  => ORA-32004 is only a warning about deprecated parameters copied from the primary; the line before it is the real error" ;;
    *ORA-17627*|*ORA-17629*) log_error "  => the PRIMARY could not connect to this standby (an active duplicate connects from the primary). Check: the primary can resolve ${THIS_HOST} (DNS or its /etc/hosts), port ${LISTENER_PORT} is open from the primary to this server, and the standby listener is running (lsnrctl status). If the error says an alias is missing, add ${THIS_UNIQUE} to the primary's tnsnames.ora" ;;
    *ORA-12514*|*ORA-12154*|*ORA-12541*) log_error "  => cannot reach a service: run tnsping for the primary and for ${THIS_UNIQUE}; the standby listener must have the static entry (dbctl wrote it)" ;;
    *RMAN-06054*|*RMAN-06026*|*RMAN-06023*|*RMAN-06004*) log_error "  => RMAN cannot find a backup it needs (a datafile or archived log piece): with BACKUP_SOURCE=target every piece listed by 'list backup' on the primary must exist under the same path on this server; with BACKUP_SOURCE=location BACKUP_LOCATION must contain the datafile backup, the standby controlfile backup and the archived logs" ;;
    *RMAN-05001*) log_error "  => files already exist on the standby: clear DATA_DEST/FRA_DEST of ${THIS_UNIQUE} from a failed earlier attempt" ;;
    *RMAN-05501*) log_error "  => RMAN aborted the duplicate; the line above it (RMAN-05xxx) is the real cause" ;;
    *ORA-19504*|*ORA-27040*|*ORA-19510*) log_error "  => cannot create files on the standby: check ${DATA_DEST} and ${FRA_DEST} exist, are owned by ${OS_USER} and have space" ;;
    *ORA-19809*|*ORA-19804*) log_error "  => recovery area full: raise FRA_SIZE_GB or free space in ${FRA_DEST}" ;;
    *ORA-01031*) log_error "  => SYS cannot log in over the network: check the password file and remote_login_passwordfile=EXCLUSIVE on both sides" ;;
  esac
}

standby_post() {
  local role=""
  if ! grep -q "^${ORACLE_SID}:" "$ORATAB" 2>/dev/null; then
    log_info "adding ${ORACLE_SID} to ${ORATAB}"
    if (( ! DRY_RUN )); then printf '%s\n' "${ORACLE_SID}:${ORACLE_HOME}:N" | as_root tee -a "$ORATAB"; fi
  fi
  role="$(sql_value 'select database_role from v$database;')" || role=""
  if (( DRY_RUN )); then return 0; fi
  if [[ "$role" != "PHYSICAL STANDBY" ]]; then
    die "database ${THIS_UNIQUE} reports role '${role}', expected PHYSICAL STANDBY"
  fi
  log_info "standby ${THIS_UNIQUE} is a PHYSICAL STANDBY"
  # make sure standby redo logs exist (needed for real-time apply and after a switchover)
  sql_exec "$(srl_plsql)"
  standby_set_dest2
  standby_start_apply
}

# log_archive_dest_2 must point back at the primary (set by the duplicate; repaired here if empty)
standby_set_dest2() {
  local cur=""
  cur="$(sql_value "select value from v\$parameter where name='log_archive_dest_2';")" || cur=""
  if (( ! DRY_RUN )) && [[ -n "$cur" ]]; then
    log_info "log_archive_dest_2 already set on ${THIS_UNIQUE}"
    return 0
  fi
  log_info "setting log_archive_dest_2 on ${THIS_UNIQUE} to ship redo back to ${PRIMARY_UNIQUE_NAME}"
  sql_exec "alter system set log_archive_dest_2='$(standby_dest_to_primary)' scope=both;
alter system set log_archive_dest_state_2=ENABLE scope=both;"
}

# Start managed recovery (real-time apply) if the MRP process is not running. This is done even
# with USE_BROKER=1: the broker takes over afterwards and keeps apply on.
standby_mrp_count() {
  local n=""
  n="$(sql_value "select count(*) from v\$managed_standby where process like 'MRP%';")" || n=0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  echo "$n"
}

standby_start_apply() {
  local waited=0 limit=$(( VERIFY_TIMEOUT < 60 ? VERIFY_TIMEOUT : 60 ))
  if (( DRY_RUN )); then
    log_info "starting managed recovery (real-time apply) on ${THIS_UNIQUE}"
    sql_exec "alter database recover managed standby database using current logfile disconnect from session;"
    return 0
  fi
  if (( $(standby_mrp_count) > 0 )); then
    log_info "managed recovery (MRP) already running on ${THIS_UNIQUE}"
    return 0
  fi
  log_info "starting managed recovery (real-time apply) on ${THIS_UNIQUE}"
  sql_exec "alter database recover managed standby database using current logfile disconnect from session;"
  while (( $(standby_mrp_count) == 0 )); do
    if (( waited >= limit )); then
      log_warn "MRP did not start on ${THIS_UNIQUE}; check the alert log, then run on the standby: alter database recover managed standby database using current logfile disconnect from session;"
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  log_info "managed recovery (MRP) is running on ${THIS_UNIQUE}"
}

step_standby_db() {
  log_section "standby_db on ${THIS_HOST} (${THIS_UNIQUE})"
  [[ "$THIS_ROLE" == "standby" ]] || die "standby_db must run on a standby node"
  standby_host_guard
  require_password
  net_config
  if [[ "${BACKUP_STRATEGY:-duplicate}" == "restore" ]]; then
    restore_standby_main
    return 0
  fi
  if db_exists && [[ -f "${ORACLE_HOME}/dbs/spfile${ORACLE_SID}.ora" ]]; then
    log_info "standby ${THIS_UNIQUE} already built; making sure it is mounted"
    local st="" role=""
    st="$(sql_value 'select status from v$instance;')" || st=""
    if [[ -z "$st" ]]; then sql_exec "startup mount;"; fi
    role="$(sql_value 'select database_role from v$database;')" || role=""
    if (( ! DRY_RUN )) && [[ "$role" != "PHYSICAL STANDBY" ]]; then
      die "instance ${ORACLE_SID} exists here but is not a built standby (role '${role:-unknown}'): an earlier build probably failed half way. Nothing was changed. Remove the failed instance and its files (shutdown abort; delete the spfile and the files under ${DATA_DEST}/${THIS_UNIQUE}), then run again; or use BACKUP_STRATEGY=restore, which keeps a record of every stage and can resume"
    fi
  else
    # decide before touching anything on this server
    standby_duplicate_gate
    standby_prepare_dirs
    standby_place_pwfile
    standby_start_aux
    standby_duplicate
  fi
  standby_post
}
