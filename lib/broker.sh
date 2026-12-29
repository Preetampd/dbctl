#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl steps: broker (create the Data Guard configuration) and verify (health + log-switch test).
# shellcheck shell=bash

# Existing production primary (standby workflow): adding a standby to the broker changes the
# primary's configuration, so it needs an explicit confirmation and a change ticket.
_broker_change_allowed() {
  [[ "$WORKFLOW" == "standby" ]] || return 0
  (( DRY_RUN )) && return 0
  [[ "$CONFIRM_PRIMARY_CHANGES" == "1" && -n "$CHANGE_TICKET" ]]
}

step_broker() {
  log_section "broker on ${THIS_HOST}"
  if [[ "$WORKFLOW" == "dataguard" ]]; then
    [[ "$THIS_ROLE" == "primary" ]] || die "broker must run on the primary node"
  fi
  if [[ "$USE_BROKER" != "1" ]]; then log_info "USE_BROKER=0: skipping broker configuration"; return 0; fi
  require_password

  local show="" u cmds=""
  show="$(dgmgrl_run 'show configuration;')" || show=""
  if [[ -z "$show" ]] || grep -q 'ORA-16532' <<<"$show"; then
    log_info "no broker configuration yet; creating ${DG_CONFIG_NAME}"
    if _broker_change_allowed; then dgmgrl_run "create configuration '${DG_CONFIG_NAME}' as primary database is '${PRIMARY_UNIQUE_NAME}' connect identifier is ${PRIMARY_UNIQUE_NAME};" >/dev/null || true; fi
    show=""
  else
    log_info "broker configuration exists; adding any missing standbys"
  fi

  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    if grep -Eq "^[[:space:]]*${u}[[:space:]]+-" <<<"$show"; then
      log_info "standby ${u} already in configuration"
    else
      cmds+="add database '${u}' as connect identifier is ${u} maintained as physical;
"
    fi
  done
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    cmds+="edit database '${u}' set property LogXptMode='${REDO_TRANSPORT}';
"
  done
  if ! grep -qE "Protection Mode:[[:space:]]*${PROTECTION_MODE}\b" <<<"$show" || [[ "$WORKFLOW" != "standby" ]]; then
    cmds+="edit configuration set protection mode as ${PROTECTION_MODE};
"
  fi
  cmds+="enable configuration;
"
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    cmds+="edit database '${u}' set state='apply-on';
"
  done
  cmds+="show configuration;"
  local out
  if ! _broker_change_allowed; then
    log_warn "broker changes the existing primary's configuration, so dbctl did not run them (needs CONFIRM_PRIMARY_CHANGES=1 and CHANGE_TICKET). Run on the primary:"
    while IFS= read -r l; do log_info "  dgmgrl> ${l}"; done <<<"$cmds"
    return 0
  fi
  out="$(dgmgrl_run "$cmds")" || out=""
  if (( ! DRY_RUN )); then
    printf '%s\n' "$out" >>"${CUR_LOG:-/dev/null}"
    if grep -q 'ORA-' <<<"$out"; then log_warn "dgmgrl reported ORA- messages (see log); verify will confirm health"; fi
  fi
}

# Poll until the broker configuration is SUCCESS or the timeout expires.
_wait_config_success() {
  local deadline=$((SECONDS + VERIFY_TIMEOUT)) show=""
  while :; do
    show="$(dgmgrl_run 'show configuration;')" || show=""
    if grep -q '^SUCCESS' <<<"$show"; then return 0; fi
    if (( SECONDS >= deadline )); then
      printf '%s\n' "$show" >>"${CUR_LOG:-/dev/null}"
      return 1
    fi
    sleep "$VERIFY_INTERVAL"
  done
}

# On an apply failure, collect the evidence that usually explains it, and say what to do.
verify_diagnose() {
  local u="$1" destn="$2" dest mrp gap
  dest="$(sql_value "select status||' error='||nvl(error,'none')||' gap='||nvl(gap_status,'none') from v\$archive_dest_status where dest_id=${destn};")" || dest=""
  mrp="$(sql_remote "$u" "select process||' '||status||' seq='||sequence# from v\$managed_standby where process like 'MRP%';")" || mrp=""
  gap="$(sql_remote "$u" "select count(*) from v\$archive_gap;")" || gap=""
  log_info "diagnosis for ${u}:"
  log_info "  primary -> ${u} (log_archive_dest_${destn}): ${dest:-no answer}"
  log_info "  standby managed recovery:           ${mrp:-no answer}"
  log_info "  standby archive gap rows:           ${gap:-no answer}"
  if [[ "$dest" == *"error="* && "$dest" != *"error=none"* ]]; then
    log_info "  => the PRIMARY cannot ship redo to ${u}: fix the error above (tnsping ${u}, port ${LISTENER_PORT}, password file, standby listener)"
  elif [[ "$gap" =~ ^[1-9] ]]; then
    log_info "  => the standby has an archive gap: check fal_server on the standby resolves ${PRIMARY_UNIQUE_NAME} (tnsping ${PRIMARY_UNIQUE_NAME}) and the logs still exist on the primary"
  elif [[ "$mrp" == *WAIT_FOR_LOG* || "$mrp" == *APPLYING_LOG* ]]; then
    log_info "  => apply is running; the standby is probably just behind (slow CPU or disk). Check 'show database ${u}' for Apply Lag, or raise VERIFY_TIMEOUT"
  else
    log_info "  => see the standby alert log and: select * from v\$dataguard_status order by timestamp desc;"
  fi
}

