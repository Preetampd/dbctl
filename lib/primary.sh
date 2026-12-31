#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: dg_primary - prepare the (already created) primary database for Data Guard.
# shellcheck shell=bash

# Idempotent PL/SQL: add standby redo logs until there is one more group than online redo
# (same size, thread 1). Used on the primary and again on each standby. Works with and without
# db_create_file_dest: without it the files are named explicitly next to the online redo logs
# (or placed in the same ASM disk group).
srl_plsql() {
  cat <<'EOSQL'
declare
  v_groups number; v_bytes number; v_srl number; v_max number;
  v_omf varchar2(512); v_member varchar2(1024); v_dir varchar2(1024);
begin
  select max(bytes), count(*) into v_bytes, v_groups from v$log where thread# = 1;
  select count(*) into v_srl from v$standby_log where thread# = 1;
  select max(group#) into v_max from v$logfile;
  select max(value) into v_omf from v$parameter where name = 'db_create_file_dest';
  select min(member) into v_member from v$logfile where type = 'ONLINE';
  if v_member like '+%' then
    v_dir := substr(v_member, 1, instr(v_member, '/') - 1);
  else
    v_dir := substr(v_member, 1, instr(v_member, '/', -1));
  end if;
  for i in 1 .. (v_groups + 1 - v_srl) loop
    if v_omf is not null then
      execute immediate 'alter database add standby logfile thread 1 size ' || v_bytes;
    elsif v_member like '+%' then
      execute immediate 'alter database add standby logfile thread 1 (''' || v_dir || ''') size ' || v_bytes;
    else
      execute immediate 'alter database add standby logfile thread 1 group ' || (v_max + i)
        || ' (''' || v_dir || 'srl' || (v_max + i) || '.log'') size ' || v_bytes;
    end if;
  end loop;
end;
/
EOSQL
}

primary_prepare() {
  local v=""

  enable_archivelog

  v="$(sql_value 'select force_logging from v$database;')" || v=""
  if [[ "$v" != "YES" ]]; then sql_exec "alter database force logging;"; else log_info "force logging already on"; fi

  v="$(sql_value 'select flashback_on from v$database;')" || v=""
  if [[ "$v" == "NO" || -z "$v" ]]; then sql_exec "alter database flashback on;"; else log_info "flashback already on (${v})"; fi

  v="$(sql_value "select value from v\$parameter where name='db_create_file_dest';")" || v=""
  if [[ -z "$v" ]]; then sql_exec "alter system set db_create_file_dest='${DATA_DEST}' scope=both;"; fi

  # standby redo logs: one more group than online redo, same size (single instance, thread 1)
  sql_exec "$(srl_plsql)"
}

primary_dg_params() {
  local cfg="$PRIMARY_UNIQUE_NAME" u n=2 fal="" sql dest
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    cfg+=",${u}"
    fal+="${fal:+,}${u}"
  done
  sql="alter system set log_archive_config='DG_CONFIG=(${cfg})' scope=both;
alter system set log_archive_dest_1='LOCATION=USE_DB_RECOVERY_FILE_DEST VALID_FOR=(ALL_LOGFILES,ALL_ROLES) DB_UNIQUE_NAME=${PRIMARY_UNIQUE_NAME}' scope=both;"
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    dest="SERVICE=${u} ${REDO_TRANSPORT}"
    if [[ "$REDO_TRANSPORT" == "SYNC" ]]; then dest+=" AFFIRM"; fi
    dest+=" VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=${u}"
    sql+="
alter system set log_archive_dest_${n}='${dest}' scope=both;
alter system set log_archive_dest_state_${n}=ENABLE scope=both;"
    n=$((n + 1))
  done
  sql+="
alter system set fal_server='${fal}' scope=both;
alter system set standby_file_management=AUTO scope=both;
alter system set dg_broker_start=TRUE scope=both;"
  sql_exec "$sql"
}

step_dg_primary() {
  log_section "dg_primary on ${THIS_HOST} (${PRIMARY_UNIQUE_NAME})"
  [[ "$THIS_ROLE" == "primary" ]] || die "dg_primary must run on the primary node"
  net_config
  if (( ! DRY_RUN )); then db_exists || die "database ${ORACLE_SID} does not exist yet: run the database step first"; fi
  ensure_instance_open
  primary_prepare
  primary_dg_params
}
