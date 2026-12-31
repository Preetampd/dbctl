#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl: BACKUP_STRATEGY=restore - build a physical standby from existing RMAN backups in checkpointed states:
#   discover and validate the backup, prepare the server, restore the STANDBY CONTROL FILE first, catalog and
#   preview, restore the datafiles, recover, configure, validate. The primary is never a source of datafiles
#   and the job never falls back to an active duplicate.
# The RMAN commands follow the Oracle Backup and Recovery documentation for 19c/26ai; see docs for what is unverified.
# shellcheck shell=bash

declare -A AUD=()
AUD_LOADED=0

rs_fail() {
  if (( DRY_RUN )); then log_warn "(dry-run) this would stop the job: $*"; else die "$*"; fi
}

# --------------------------------------------------------------------------
# Data from the read-only primary audit (primary_check saves it next to the job records)
# --------------------------------------------------------------------------
primary_audit_save() {
  local d="${REPORT_DIR}/jobs/${PRIMARY_UNIQUE_NAME}_${THIS_UNIQUE}" k line
  (( DRY_RUN )) && return 0
  mkdir -p "$d"; chmod 750 "$d" 2>/dev/null || true
  {
    printf 'AUDIT_TS=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    for k in "${!PA[@]}"; do
      if [[ "$k" == LN || "$k" == BKP || "$k" == CTLBKP ]]; then
        while IFS= read -r line; do [[ -n "$line" ]] && printf '%s=%s\n' "$k" "$line"; done <<<"${PA[$k]}"
      else
        printf '%s=%s\n' "$k" "${PA[$k]}"
      fi
    done
  } >"${d}/audit.env"
  chmod 640 "${d}/audit.env" 2>/dev/null || true
}

rs_audit_load() {
  local f="${JOB_DIR}/audit.env" line k v
  AUD=(); AUD_LOADED=0
  [[ -r "$f" ]] || return 0
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    if [[ "$k" == LN || "$k" == BKP || "$k" == CTLBKP ]]; then AUD[$k]+="${v}"$'\n'; else AUD[$k]="$v"; fi
  done <"$f"
  AUD_LOADED=1
}

_rs_uniq() { awk 'NF && !seen[$0]++'; }

_rs_free_bytes() {
  local p="$1"
  while [[ ! -d "$p" && "$p" != "/" && "$p" != "." ]]; do p="$(dirname "$p")"; done
  df -Pk "$p" 2>/dev/null | awk 'NR==2{print $4*1024}'
}

