#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: primary_check - read-only audit of an EXISTING primary (standby workflow).
#
# Rules this step follows:
#   * it only runs SELECT statements on the primary, over Oracle Net, in one session;
#   * it never changes the primary by default: missing items are written to primary_changes_<db>.sql
#     for the DBA / change board, and the step reports FAIL or WARN;
#   * with PRIMARY_CHANGES=apply, CONFIRM_PRIMARY_CHANGES=1 and a CHANGE_TICKET it applies only the
#     online-safe statements. Anything that needs a restart is never applied by the tool.
# shellcheck shell=bash

declare -gA PA=()
PA_ERR=""          # audit results: KEY -> value
CHG_ONLINE=""              # online-safe statements to run on the primary
CHG_MANUAL=""              # items that need downtime or a human decision

tcp_open() {
  if [[ "${DBCTL_SKIP_TCP:-0}" == "1" ]]; then return 0; fi
  command -v timeout >/dev/null 2>&1 || return 0
  timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" >/dev/null 2>&1
}

# The read-only query set. Every line prints KEY=VALUE; errors (missing views on old releases) are ignored.
primary_audit_sql() {
  cat <<'EOSQL'
prompt DBCTL_AUDIT_BEGIN
select 'LOG_MODE='||log_mode||chr(10)||'FORCE_LOGGING='||force_logging||chr(10)||'FLASHBACK='||flashback_on||chr(10)||'ROLE='||database_role||chr(10)||'PROT_MODE='||protection_mode||chr(10)||'DBNAME='||name||chr(10)||'DBUNIQ='||db_unique_name from v$database;
select 'CDB='||cdb from v$database;
select 'VERSION='||version_full||chr(10)||'HOST='||host_name from v$instance;
select 'BANNER='||banner from v$version where rownum=1;
select 'P_'||upper(name)||'='||value from v$parameter where name in ('remote_login_passwordfile','log_archive_config','log_archive_dest_1','log_archive_dest_2','log_archive_dest_3','log_archive_dest_4','log_archive_dest_5','log_archive_dest_6','log_archive_dest_7','log_archive_dest_8','log_archive_dest_9','log_archive_dest_10','fal_server','standby_file_management','dg_broker_start','local_listener','remote_listener','listener_networks','cluster_database','db_create_file_dest','control_files','db_recovery_file_dest','db_recovery_file_dest_size','compatible','sga_target','sga_max_size','memory_target','memory_max_target');
select 'ONLINE_GROUPS='||count(*)||chr(10)||'ONLINE_BYTES='||nvl(max(bytes),0) from v$log where thread#=1;
select 'SRL='||count(*)||chr(10)||'SRL_MIN_BYTES='||nvl(min(bytes),0) from v$standby_log where thread#=1;
select 'WALLET='||status from v$encryption_wallet where rownum=1;
select 'ENC_TS='||count(*) from v$encrypted_tablespaces;
select 'FRA_USED_PCT='||nvl(round(sum(percent_space_used)),0) from v$recovery_area_usage;
select 'PWUSERS='||count(*) from v$pwfile_users;
select 'LN='||type||'|'||value from v$listener_network;
select 'BKP='||bp.handle from v$backup_piece bp where bp.status='A' and bp.device_type='DISK' and bp.completion_time>sysdate-30 order by bp.completion_time desc fetch first 500 rows only;
select 'CTLBKP='||decode(bs.controlfile_included,'SBY','STANDBY','STANDBY','STANDBY','BACKUP')||'|'||bp.handle from v$backup_piece bp join v$backup_set bs on bs.set_stamp=bp.set_stamp and bs.set_count=bp.set_count where bs.controlfile_included in ('YES','SBY','BACKUP','STANDBY') and bp.status='A' and bp.device_type='DISK' order by bp.completion_time desc fetch first 10 rows only;
select 'DBID='||dbid from v$database;
select 'DF_TOTAL='||count(*) from v$datafile;
select 'DF_BACKED='||count(distinct file#) from v$backup_datafile where file#>0 and completion_time>sysdate-30;
select 'DF_BKP_TIME='||to_char(max(completion_time),'YYYY-MM-DD HH24:MI') from v$backup_datafile where file#>0;
select 'ARCH_BKP='||count(*) from v$backup_redolog where first_time>sysdate-30;
select 'DB_BYTES='||sum(bytes) from v$datafile;
select 'ENC_BKP='||count(*) from v$backup_piece where encrypted='YES' and status='A';
select 'RU='||description from (select description from dba_registry_sqlpatch order by action_time desc) where rownum=1;
EOSQL
  # can the primary resolve the standby hosts? (redo shipping and an active duplicate connect FROM the primary)
  local i h
  for i in "${!NODE_HOSTS[@]}"; do
    h="${NODE_HOSTS[i]}"
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    printf "select 'RESOLVE_%s='||utl_inaddr.get_host_address('%s') from dual;\n" "$((i + 1))" "$h"
  done
  echo 'prompt DBCTL_AUDIT_END'
}

# Run the audit and fill PA[]. Returns 1 when the primary cannot be reached.
primary_audit_run() {
  local out line k v
  PA=()
  out="$( { printf 'set heading off feedback off pagesize 0 linesize 4000 trimspool on verify off echo off\nwhenever sqlerror continue\nconnect sys/"%s"@%s as sysdba\n' \
              "$DB_SYS_PASSWORD" "$PRIMARY_UNIQUE_NAME"; primary_audit_sql; printf 'exit\n'; } \
          | oracle_capture sqlplus -s /nolog | tr -d '\r' || true)"
  if ! grep -q '^DBCTL_AUDIT_BEGIN' <<<"$out"; then
    PA_ERR="$(grep -E '^(ORA|TNS|SP2)-[0-9]+' <<<"$out" | head -n3 || true)"
    return 1
  fi
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    if [[ "$k" == LN || "$k" == BKP || "$k" == CTLBKP ]]; then PA["$k"]+="${v}"$'\n'; else PA["$k"]="$v"; fi
  done <<<"$out"
  [[ -n "${PA[LOG_MODE]:-}" ]]
}

_audit_val() { printf '%s' "${PA[$1]:-}"; }

# index of the log_archive_dest_n that already ships to unique name $1 (empty if none)
_dest_for() {
  local u="${1^^}" n v
  for n in 2 3 4 5 6 7 8 9 10; do
    v="${PA[P_LOG_ARCHIVE_DEST_${n}]:-}"
    if [[ -n "$v" && "${v^^}" == *"${u}"* ]]; then echo "$n"; return 0; fi
  done
  return 1
}

_free_dest() {
  local n
  for n in 2 3 4 5 6 7 8 9 10; do
    if [[ -z "${PA[P_LOG_ARCHIVE_DEST_${n}]:-}" && " ${USED_DESTS:-} " != *" ${n} "* ]]; then
      USED_DESTS+=" ${n}"; echo "$n"; return 0
    fi
  done
  return 1
}

primary_listener_report() {
  local a h p bad="" ok="" regs known
  while IFS= read -r a; do
    h="${a%%:*}"; p="${a##*:}"
    if tcp_open "$h" "$p"; then ok+="${a} "; else bad+="${a} "; fi
  done < <(primary_addresses)
  if [[ -n "$ok" && -z "$bad" ]]; then chk PASS listeners "all configured primary listeners answer: ${ok% }"
  elif [[ -n "$ok" ]]; then chk WARN listeners "answer: ${ok% }; no answer from: ${bad% } (firewall? wrong port?)"
  else chk FAIL listeners "no configured primary listener answers from this server: ${bad% }"; fi

  # what the database itself says it listens on
  regs="$(printf '%s %s %s' "${PA[P_LOCAL_LISTENER]:-}" "${PA[P_REMOTE_LISTENER]:-}" "${PA[LN]:-}" \
          | tr -d ' ' | grep -oiE 'HOST=[A-Za-z0-9._-]+\)\(PORT=[0-9]+' | sed -E 's/HOST=//I; s/\)\(PORT=/:/I' | sort -u | tr '\n' ' ' || true)"
  if [[ -n "$regs" ]]; then
    log_info "listeners the primary registers with: ${regs}"
    known=" $(primary_addresses | tr '\n' ' ') "
    for a in $regs; do
      [[ "$known" == *" ${a} "* ]] || chk WARN listener-extra "primary reports listener ${a}; add it to PRIMARY_LISTENERS (or PRIMARY_LISTENERS_FILE) if the standby should use it"
    done
  elif [[ -n "${PA[P_LOCAL_LISTENER]:-}${PA[P_REMOTE_LISTENER]:-}" ]]; then
    log_info "primary local_listener='${PA[P_LOCAL_LISTENER]:-}' remote_listener='${PA[P_REMOTE_LISTENER]:-}' (names, not addresses: resolved by the primary's tnsnames/SCAN)"
    chk WARN listener-names "listener settings are aliases/SCAN names; list the real addresses in PRIMARY_LISTENERS if the default host:port is not right"
  else
    chk WARN listener-reg "the primary reports no explicit listener setting (default listener on 1521). Confirm host/port in PRIMARY_LISTENERS"
  fi
}

# Compare the primary's SGA with what THIS server can give a standby (shared memory limits, RAM, /dev/shm).
to_bytes() {
  local v="${1:-0}" n u
  n="${v//[!0-9]/}"; u="${v//[0-9]/}"; [[ -n "$n" ]] || { echo 0; return; }
  case "${u^^}" in K) echo $((n * 1024)) ;; M) echo $((n * 1048576)) ;; G) echo $((n * 1073741824)) ;; *) echo "$n" ;; esac
}