step_verify() {
  log_section "verify (post-checks) on ${THIS_HOST}"
  local ext=0
  if [[ "$WORKFLOW" == "standby" ]]; then ext=1; else [[ "$THIS_ROLE" == "primary" ]] || die "verify must run on the primary node"; fi
  require_password
  CHK_PASS=0; CHK_WARN=0; CHK_FAIL=0

  if (( DRY_RUN )); then
    dgmgrl_run 'show configuration;' >/dev/null
    if (( ! ext )); then sql_exec "alter system archive log current;"; fi
    local u
    for u in "${STANDBY_UNIQUE_NAMES[@]}"; do sql_remote "$u" "select max(sequence#) from v\$archived_log where applied='YES';"; done
    log_info "dry-run: verification skipped"
    return 0
  fi

  if [[ "$USE_BROKER" == "1" ]]; then
    if _wait_config_success; then chk PASS broker "configuration status SUCCESS"
    else chk FAIL broker "configuration not SUCCESS within ${VERIFY_TIMEOUT}s (see log)"; fi
  fi

  local role seq
  if (( ext )); then role="$(sql_remote "$PRIMARY_UNIQUE_NAME" 'select database_role from v$database;')" || role=""
  else role="$(sql_value 'select database_role from v$database;')" || role=""; fi
  if [[ "$role" == "PRIMARY" ]]; then chk PASS primary-role "${PRIMARY_UNIQUE_NAME} is PRIMARY"
  else chk FAIL primary-role "unexpected role '${role}'"; fi

  if (( ext )); then
    # production primary: no forced log switch unless asked for; compare with what it has archived
    if [[ "${VERIFY_LOG_SWITCH:-0}" == "1" ]]; then sql_remote "$PRIMARY_UNIQUE_NAME" "alter system archive log current;" >/dev/null; fi
    seq="$(sql_remote "$PRIMARY_UNIQUE_NAME" 'select max(sequence#) from v$archived_log where thread#=1 and resetlogs_change#=(select resetlogs_change# from v$database);')" || seq=0
  else
    sql_exec "alter system archive log current;" >/dev/null
    seq="$(sql_value 'select max(sequence#) from v$archived_log where thread#=1 and resetlogs_change#=(select resetlogs_change# from v$database);')" || seq=0
  fi
  seq="${seq:-0}"

  local u applied deadline
  local mrp mrp_deadline destn=1
  for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
    destn=$((destn + 1))
    # is managed recovery running? (the broker may need a moment to start it)
    mrp_deadline=$((SECONDS + (VERIFY_TIMEOUT < 60 ? VERIFY_TIMEOUT : 60)))
    while :; do
      mrp="$(sql_remote "$u" "select count(*) from v\$managed_standby where process like 'MRP%';")" || mrp=0
      [[ "$mrp" =~ ^[0-9]+$ ]] || mrp=0
      if (( mrp > 0 || SECONDS >= mrp_deadline )); then break; fi
      sleep "$VERIFY_INTERVAL"
    done
    if (( mrp > 0 )); then chk PASS "mrp-${u}" "managed recovery is running"
    else
      chk FAIL "mrp-${u}" "managed recovery is NOT running; on the primary: dgmgrl / \"edit database '${u}' set state='apply-on'\""
      continue
    fi
    deadline=$((SECONDS + VERIFY_TIMEOUT))
    applied=0
    while :; do
      applied="$(sql_remote "$u" "select nvl(max(sequence#),0) from v\$archived_log where applied='YES' and thread#=1 and resetlogs_change#=(select resetlogs_change# from v\$database);")" || applied=0
      applied="${applied:-0}"
      [[ "$applied" =~ ^[0-9]+$ ]] || applied=0
      if (( applied >= seq )); then break; fi
      if (( SECONDS >= deadline )); then break; fi
      sleep "$VERIFY_INTERVAL"
    done
    if (( applied >= seq )); then chk PASS "apply-${u}" "applied sequence ${applied} >= primary ${seq}"
    else
      chk FAIL "apply-${u}" "applied ${applied} < primary ${seq} after ${VERIFY_TIMEOUT}s"
      verify_diagnose "$u" "$destn"
    fi
  done

  print_summary
  (( CHK_FAIL == 0 ))
}