# --------------------------------------------------------------------------
# 1 BACKUP_DISCOVERY: what is in the backup folder(s)? (names are only hints; RMAN decides in state 8)
# --------------------------------------------------------------------------
rs_s_discovery() {
  local d f sz rep dbid_name="" cand="" all="" n=0 c ct h di=0 dx
  local -a dirs=() files=()
  rs_audit_load
  rep="${JOB_DIR}/backup_inventory.txt"
  [[ -n "${BACKUP_LOCATION:-}" ]] && dirs+=("${BACKUP_LOCATION%/}")
  if (( AUD_LOADED )); then
    while IFS= read -r h; do [[ -n "$h" ]] && dirs+=("$(dirname "$h")"); done <<<"${AUD[BKP]:-}"
    while IFS= read -r h; do
      [[ -n "$h" ]] && dirs+=("$(dirname "${h#*|}")")
    done <<<"${AUD[CTLBKP]:-}"
  fi
  mapfile -t dirs < <(printf '%s\n' "${dirs[@]+"${dirs[@]}"}" | _rs_uniq)
  if (( ${#dirs[@]} == 0 )); then
    rs_fail "no backup folder is known: set BACKUP_LOCATION, or run primary_check first so dbctl can read the backup paths recorded on the primary"
    return 0
  fi
  {
    echo "dbctl backup inventory for ${THIS_UNIQUE} at $(date '+%Y-%m-%d %H:%M:%S')"
    echo "File names are hints only. RMAN is asked what the backups really contain in state CATALOG_VALIDATION."
    echo
  } >"$rep" 2>/dev/null || true
  for d in "${dirs[@]}"; do
    di=$((di + 1))
    if [[ ! -d "$d" ]]; then log_warn "backup folder ${d} does not exist on this server"; continue; fi
    mapfile -t files < <(find "$d" -maxdepth 3 -type f 2>/dev/null | sort)
    log_info "backup folder ${d}: ${#files[@]} file(s), $(du -sh "$d" 2>/dev/null | awk '{print $1}')"
    printf 'FOLDER %s  (%d files)\n' "$d" "${#files[@]}" >>"$rep" 2>/dev/null || true
    for f in "${files[@]}"; do
      sz="$(stat -c %s "$f" 2>/dev/null || echo 0)"
      ct="piece"
      case "$(basename "$f")" in
        c-[0-9]*-[0-9]*-[0-9A-Fa-f][0-9A-Fa-f]*) ct="control-file-autobackup-name"
          [[ "$(basename "$f")" =~ ^c-([0-9]+)- ]] && dbid_name+="${BASH_REMATCH[1]}"$'\n' ;;
        *ctl*|*control*|*cntrl*) ct="name-suggests-control-file" ;;
        *spfile*) ct="name-suggests-spfile" ;;
        *arch*|*al_*) ct="name-suggests-archived-logs" ;;
        *db_*|*data*|*full*|*inc*) ct="name-suggests-datafiles" ;;
      esac
      [[ -r "$f" ]] || ct+=" UNREADABLE"
      printf '  %12s  %s  [%s]\n' "$sz" "$f" "$ct" >>"$rep" 2>/dev/null || true
      all+="${di}|${sz}|${ct}|${f}"$'\n'
      n=$((n + 1))
    done
  done
  if (( n == 0 )); then
    rs_fail "the backup folder(s) ${dirs[*]} hold no files on this server. Copy the RMAN backup pieces here (the same paths as on the primary)."
    return 0
  fi
  # control file candidates, best first. RMAN decides which one is really usable.
  if [[ -n "${RESTORE_CONTROLFILE_PIECE:-}" ]]; then cand+="${RESTORE_CONTROLFILE_PIECE}"$'\n'; fi
  if (( AUD_LOADED )); then
    while IFS= read -r c; do [[ "${c%%|*}" == STANDBY && -r "${c#*|}" ]] && cand+="${c#*|}"$'\n'; done <<<"${AUD[CTLBKP]:-}"
    while IFS= read -r c; do [[ "${c%%|*}" == BACKUP && -r "${c#*|}" ]] && cand+="${c#*|}"$'\n'; done <<<"${AUD[CTLBKP]:-}"
  fi
  while IFS='|' read -r dx sz ct f; do
    [[ -n "$f" && "$ct" == control-file-autobackup-name* && "$ct" != *UNREADABLE* ]] && cand+="${f}"$'\n'
  done <<<"$all"
  while IFS='|' read -r dx sz ct f; do
    [[ -n "$f" && "$ct" == name-suggests-control-file* && "$ct" != *UNREADABLE* ]] && cand+="${f}"$'\n'
  done <<<"$all"
  # then EVERY other readable file, whatever its name or size, smallest first (a control file backup is small).
  # RMAN rejects a piece that is not a control file backup within seconds, so a wrong guess is cheap.
  # RESTORE_CONTROLFILE_TRIES caps the attempts (default 40).
  while IFS='|' read -r dx sz ct f; do
    [[ -n "$f" && "$ct" != *UNREADABLE* ]] && cand+="${f}"$'\n'
  done < <(printf '%s' "$all" | sort -t'|' -k2,2n | head -n "${RESTORE_CONTROLFILE_TRIES:-40}")
  cand="$(printf '%s' "$cand" | _rs_uniq)"
  if [[ -z "$cand" ]]; then
    rs_fail "no readable file can be a control file backup. On the primary run: backup current controlfile for standby format '<folder>/stby_ctl_%U'; and copy it here"
    return 0
  fi
  [[ "$cand" == *"|"* ]] && { rs_fail "a backup file name contains '|', which dbctl cannot handle; rename it"; return 0; }
  job_env_put CATALOG_DIRS "$(IFS='|'; echo "${dirs[*]}")"
  job_env_put CTL_CANDIDATES "$(printf '%s' "$cand" | tr '\n' '|')"
  job_env_put DBID_FROM_NAMES "$(printf '%s' "$dbid_name" | _rs_uniq | tr '\n' ' ')"
  {
    echo
    echo "Control file candidates (tried in this order):"
    printf '%s\n' "$cand" | sed 's/^/  /'
  } >>"$rep" 2>/dev/null || true
  log_info "$n backup file(s) found; $(printf '%s\n' "$cand" | wc -l) control file candidate(s) (names only set the order: every readable file is tried). Inventory report: ${rep}"
}