standby_memory_check() {
  local need=0 v shmmax shmall page mem shm mt
  for v in "${PA[P_SGA_MAX_SIZE]:-0}" "${PA[P_SGA_TARGET]:-0}" "${PA[P_MEMORY_MAX_TARGET]:-0}" "${PA[P_MEMORY_TARGET]:-0}"; do
    v="$(to_bytes "$v")"; (( v > need )) && need=$v
  done
  mt="$(to_bytes "${PA[P_MEMORY_TARGET]:-0}")"
  if [[ "$STANDBY_SGA_EXPLICIT" == "1" ]]; then need="$(to_bytes "$STANDBY_SGA")"; mt=0; fi
  (( need > 0 )) || return 0
  shmmax="$(cat /proc/sys/kernel/shmmax 2>/dev/null || echo 0)"
  shmall="$(cat /proc/sys/kernel/shmall 2>/dev/null || echo 0)"
  page="$(getconf PAGE_SIZE 2>/dev/null || echo 4096)"
  mem="$(awk '/^MemTotal:/ {print $2 * 1024}' /proc/meminfo 2>/dev/null || echo 0)"
  local gb=$((need / 1073741824))
  if (( shmmax > 0 && shmmax < need )); then
    chk WARN shm-max "SGA ${gb}G needed but kernel.shmmax here is $((shmmax / 1048576))M: the standby instance will fail to start (ORA-27104). sysctl -w kernel.shmmax=${need}, or set STANDBY_SGA to a smaller size"
  fi
  if (( shmall > 0 && shmall * page < need )); then
    chk WARN shm-all "SGA ${gb}G needed but kernel.shmall here allows $((shmall * page / 1048576))M. sysctl -w kernel.shmall=$(( (need + page - 1) / page ))"
  fi
  if (( mem > 0 && need * 10 > mem * 9 )); then
    chk WARN ram "SGA ${gb}G is close to or above this server's RAM ($((mem / 1073741824))G). Set STANDBY_SGA (and STANDBY_PGA) to a size that fits"
  fi
  if (( mt > 0 )); then
    shm="$(df -B1 --output=size /dev/shm 2>/dev/null | tail -n1 | tr -d ' ' || echo 0)"
    [[ "$shm" =~ ^[0-9]+$ ]] || shm=0
    if (( shm > 0 && shm < mt )); then
      chk WARN dev-shm "the primary uses memory_target=$((mt / 1073741824))G but /dev/shm here is $((shm / 1048576))M: mount -o remount,size=$(( mt / 1073741824 + 1 ))G /dev/shm, or set STANDBY_SGA"
    fi
  fi
}