# --------------------------------------------------------------------------
# 2 BACKUP_VALIDATION: is the backup complete enough, for the right database, and is there room?
# --------------------------------------------------------------------------
rs_s_validation() {
  local dbid="" a="" nm="" need free missing=0 seen=0 h tot back
  rs_audit_load
  nm="$(job_env_get DBID_FROM_NAMES)"; nm="${nm%% *}"
  a="${AUD[DBID]:-}"
  if [[ -n "${PRIMARY_DBID:-}" ]]; then dbid="$PRIMARY_DBID"
    [[ -n "$a" && "$a" != "$dbid" ]] && { rs_fail "PRIMARY_DBID=${dbid} but the primary reports DBID ${a}"; return 0; }
  elif [[ -n "$a" ]]; then dbid="$a"
  elif [[ -n "$nm" ]]; then dbid="$nm"; log_warn "DBID ${dbid} taken from a control file backup name; set PRIMARY_DBID or run primary_check to confirm it"
  fi
  if [[ -z "$dbid" ]]; then
    rs_fail "the DBID is not known: set PRIMARY_DBID=<dbid> (select dbid from v\$database on the primary) or run primary_check first"
    return 0
  fi
  if [[ -n "$nm" && "$nm" != "$dbid" ]]; then
    rs_fail "DBID mismatch: the backup names say ${nm} but the database is ${dbid}. This is a backup of another database"
    return 0
  fi
  job_env_put DBID "$dbid"
  log_info "DBID ${dbid}"
  if (( AUD_LOADED )); then
    tot="${AUD[DF_TOTAL]:-0}"; back="${AUD[DF_BACKED]:-0}"
    if [[ "$tot" =~ ^[0-9]+$ && "$back" =~ ^[0-9]+$ ]] && (( tot > 0 )); then
      if (( back < tot )); then
        rs_fail "the primary records a datafile backup for only ${back} of ${tot} datafiles in the last 30 days. Take a full backup (backup database;) and copy the pieces here"
        return 0
      fi
      log_info "datafile backups cover all ${tot} datafiles (last backup ${AUD[DF_BKP_TIME]:-?})"
    fi
    if [[ "${AUD[ARCH_BKP]:-0}" =~ ^[0-9]+$ ]] && (( ${AUD[ARCH_BKP]:-0} == 0 )); then
      rs_fail "no archived log backup is recorded on the primary: the standby cannot be recovered to a consistent point. Run: backup archivelog all; and copy the pieces here"
      return 0
    fi
    log_info "${AUD[ARCH_BKP]:-?} archived log backup(s) recorded"
    while IFS= read -r h; do
      [[ -n "$h" ]] || continue
      seen=$((seen + 1)); [[ -r "$h" ]] || missing=$((missing + 1))
    done <<<"${AUD[BKP]:-}"
    if (( seen > 0 && missing == seen )); then
      rs_fail "none of the ${seen} backup pieces recorded on the primary exist on this server (paths differ?). Copy them to the same paths, or point BACKUP_LOCATION at the copy; RMAN catalogs what it finds there"
      return 0
    elif (( missing > 0 )); then
      log_warn "${missing} of ${seen} recorded backup pieces are not on this server; RMAN will say in CATALOG_VALIDATION whether it needs them"
    fi
    if [[ -n "${AUD[VERSION]:-}" ]]; then
      case "${ORACLE_VERSION}" in
        19c) [[ "${AUD[VERSION]}" == 19.* ]] || { rs_fail "the backup is from Oracle ${AUD[VERSION]} but this server installs ${ORACLE_VERSION}"; return 0; } ;;
        26ai) [[ "${AUD[VERSION]}" == 23.* || "${AUD[VERSION]}" == 26.* ]] || { rs_fail "the backup is from Oracle ${AUD[VERSION]} but this server installs ${ORACLE_VERSION}"; return 0; } ;;
      esac
    fi
    need="${AUD[DB_BYTES]:-0}"
    if [[ "$need" =~ ^[0-9]+$ ]] && (( need > 0 )); then
      free="$(_rs_free_bytes "$DATA_DEST")"
      if [[ "$free" =~ ^[0-9]+$ ]] && (( free < need + need / 10 )); then
        rs_fail "not enough space in ${DATA_DEST}: $((free / 1073741824)) GB free, the datafiles need about $(((need + need / 10) / 1073741824)) GB"
        return 0
      fi
      log_info "space in ${DATA_DEST}: $(( ${free:-0} / 1073741824 )) GB free for about $((need / 1073741824)) GB of datafiles"
    fi
    if [[ "${AUD[ENC_BKP]:-0}" != "0" || "${AUD[ENC_TS]:-0}" != "0" ]]; then
      if [[ -z "${STANDBY_WALLET_DIR:-}" || ! -r "${STANDBY_WALLET_DIR}/ewallet.p12" && ! -r "${STANDBY_WALLET_DIR}/cwallet.sso" ]]; then
        rs_fail "the database uses encryption (encrypted backups: ${AUD[ENC_BKP]:-0}, encrypted tablespaces: ${AUD[ENC_TS]:-0}). Copy the TDE wallet to this server and set STANDBY_WALLET_DIR"
        return 0
      fi
      log_info "encryption wallet found in ${STANDBY_WALLET_DIR}"
    fi
  else
    log_warn "no primary audit data for this standby (run primary_check first): completeness, space and encryption are NOT checked before the restore; RMAN will report problems later"
  fi
}

# --------------------------------------------------------------------------
# 3 TARGET_ENVIRONMENT_CHECK
# --------------------------------------------------------------------------
rs_s_target_env() {
  local d p
  local -a dirs=()
  IFS='|' read -r -a dirs <<<"$(job_env_get CATALOG_DIRS)"
  if (( ! DRY_RUN )); then
    [[ -x "${ORACLE_HOME}/bin/oracle" ]] \
      || { rs_fail "no Oracle software in ${ORACLE_HOME}. Install it first: ./dbctl.sh deploy --role standby --index ${INDEX:-1} --steps os_prep,software"; return 0; }
  fi
  for d in "${dirs[@]+"${dirs[@]}"}"; do
    [[ -n "$d" && -d "$d" ]] || continue
    oracle_capture test -r "$d" -a -x "$d" >/dev/null 2>&1 || { rs_fail "the ${OS_USER} user cannot read ${d}: chmod/chown the backup folder (RMAN runs as ${OS_USER})"; return 0; }
    while IFS= read -r p; do
      oracle_capture test -r "$p" >/dev/null 2>&1 || { rs_fail "the ${OS_USER} user cannot read ${p}"; return 0; }
    done < <(find "$d" -maxdepth 3 -type f 2>/dev/null | head -n 200)
  done
  p="$DATA_DEST"
  while [[ ! -d "$p" && "$p" != "/" ]]; do p="$(dirname "$p")"; done
  if (( ! DRY_RUN )); then
    oracle_capture test -w "$p" >/dev/null 2>&1 || [[ -d "$DATA_DEST" ]] || log_warn "${OS_USER} may not be able to write below ${p}; dbctl creates ${DATA_DEST} as root in the next state"
  fi
  log_info "software ${ORACLE_HOME}, backup folders readable by ${OS_USER}, datafile destination ${DATA_DEST}"
  if [[ "${DBCTL_SKIP_TCP:-0}" != "1" ]] && declare -F tcp_open >/dev/null; then
    tcp_open "$PRIMARY_HOST" "$PRIMARY_PORT" || log_warn "the primary listener ${PRIMARY_HOST}:${PRIMARY_PORT} does not answer from here: not needed for the restore, but redo transport will need it"
  fi
}

# --------------------------------------------------------------------------
# 4 ORACLE_ENVIRONMENT_PREPARATION / 5 PFILE_GENERATION
# --------------------------------------------------------------------------
rs_s_prepare() {
  standby_prepare_dirs
  standby_place_pwfile
  net_config
}