primary_evaluate() {
  local u n need cfg="" cur existing v want srlneed
  USED_DESTS=""; CHG_ONLINE=""; CHG_MANUAL=""

  [[ "${PA[ROLE]:-}" == "PRIMARY" ]] && chk PASS role "${PRIMARY_UNIQUE_NAME} is a PRIMARY" || chk FAIL role "database role is '${PA[ROLE]:-?}', expected PRIMARY"
  [[ "${PA[DBNAME]:-}" == "${DB_NAME^^}" || "${PA[DBNAME]:-}" == "${DB_NAME}" ]] \
    && chk PASS db_name "db_name ${PA[DBNAME]}" || chk FAIL db_name "primary db_name is '${PA[DBNAME]:-?}' but DB_NAME=${DB_NAME}"
  [[ "${PA[DBUNIQ]:-}" == "$PRIMARY_UNIQUE_NAME" ]] \
    && chk PASS unique_name "db_unique_name ${PA[DBUNIQ]}" || chk FAIL unique_name "primary db_unique_name is '${PA[DBUNIQ]:-?}' but PRIMARY_UNIQUE_NAME=${PRIMARY_UNIQUE_NAME}"
  if [[ -n "${PA[HOST]:-}" && "${PA[HOST]%%.*}" != "${PRIMARY_HOST%%.*}" ]]; then
    chk WARN host "primary instance host is ${PA[HOST]}, PRIMARY_HOST is ${PRIMARY_HOST} (fine behind a VIP/alias)"
  fi

  # version / edition
  local major="${PA[VERSION]%%.*}" okv=0
  case "$ORACLE_VERSION" in 19c) [[ "$major" == 19 ]] && okv=1 ;; 26ai) [[ "$major" == 23 || "$major" == 26 ]] && okv=1 ;; esac
  if (( okv )); then chk PASS version "primary ${PA[VERSION]:-?} matches ORACLE_VERSION=${ORACLE_VERSION}"
  else chk FAIL version "primary is ${PA[VERSION]:-?} but this server installs ${ORACLE_VERSION}: major versions must match"; fi
  if [[ -n "${PA[RU]:-}" ]]; then log_info "primary latest patch: ${PA[RU]}  (compare with 'opatch lspatches' here; the Release Update should match)"; fi
  if [[ "${PA[BANNER]:-}" == *Enterprise* ]]; then chk PASS edition "Enterprise Edition (Data Guard licensed feature: confirm your license)"
  else chk FAIL edition "primary is not Enterprise Edition (${PA[BANNER]:-unknown}); Data Guard needs EE"; fi
  [[ "${PA[CDB]:-}" == "YES" && "$DB_CDB" == "1" || "${PA[CDB]:-NO}" == "NO" && "$DB_CDB" != "1" ]] \
    && chk PASS cdb "CDB=${PA[CDB]:-NO} as configured" || chk WARN cdb "primary CDB=${PA[CDB]:-?}, config DB_CDB=${DB_CDB} (the duplicate copies the primary's layout)"

  if [[ -n "${PA[P_COMPATIBLE]:-}" ]]; then
    if [[ -n "$STANDBY_COMPATIBLE" && "$STANDBY_COMPATIBLE" != "${PA[P_COMPATIBLE]}" ]]; then
      chk WARN compatible "primary compatible=${PA[P_COMPATIBLE]} but STANDBY_COMPATIBLE=${STANDBY_COMPATIBLE}"
    else
      log_info "primary compatible=${PA[P_COMPATIBLE]} (set STANDBY_COMPATIBLE=${PA[P_COMPATIBLE]} only if the standby software's default differs)"
    fi
  fi

  standby_memory_check

  # the primary must be able to reach the standbys by name (redo transport, active duplicate, broker)
  local ri=1
  for u in "${NODE_HOSTS[@]}"; do
    if [[ -n "${PA[RESOLVE_${ri}]:-}" ]]; then chk PASS "resolve-${ri}" "the primary resolves ${u} (${PA[RESOLVE_${ri}]})"
    else chk WARN "resolve-${ri}" "the primary cannot resolve ${u}: add it to DNS or the primary's /etc/hosts"; fi
    ri=$((ri + 1))
  done

  # unsupported layouts
  if [[ "${PA[P_CLUSTER_DATABASE]:-}" == "TRUE" ]]; then chk FAIL rac "RAC primary: this tool builds a single-instance standby of a single-instance primary only"; fi
  if [[ "${PA[P_CONTROL_FILES]:-}${PA[P_DB_CREATE_FILE_DEST]:-}" == *"+"* ]]; then
    chk WARN asm "primary uses ASM; the standby is built on file systems (DATA_DEST/FRA_DEST) with OMF, which RMAN handles"
  fi
  if [[ "${PA[WALLET]:-}" == "OPEN" || "${PA[WALLET]:-}" == OPEN_* || "${PA[ENC_TS]:-0}" != "0" ]]; then
    chk WARN tde "TDE in use (wallet ${PA[WALLET]:-?}, ${PA[ENC_TS]:-0} encrypted tablespaces): copy the wallet to this server before the duplicate"
  fi

  # --- mandatory: need a restart, never applied by the tool
  if [[ "${PA[LOG_MODE]:-}" == "ARCHIVELOG" ]]; then chk PASS archivelog "ARCHIVELOG mode"
  else
    chk FAIL archivelog "primary is in NOARCHIVELOG mode (needs a restart to change)"
    CHG_MANUAL+="-- ARCHIVELOG: needs downtime.  shutdown immediate; startup mount; alter database archivelog; alter database open;