rs_s_pfile() {
  local pfile="${ORACLE_HOME}/dbs/init${ORACLE_SID}.ora" l
  standby_pfile_vars
  if (( DRY_RUN )); then
    init_workdir
    render_template "${DBCTL_HOME}/templates/init_standby.ora.tpl" "${WORK_DIR}/init_standby.preview"
    log_info "parameter file that would be written to ${pfile}:"
    while IFS= read -r l; do log_info "    | ${l}"; done <"${WORK_DIR}/init_standby.preview"
    return 0
  fi
  install_file "${DBCTL_HOME}/templates/init_standby.ora.tpl" "$pfile" 640 "$OS_USER" "$OINSTALL_GROUP"
  grep -q "^db_unique_name='${THIS_UNIQUE}'" "$pfile" && grep -q '^control_files=' "$pfile" \
    || { rs_fail "the generated parameter file ${pfile} is incomplete"; return 0; }
  log_info "parameter file written from the target environment (not copied from the primary): ${pfile}"
}

# --------------------------------------------------------------------------
# 6 AUXILIARY_INSTANCE_START
# --------------------------------------------------------------------------
rs_inst_status() { local s=""; s="$(sql_value 'select status from v$instance;')" || s=""; echo "$s"; }
rs_is_standby_mounted() {
  local r=""
  r="$(sql_value 'select database_role from v$database;')" || r=""
  [[ "$r" == "PHYSICAL STANDBY" ]]
}

rs_s_aux_start() {
  local pfile="${ORACLE_HOME}/dbs/init${ORACLE_SID}.ora" st
  st="$(rs_inst_status)"
  if [[ -n "$st" ]] && (( ! DRY_RUN )); then
    if [[ "$st" == "STARTED" ]]; then log_info "instance ${ORACLE_SID} is already in NOMOUNT; not restarted"; return 0; fi
    if rs_is_standby_mounted; then log_info "instance ${ORACLE_SID} is already a mounted physical standby (status ${st}); not restarted"; return 0; fi
    rs_fail "instance ${ORACLE_SID} is running (status ${st}) but is not a standby. dbctl will not stop a database it cannot identify. Stop it yourself (it must be an empty auxiliary instance), then run again"
    return 0
  fi
  if (( ! DRY_RUN )) && find "${DATA_DEST}/${THIS_UNIQUE}" -name '*.dbf' 2>/dev/null | grep -q .; then
    rs_fail "datafiles already exist under ${DATA_DEST}/${THIS_UNIQUE} but no instance is running. dbctl will not overwrite them: remove the old files if they are from a failed attempt, then run again"
    return 0
  fi
  sql_exec "shutdown abort;
create spfile from pfile='${pfile}';
startup nomount;"
}

# --------------------------------------------------------------------------
# 7 CONTROLFILE_RESTORE: the standby control file comes first
# --------------------------------------------------------------------------
rs_rman() { # rman_script_text logfile
  local sf="${JOB_STATE_LOG%.log}.rman" rc=0
  if (( DRY_RUN )); then sf="$(mktemp)"; fi
  # RMAN reads the script from stdin, so it must connect itself: OS authentication to the auxiliary/standby instance
  printf 'connect target /\n%s\n' "$1" >"$sf"
  rman_watched "$sf" "$2" || rc=$?
  if (( DRY_RUN )); then rm -f "$sf"; fi
  return "$rc"
}