"
  fi
  case "${PA[P_REMOTE_LOGIN_PASSWORDFILE]:-}" in
    EXCLUSIVE|SHARED) chk PASS pwfile "remote_login_passwordfile=${PA[P_REMOTE_LOGIN_PASSWORDFILE]}" ;;
    *) chk FAIL pwfile "remote_login_passwordfile=${PA[P_REMOTE_LOGIN_PASSWORDFILE]:-NONE}: redo transport needs EXCLUSIVE (restart)"
       CHG_MANUAL+="-- password file: static parameter, needs a restart.  alter system set remote_login_passwordfile=EXCLUSIVE scope=spfile;
" ;;
  esac

  # --- online-safe items
  if [[ "${PA[FORCE_LOGGING]:-}" == "YES" ]]; then chk PASS force_logging "force logging on"
  else chk FAIL force_logging "force logging is off"; CHG_ONLINE+="alter database force logging;
"; fi

  # log_archive_config: keep what is there, add the missing members
  cur="${PA[P_LOG_ARCHIVE_CONFIG]:-}"
  existing="$(sed -nE 's/.*DG_CONFIG=\(([^)]*)\).*/\1/Ip' <<<"$cur")"
  want="$PRIMARY_UNIQUE_NAME"
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do want+=",${u}"; done
  cfg="${existing:-}"
  for u in $(tr ',' ' ' <<<"$want"); do
    [[ ",${cfg^^}," == *",${u^^},"* ]] || cfg+="${cfg:+,}${u}"
  done
  if [[ "$USE_BROKER" == "1" ]]; then
    log_info "USE_BROKER=1: the broker sets log_archive_config and the redo destinations when the standby is added"
  else
    if [[ -n "$existing" && "$cfg" == "$existing" ]]; then chk PASS log_archive_config "DG_CONFIG already lists all members"
    else chk FAIL log_archive_config "DG_CONFIG lacks some members"; CHG_ONLINE+="alter system set log_archive_config='DG_CONFIG=(${cfg})' scope=both;