rs_s_controlfile() {
  local dbid c n=0 rc ct role
  local -a cands=()
  dbid="$(job_env_get DBID)"
  if (( ! DRY_RUN )) && rs_is_standby_mounted; then
    log_info "a standby control file is already restored and mounted; not restored again"
    return 0
  fi
  IFS='|' read -r -a cands <<<"$(job_env_get CTL_CANDIDATES)"
  if (( DRY_RUN )); then cands=("<control file backup piece>"); dbid="${dbid:-<DBID>}"; fi
  for c in "${cands[@]}"; do
    [[ -n "$c" ]] || continue
    n=$((n + 1))
    log_info "control file candidate ${n}: ${c}"
    rc=0
    rs_rman "set dbid ${dbid};
restore standby controlfile from '${c}';
alter database mount;" "${JOB_STATE_LOG%.log}.try${n}.log" || rc=$?
    if (( DRY_RUN )); then return 0; fi
    if (( rc == 0 )); then
      role="$(sql_value 'select database_role from v$database;')" || role=""
      ct="$(sql_value 'select controlfile_type from v$database;')" || ct=""
      if [[ "$role" == "PHYSICAL STANDBY" && ( -z "$ct" || "$ct" == "STANDBY" ) ]]; then
        job_env_put CTL_USED "$c"
        log_info "standby control file restored from ${c}; database mounted as ${role}"
        return 0
      fi
      log_warn "restore from ${c} finished but the database is '${role}' (control file type '${ct}'); trying the next candidate"
      sql_exec "shutdown abort;
startup nomount;" || true
    else
      if grep -qE 'RMAN-06171|ORA-01034|ORA-12[0-9]{3}|ORA-27[0-9]{3}|ORA-01017|ORA-01031' "${JOB_STATE_LOG%.log}.try${n}.log" 2>/dev/null; then
        standby_rman_hint
        rs_fail "RMAN could not connect to the instance ${ORACLE_SID} (not a problem with the backup piece). Check that the instance is started: as ${OS_USER}, ORACLE_SID=${ORACLE_SID} sqlplus / as sysdba  then  select status from v\$instance;  Details: ${JOB_STATE_LOG%.log}.try${n}.log"
        return 0
      fi
      log_warn "candidate ${n} was not usable as a standby control file backup"
    fi
  done
  standby_rman_hint
  rs_fail "no control file backup could be restored as a standby control file ($n tried; RMAN output in ${JOB_STATE_LOG%.log}.try*.log). On the primary run: backup current controlfile for standby format '<folder>/stby_ctl_%U'; copy it here, then run again"
}

# --------------------------------------------------------------------------
# 8 CATALOG_VALIDATION: ask RMAN what the backups contain and whether the restore can succeed
# --------------------------------------------------------------------------
rs_s_catalog() {
  local s="" d rc=0 rep="${JOB_DIR}/backup_inventory.txt"
  local -a dirs=()
  IFS='|' read -r -a dirs <<<"$(job_env_get CATALOG_DIRS)"
  for d in "${dirs[@]+"${dirs[@]}"}"; do [[ -n "$d" ]] && s+="catalog start with '${d%/}/' noprompt;"$'\n'; done
  s+="list backup summary;
report schema;
restore database preview;"
  if [[ "${RESTORE_VALIDATE:-preview}" == "full" ]]; then s+=$'\n'"restore database validate;"; fi
  rs_rman "$s" "${JOB_STATE_LOG}.rman.log" || rc=$?
  if (( DRY_RUN )); then return 0; fi
  { echo; echo "RMAN view of the backups (catalog, list backup summary, report schema, restore preview):"; cat "${JOB_STATE_LOG}.rman.log"; } >>"$rep" 2>/dev/null || true
  if (( rc != 0 )); then
    standby_rman_hint
    rs_fail "RMAN says the restore cannot be completed from these backups (details in ${JOB_STATE_LOG}.rman.log). Nothing was restored. Add the missing pieces to the backup folder and run again"
  fi
  log_info "RMAN confirms the backups cover the restore (preview${RESTORE_VALIDATE:+, validate=${RESTORE_VALIDATE}})"
}

# --------------------------------------------------------------------------
# 9 DATAFILE_RESTORE / 10 DATABASE_RECOVERY
# --------------------------------------------------------------------------
rs_s_datafiles() {
  local s="run {"$'\n' i n="${RESTORE_PARALLELISM:-4}" rc=0 bad=""
  for (( i = 1; i <= n; i++ )); do s+="  allocate channel c${i} type disk;"$'\n'; done
  if [[ "${RESTORE_NEWNAME:-omf}" == "omf" ]]; then s+="  set newname for database to new;"$'\n'; fi
  s+="  restore database;"$'\n'
  if [[ "${RESTORE_NEWNAME:-omf}" == "omf" ]]; then s+="  switch datafile all;"$'\n'; fi
  s+="}"
  rs_rman "$s" "${JOB_STATE_LOG}.rman.log" || rc=$?
  if (( DRY_RUN )); then return 0; fi
  if (( rc != 0 )); then
    standby_rman_hint
    rs_fail "the datafile restore failed (details in ${JOB_STATE_LOG}.rman.log). Files already restored are kept: fix the cause and run again, RMAN continues with the rest"
    return 0
  fi
  bad="$(sql_value 'select count(*) from v$datafile_header where error is not null;')" || bad=""
  if [[ "$bad" =~ ^[0-9]+$ ]] && (( bad > 0 )); then
    rs_fail "${bad} datafile header(s) report an error after the restore; check v\$datafile_header"
    return 0
  fi
  log_info "datafiles restored and switched"
}