"; fi
    for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
      if n="$(_dest_for "$u")"; then chk PASS "dest-${u}" "log_archive_dest_${n} already ships to ${u}"
      elif n="$(_free_dest)"; then
        chk FAIL "dest-${u}" "no log_archive_dest ships redo to ${u}"
        need="SERVICE=${u} ${REDO_TRANSPORT}"; if [[ "$REDO_TRANSPORT" == "SYNC" ]]; then need+=" AFFIRM"; fi
        CHG_ONLINE+="alter system set log_archive_dest_${n}='${need} VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=${u}' scope=both;
alter system set log_archive_dest_state_${n}=ENABLE scope=both;
"
      else chk FAIL "dest-${u}" "no free log_archive_dest_n (2..10) on the primary"; fi
    done
  fi
  if [[ "$USE_BROKER" == "1" ]]; then
    if [[ "${PA[P_DG_BROKER_START]:-}" == "TRUE" ]]; then chk PASS dg_broker_start "dg_broker_start=TRUE"
    else chk FAIL dg_broker_start "dg_broker_start is ${PA[P_DG_BROKER_START]:-FALSE} (USE_BROKER=1)"; CHG_ONLINE+="alter system set dg_broker_start=TRUE scope=both;
"; fi
  fi
  if [[ -n "${PA[P_FAL_SERVER]:-}" ]]; then chk PASS fal_server "fal_server=${PA[P_FAL_SERVER]}"
  else chk WARN fal_server "fal_server is empty (needed for gap resolution after a role change)"; CHG_ONLINE+="alter system set fal_server='$(IFS=,; echo "${STANDBY_UNIQUE_NAMES[*]}")' scope=both;
"; fi
  if [[ "${PA[P_STANDBY_FILE_MANAGEMENT]:-}" == "AUTO" ]]; then chk PASS standby_file_mgmt "standby_file_management=AUTO"
  else chk WARN standby_file_mgmt "standby_file_management is ${PA[P_STANDBY_FILE_MANAGEMENT]:-MANUAL}"; CHG_ONLINE+="alter system set standby_file_management=AUTO scope=both;
"; fi

  # standby redo logs
  srlneed=$(( ${PA[ONLINE_GROUPS]:-0} + 1 ))
  if (( ${PA[SRL]:-0} >= srlneed && ${PA[SRL_MIN_BYTES]:-0} >= ${PA[ONLINE_BYTES]:-0} )); then
    chk PASS standby_redo "${PA[SRL]} standby redo logs (>= ${srlneed}) of adequate size"
  else
    if [[ "$REDO_TRANSPORT" == "SYNC" ]]; then n=FAIL; else n=WARN; fi
    chk "$n" standby_redo "${PA[SRL]:-0} standby redo logs, need ${srlneed} of ${PA[ONLINE_BYTES]:-?} bytes (real-time apply / role change)"
    CHG_ONLINE+="$(srl_plsql)
"
  fi
  if [[ "$DUPLICATE_METHOD" == "backup" && "$BACKUP_SOURCE" == "target" ]]; then
    local bh seen=0 miss=0 missl="" cl ct ch cstd="" cany=""
    # restore order: 1) the control file backup, 2) the datafiles, 3) archived logs / recovery
    while IFS= read -r cl; do
      [[ -n "$cl" ]] || continue
      ct="${cl%%|*}"; ch="${cl#*|}"
      [[ -r "$ch" ]] || continue
      if [[ "$ct" == STANDBY && -z "$cstd" ]]; then cstd="$ch"; fi
      if [[ -z "$cany" ]]; then cany="$ch"; fi
    done <<<"${PA[CTLBKP]:-}"
    if [[ -n "$cstd" ]]; then
      chk PASS ctl-backup "restore order: (1) standby control file from ${cstd}, (2) datafiles, (3) archived logs and recovery. RMAN duplicate does this in that order"
    elif [[ -n "$cany" ]]; then
      chk WARN ctl-backup "only a normal control file backup is readable here (${cany}), no standby control file backup. For the cleanest result run on the primary: backup current controlfile for standby format '<same folder>/stby_ctl_%U'; then copy it here"
    else
      chk FAIL ctl-backup "no readable control file backup for the duplicate: on the primary run backup current controlfile for standby format '<folder>/stby_ctl_%U'; copy it to the SAME path on this server"
    fi
    while IFS= read -r bh; do
      [[ -n "$bh" ]] || continue
      seen=$((seen + 1))
      if [[ -r "$bh" ]]; then :; else miss=$((miss + 1)); (( miss <= 3 )) && missl+=" ${bh}"; fi
    done <<<"${PA[BKP]:-}"
    if (( seen == 0 )); then
      chk FAIL backup-pieces "the primary records no disk backup from the last 30 days: take a full backup (backup database plus archivelog all; backup current controlfile for standby; backup spfile) or use DUPLICATE_METHOD=active"
    elif (( miss == 0 )); then
      chk PASS backup-pieces "all ${seen} recent backup pieces recorded on the primary are readable on this server under the same path"
    elif (( miss == seen )); then
      chk FAIL backup-pieces "none of the ${seen} backup pieces recorded on the primary exist on this server (e.g.${missl}): copy them to the SAME paths, or set BACKUP_SOURCE=location with BACKUP_LOCATION"
    else
      chk WARN backup-pieces "${miss} of ${seen} recorded backup pieces are missing here (e.g.${missl}); fine only if they are old pieces the duplicate does not need"
    fi
  fi
  if [[ "${PA[FRA_USED_PCT]:-0}" =~ ^[0-9]+$ ]] && (( ${PA[FRA_USED_PCT]:-0} >= 80 )); then
    chk WARN fra "recovery area ${PA[FRA_USED_PCT]}% full: archive logs for the standby are retained until shipped"
  fi
  if [[ "${PA[FLASHBACK]:-}" != "YES" ]]; then log_info "flashback is off on the primary (recommended for fast standby reinstatement, not required)"; fi
  if [[ "${PA[PROT_MODE]:-}" != "${PROTECTION_MODE^^}" && "${PA[PROT_MODE]:-}" != "${PROTECTION_MODE}" ]]; then
    log_info "primary protection mode is ${PA[PROT_MODE]:-?}; PROTECTION_MODE=${PROTECTION_MODE} is applied by the broker step only"
  fi
  CHG_MANUAL+="-- tnsnames.ora on the PRIMARY (add these aliases to the file in its network/admin; redo shipping and the broker use them):
"
  local hi=0
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    CHG_MANUAL+="$(tns_entry "$u" "${NODE_HOSTS[hi]}" | sed 's/^/-- /')
"
    hi=$((hi + 1))
  done
  CHG_MANUAL+="-- Broker/switchover: the primary listener needs a static ${PRIMARY_UNIQUE_NAME}_DGMGRL service (listener.ora) for the broker to restart it. Not checked remotely.
"
}

primary_write_outputs() {
  local ts f r
  ts="$(date +%Y%m%d_%H%M%S)"
  mkdir -p "$REPORT_DIR" 2>/dev/null || { log_warn "cannot create ${REPORT_DIR}; report not written"; return 0; }
  f="${REPORT_DIR}/primary_changes_${PRIMARY_UNIQUE_NAME}_${ts}.sql"
  r="${REPORT_DIR}/primary_audit_${PRIMARY_UNIQUE_NAME}_${ts}.txt"
  {
    echo "-- dbctl: changes needed on primary ${PRIMARY_UNIQUE_NAME} for standby(s): ${STANDBY_UNIQUE_NAMES[*]}"
    echo "-- Generated ${ts}${CHANGE_TICKET:+ for change ${CHANGE_TICKET}}. NOT executed by dbctl. Review, get approval, run as SYSDBA."
    echo "-- ---- online statements ----"
    if [[ -n "$CHG_ONLINE" ]]; then printf '%s' "$CHG_ONLINE"; else echo "-- none"; fi
    echo "-- ---- manual / needs downtime ----"
    printf '%s' "$CHG_MANUAL"
  } >"$f"
  {
    echo "dbctl primary audit of ${PRIMARY_UNIQUE_NAME} (${PRIMARY_HOST}) at ${ts}${CHANGE_TICKET:+, change ${CHANGE_TICKET}}"
    echo "Only SELECT statements were run. No password or secret is recorded here."
    local k
    for k in $(printf '%s\n' "${!PA[@]}" | sort); do
      [[ "$k" == LN || "$k" == BKP || "$k" == CTLBKP ]] && continue
      printf '%s=%s\n' "$k" "${PA[$k]}"
    done
  } >"$r"
  chmod 640 "$f" "$r" 2>/dev/null || true
  log_info "audit report:   ${r}"
  log_info "change script:  ${f}"
  PRIMARY_CHANGES_FILE="$f"
}