rs_s_recovery() {
  local rc=0 codes unexpected
  rs_rman "recover database;" "${JOB_STATE_LOG}.rman.log" || rc=$?
  if (( DRY_RUN )); then return 0; fi
  if (( rc == 0 )); then log_info "recovery applied the available archived logs"; return 0; fi
  # Recovery stops with a message about an unknown archived log once it has applied every log it has. That is the
  # expected end for a standby; any other error is a real failure.
  codes="$(grep -oE '(RMAN|ORA)-[0-9]+' "${JOB_STATE_LOG}.rman.log" | sort -u | tr '\n' ' ')"
  unexpected="$(printf '%s\n' $codes | grep -vE '^(RMAN-00571|RMAN-00569|RMAN-03002|RMAN-06054)$' || true)"
  if [[ "$codes" == *RMAN-06054* && -z "$unexpected" ]]; then
    log_info "recovery applied every archived log in the backup and stopped at the first log it does not have (expected). The standby gets the rest from the primary"
    return 0
  fi
  standby_rman_hint
  rs_fail "the recovery failed (details in ${JOB_STATE_LOG}.rman.log). Datafiles are restored; fix the cause (missing archived log backup?) and run again"
}

# --------------------------------------------------------------------------
# 11-14 configuration and validation
# --------------------------------------------------------------------------
rs_s_configure() {
  if ! grep -q "^${ORACLE_SID}:" "$ORATAB" 2>/dev/null; then
    log_info "adding ${ORACLE_SID} to ${ORATAB}"
    if (( ! DRY_RUN )); then printf '%s\n' "${ORACLE_SID}:${ORACLE_HOME}:N" | as_root tee -a "$ORATAB" >/dev/null; fi
  fi
  if (( ! DRY_RUN )) && ! rs_is_standby_mounted; then rs_fail "database ${THIS_UNIQUE} is not a mounted physical standby"; return 0; fi
  sql_exec "$(srl_plsql)"
  standby_set_dest2
  log_info "standby settings applied (standby redo logs, redo destination back to ${PRIMARY_UNIQUE_NAME}); the other Data Guard parameters came from the parameter file"
}

rs_s_redo_check() {
  local gap rfs
  gap="$(sql_value 'select count(*) from v$archive_gap;')" || gap=0
  rfs="$(sql_value "select count(*) from v\$managed_standby where process like 'RFS%';")" || rfs=0
  if (( DRY_RUN )); then return 0; fi
  [[ "$gap" =~ ^[0-9]+$ ]] || gap=0
  if (( gap > 0 )); then log_warn "an archived log gap exists; the standby asks the primary for it through fal_server once redo transport is up"; fi
  log_info "redo transport check: archive gap rows ${gap}"
  log_info "the primary must ship redo to ${THIS_UNIQUE}: use the parameter-change file from primary_check, or the broker step (dgmgrl add database)"
}

rs_s_mrp() {
  standby_start_apply
  if (( ! DRY_RUN )) && (( $(standby_mrp_count) == 0 )); then
    rs_fail "managed recovery (MRP) is not running on ${THIS_UNIQUE}. Start it: alter database recover managed standby database using current logfile disconnect from session;"
  fi
}

rs_s_done() {
  local f="${JOB_DIR}/summary.txt"
  (( DRY_RUN )) && return 0
  {
    echo "dbctl standby restore: ${THIS_UNIQUE} (primary ${PRIMARY_UNIQUE_NAME}) completed $(date '+%Y-%m-%d %H:%M:%S')"
    echo "DBID $(job_env_get DBID); standby control file from $(job_env_get CTL_USED)"
    echo
    job_report
  } >"$f"
  log_info "standby ${THIS_UNIQUE} created from backup. Summary: ${f}"
}