primary_apply_changes() {
  local out
  if [[ -z "$CHG_ONLINE" ]]; then return 0; fi
  if [[ "$PRIMARY_CHANGES" != "apply" ]]; then
    log_warn "the primary needs changes. dbctl did NOT touch it. Give ${PRIMARY_CHANGES_FILE:-the change script} to the primary's DBA, or set PRIMARY_CHANGES=apply CONFIRM_PRIMARY_CHANGES=1 CHANGE_TICKET=<id>"
    return 0
  fi
  if [[ "$CONFIRM_PRIMARY_CHANGES" != "1" || -z "$CHANGE_TICKET" ]]; then
    die "PRIMARY_CHANGES=apply needs CONFIRM_PRIMARY_CHANGES=1 and a CHANGE_TICKET (approved change). Nothing was changed on the primary."
  fi
  log_warn "applying online-safe changes to PRIMARY ${PRIMARY_UNIQUE_NAME} under change ${CHANGE_TICKET}"
  out="$( { printf 'set heading off feedback on pagesize 0 linesize 1000 echo on\nwhenever sqlerror exit failure\nconnect sys/"%s"@%s as sysdba\n%s\nexit\n' \
            "$DB_SYS_PASSWORD" "$PRIMARY_UNIQUE_NAME" "$CHG_ONLINE"; } | oracle_capture sqlplus -s /nolog 2>&1)" \
    || { printf '%s\n' "$out" >>"${CUR_LOG:-/dev/null}"; die "applying changes to the primary failed (see log); fix and re-run"; }
  printf '%s\n' "$out" >>"${CUR_LOG:-/dev/null}"
  log_info "primary changes applied (${CHANGE_TICKET}); re-run primary_check to confirm"
}

# The standby steps must never run on the existing primary's own server (a forced --role on the wrong machine).
standby_host_guard() {
  [[ "$WORKFLOW" == "standby" ]] || return 0
  if _node_matches "$PRIMARY_HOST" "${PRIMARY_IP:-}"; then
    die "this machine is the PRIMARY (${PRIMARY_HOST}). Standby steps must run on the standby server (${THIS_HOST}); nothing was changed here. From the primary, use: ./dbctl.sh standby --pwfile <file> (runs the standby steps on the standby over SSH)"
  fi
}

# Say what Oracle answered and what usually fixes it. The error text never contains the password.
primary_connect_hint() {
  local e l
  if [[ -n "$PA_ERR" ]]; then
    while IFS= read -r l; do log_error "  oracle says: ${l}"; done <<<"$PA_ERR"
  else
    log_error "  oracle returned nothing: sqlplus not found, or the connection hung. Test by hand as the ${OS_USER} user: TNS_ADMIN=${TNS_ADMIN_DIR} sqlplus /nolog  then  connect sys@${PRIMARY_UNIQUE_NAME} as sysdba"
  fi
  e="$PA_ERR"
  case "$e" in
    *ORA-01017*) log_error "  => wrong SYS password for ${PRIMARY_UNIQUE_NAME} (DB_SYS_PASSWORD must be the PRIMARY's SYS password)" ;;
    *ORA-12154*|*ORA-12162*|*TNS-03505*) log_error "  => the alias ${PRIMARY_UNIQUE_NAME} is not in ${TNS_ADMIN_DIR}/tnsnames.ora" ;;
    *ORA-12541*|*TNS-12541*|*ORA-12170*|*ORA-12545*) log_error "  => nothing answers at the primary's listener address: check PRIMARY_HOST/PRIMARY_PORT, the primary's firewall and listener (tnsping ${PRIMARY_UNIQUE_NAME})" ;;
    *ORA-12514*|*ORA-12505*) log_error "  => the listener is reachable but does not know service '${PRIMARY_SERVICE_NAME}'. On the primary run: lsnrctl services. Copy the exact service name (often <db_unique_name>.<db_domain>) into PRIMARY_SERVICE_NAME in the config, then run this step again" ;;
    *ORA-01031*) log_error "  => SYS has no SYSDBA login over the network: the primary needs remote_login_passwordfile=EXCLUSIVE and a password file" ;;
    *ORA-28000*|*ORA-28009*) log_error "  => account locked or SYS needs AS SYSDBA (check the primary)" ;;
  esac
  log_error "  full output is not stored (it could contain the connect string); re-run with the sqlplus test above for details"
}

# Cheap checks before the SQL login, so the failure names the real layer (name, network, listener, service).
primary_diagnose() {
  local a h p ok="" bad="" out
  if ! getent hosts "$PRIMARY_HOST" >/dev/null 2>&1; then
    if [[ -n "${PRIMARY_IP:-}" ]]; then
      chk WARN dns "${PRIMARY_HOST} does not resolve here; using the hosts entry/IP ${PRIMARY_IP} if one exists"
    else
      chk FAIL dns "${PRIMARY_HOST} does not resolve on this server. Add it to DNS or ${HOSTS_FILE}, or set PRIMARY_IP in the config (MANAGE_HOSTS=1 then adds it)"
      return 1
    fi
  fi
  while IFS= read -r a; do
    h="${a%%:*}"; p="${a##*:}"
    if tcp_open "$h" "$p"; then ok+="${a} "; else bad+="${a} "; fi
  done < <(primary_addresses)
  if [[ -z "$ok" ]]; then
    chk FAIL network "no primary listener answers (${bad% }). Check: the primary's listener is running (lsnrctl status), the port is right (PRIMARY_PORT), and its firewall allows this server (firewall-cmd --add-port=${PRIMARY_PORT}/tcp on the primary)"
    return 1
  fi
  if [[ -x "${ORACLE_HOME}/bin/tnsping" ]]; then
    out="$(oracle_capture tnsping "$PRIMARY_UNIQUE_NAME" 2>&1 | tr -d '\r' | grep -E '^(OK|TNS-)' | head -n2 || true)"
    case "$out" in
      OK*) log_info "tnsping ${PRIMARY_UNIQUE_NAME}: ${out}" ;;
      *TNS-03505*|*TNS-12154*) chk FAIL tnsping "alias ${PRIMARY_UNIQUE_NAME} not found in ${TNS_ADMIN_DIR}/tnsnames.ora" ; return 1 ;;
      *TNS-*) chk FAIL tnsping "tnsping ${PRIMARY_UNIQUE_NAME} failed: ${out}"; return 1 ;;
    esac
  fi
  chk PASS reach "primary listener answers: ${ok% }"
  return 0
}

# one audit pass. Returns 1 when the primary is not ready.
_primary_audit_cycle() {
  CHK_PASS=0; CHK_WARN=0; CHK_FAIL=0; PRIMARY_CHANGES_FILE=""
  primary_diagnose || { print_summary; return 1; }
  if ! primary_audit_run; then
    chk FAIL primary-connect "cannot connect to ${PRIMARY_UNIQUE_NAME} as SYSDBA (tnsping ${PRIMARY_UNIQUE_NAME}; password; listener; password file)"
    primary_connect_hint
    print_summary
    return 1
  fi
  chk PASS primary-connect "connected to ${PRIMARY_UNIQUE_NAME} (read-only audit)"
  primary_audit_save
  primary_evaluate
  primary_listener_report
  primary_write_outputs
  primary_apply_changes
  print_summary
  (( CHK_FAIL == 0 ))
}

# ask the DBA to fix the primary, wait for "Done", audit again. WAIT_FOR_DBA=2 (remote runs): only show the script and stop.
_primary_wait_for_dba() {
  local ans
  [[ -n "${PRIMARY_CHANGES_FILE:-}" && -r "$PRIMARY_CHANGES_FILE" ]] || return 1   # nothing the DBA can apply (e.g. no connection)
  log_section "parameter-change file for the primary: ${PRIMARY_CHANGES_FILE}"
  sed 's/^/  | /' "$PRIMARY_CHANGES_FILE" >&2
  if [[ "$WAIT_FOR_DBA" != "1" ]]; then return 1; fi
  if [[ ! -t 0 && ! -r /dev/tty ]]; then
    log_warn "no terminal to ask the DBA on: apply the changes above on the primary, then run the same command again"
    return 1
  fi
  printf '\n  Ask the primary DBA to apply the changes in the file above (online items; restart items in a planned window).\n' >&2
  printf '  Type Done when they are applied (dbctl then audits again), or Quit to stop: ' >&2
  if ! read -r ans </dev/tty; then return 1; fi
  case "${ans,,}" in done|yes|y|ok) return 0 ;; *) log_warn "stopped by the operator; nothing was built"; return 2 ;; esac
}

step_primary_check() {
  log_section "primary_check: read-only audit of ${PRIMARY_UNIQUE_NAME} (${PRIMARY_HOST})"
  [[ "$THIS_ROLE" == "standby" ]] || die "primary_check must run on a standby node"
  standby_host_guard
  require_password
  if (( ! DRY_RUN )) && [[ ! -x "${ORACLE_HOME}/bin/oracle" ]]; then
    die "no Oracle software in ${ORACLE_HOME} on this server. Install it first on the standby: ./dbctl.sh deploy --role standby --index ${INDEX} --steps os_prep,software (run on the STANDBY server, with ORACLE_HOME matching where it is installed)"
  fi
  net_config
  if (( DRY_RUN )); then
    log_info "would connect to ${PRIMARY_UNIQUE_NAME} as SYSDBA and run SELECT statements only (parameters, redo, listeners)"
    log_info "would test the primary listener(s): $(primary_addresses | tr '\n' ' ')"
    log_info "would write primary_audit_*.txt and primary_changes_*.sql to ${REPORT_DIR}; the primary is never changed by default"
    return 0
  fi
  local rc
  while ! _primary_audit_cycle; do
    rc=0; _primary_wait_for_dba || rc=$?
    if (( rc != 0 )); then
      log_error "the primary does not meet the requirements yet; the standby will not be built (apply the parameter-change file on the primary, then run again)"
      return 1
    fi
  done
}