rs_failure_help() {
  case "$1" in
    BACKUP_DISCOVERY) log_error "  => put the RMAN backup pieces on this server (BACKUP_LOCATION, or the same paths as on the primary)" ;;
    BACKUP_VALIDATION) log_error "  => complete the backup (all datafiles, archived logs, control file backup for standby) and copy it here" ;;
    TARGET_ENVIRONMENT_CHECK) log_error "  => install the Oracle software and make the backup folder readable by ${OS_USER}" ;;
    CONTROLFILE_RESTORE) log_error "  => on the primary: backup current controlfile for standby format '<folder>/stby_ctl_%U'; copy it here" ;;
    CATALOG_VALIDATION|DATAFILE_RESTORE|DATABASE_RECOVERY) log_error "  => see the RMAN output in ${JOB_DIR}; add missing pieces or fix the named cause, then run the same command again" ;;
    *) log_error "  => see ${JOB_DIR} and the run log" ;;
  esac
}

# The job records say a state is COMPLETED, but is the standby they describe still there? A server that was
# cleaned up, rebuilt or restored from a snapshot keeps the records on a different disk, and skipping "completed"
# states would then report success for a standby that does not exist.
rs_check_stale_records() {
  local pfile="${ORACLE_HOME}/dbs/init${ORACLE_SID}.ora" st
  if (( DRY_RUN )); then return 0; fi
  if [[ "$(job_state_status PFILE_GENERATION)" == "COMPLETED" && ! -f "$pfile" ]]; then
    die "the job records in ${JOB_DIR} say the restore already got past PFILE_GENERATION, but ${pfile} does not exist (standby server cleaned or rebuilt?). The records are stale. Run again with --set RESET_JOB=1 to start the restore over (Oracle files are not touched by the reset)"
  fi
  if [[ "$(job_state_status STANDBY_CREATION_COMPLETED)" == "COMPLETED" ]]; then
    st="$(sql_value 'select status from v$instance;')" || st=""
    if [[ -z "$st" ]]; then
      die "the standby ${THIS_UNIQUE} was built earlier, but instance ${ORACLE_SID} is not running now (dbctl does not start the database at boot). Start it as ${OS_USER}: sqlplus / as sysdba, then  startup mount;  alter database recover managed standby database disconnect from session;   Or rebuild with --set RESET_JOB=1"
    fi
  fi
}

# Entry point from step_standby_db
restore_standby_main() {
  local pair name fn
  log_section "standby restore from backup (BACKUP_STRATEGY=restore): ${THIS_UNIQUE}; the primary is not used as a datafile source"
  job_init
  SQL_TIMEOUT="${RESTORE_SQL_TIMEOUT:-600}"; export SQL_TIMEOUT
  rs_check_stale_records
  for pair in \
    BACKUP_DISCOVERY:rs_s_discovery BACKUP_VALIDATION:rs_s_validation TARGET_ENVIRONMENT_CHECK:rs_s_target_env \
    ORACLE_ENVIRONMENT_PREPARATION:rs_s_prepare PFILE_GENERATION:rs_s_pfile AUXILIARY_INSTANCE_START:rs_s_aux_start \
    CONTROLFILE_RESTORE:rs_s_controlfile CATALOG_VALIDATION:rs_s_catalog DATAFILE_RESTORE:rs_s_datafiles \
    DATABASE_RECOVERY:rs_s_recovery STANDBY_CONFIGURATION:rs_s_configure REDO_TRANSPORT_VALIDATION:rs_s_redo_check \
    MANAGED_RECOVERY_VALIDATION:rs_s_mrp STANDBY_CREATION_COMPLETED:rs_s_done; do
    name="${pair%%:*}"; fn="${pair##*:}"
    if ! job_run "$name" "$fn"; then
      rs_failure_help "$name"
      (( DRY_RUN )) || job_report >&2
      die "standby restore stopped at ${name}. Nothing on the primary was changed. Fix the cause and run the same command again: completed states are skipped (RESET_JOB=1 starts the records over)"
    fi
  done
  (( DRY_RUN )) || job_report
}
