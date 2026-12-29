#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl: job state for the checkpointed standby restore (BACKUP_STRATEGY=restore).
#   * one job directory per standby: <REPORT_DIR>/jobs/<primary>_<standby>/
#   * one record file per state (status, start, end, exit code, duration, log, error) + one log per state
#   * a state runs in its own process, so a die/exit inside it marks THAT state FAILED and stops the job
#   * completed states are skipped on the next run (resume); nothing destructive is repeated
# shellcheck shell=bash

RESTORE_STATES=(
  BACKUP_DISCOVERY BACKUP_VALIDATION TARGET_ENVIRONMENT_CHECK ORACLE_ENVIRONMENT_PREPARATION
  PFILE_GENERATION AUXILIARY_INSTANCE_START CONTROLFILE_RESTORE CATALOG_VALIDATION
  DATAFILE_RESTORE DATABASE_RECOVERY STANDBY_CONFIGURATION REDO_TRANSPORT_VALIDATION
  MANAGED_RECOVERY_VALIDATION STANDBY_CREATION_COMPLETED
)

JOB_ID=""; JOB_DIR=""; JOB_FAILED_STATE=""

job_init() {
  JOB_ID="${PRIMARY_UNIQUE_NAME}_${THIS_UNIQUE}"
  JOB_DIR="${REPORT_DIR}/jobs/${JOB_ID}"
  if (( DRY_RUN )); then return 0; fi
  if [[ "${RESET_JOB:-0}" == "1" && -d "$JOB_DIR" ]]; then
    log_warn "RESET_JOB=1: clearing the job records in ${JOB_DIR} (Oracle files are not touched)"
    rm -rf "${JOB_DIR}/states"
  fi
  mkdir -p "${JOB_DIR}/states"
  chmod 750 "$JOB_DIR" 2>/dev/null || true
}

_job_rec() { printf '%s/states/%s.rec' "$JOB_DIR" "$1"; }

job_get() {
  local f
  f="$(_job_rec "$1")"
  [[ -r "$f" ]] || return 0
  sed -n "s/^${2}=//p" "$f" | tail -n1
}

# job_put NAME key=value ...   (merge into the record; newlines in values become spaces)
job_put() {
  local n="$1" f tmp kv k v
  shift
  (( DRY_RUN )) && return 0
  f="$(_job_rec "$n")"; tmp="${f}.tmp"
  : >>"$f"
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"; v="${v//$'\n'/ }"
    { grep -v "^${k}=" "$f" || true; } >"$tmp"
    printf '%s=%s\n' "$k" "$v" >>"$tmp"
    mv "$tmp" "$f"
  done
}

# values that later states need (DBID, chosen control file piece, ...): kept in the job, survive a resume
job_env_put() { job_put _env "$1=$2"; }
job_env_get() { job_get _env "$1"; }

job_state_status() { local s; s="$(job_get "$1" STATUS)"; echo "${s:-PENDING}"; }

_job_fmt_dur() {
  local s="${1:-0}"
  printf '%dm%02ds' $((s / 60)) $((s % 60))
}

job_report() {
  local i n st
  printf '  %-4s %-30s %-10s %-9s %-4s %s\n' "#" "STATE" "STATUS" "DURATION" "RC" "LOG"
  for i in "${!RESTORE_STATES[@]}"; do
    n="${RESTORE_STATES[i]}"
    st="$(job_state_status "$n")"
    printf '  %-4s %-30s %-10s %-9s %-4s %s\n' "$((i + 1))" "$n" "$st" "$(_job_fmt_dur "$(job_get "$n" DURATION)")" \
      "$(job_get "$n" RC)" "$(job_get "$n" LOG)"
  done
}

# Run one state. Returns 0 on success/skip; non-zero when the state failed (later states stay PENDING).
#   job_run NAME FUNCTION [hint]
job_run() {
  local name="$1" fn="$2" idx=0 i st log start end rc=0 pid err
  for i in "${!RESTORE_STATES[@]}"; do [[ "${RESTORE_STATES[i]}" == "$name" ]] && idx=$((i + 1)); done
  if (( DRY_RUN )); then
    log_section "state ${idx}/${#RESTORE_STATES[@]} ${name} (dry-run: nothing is executed or recorded)"
    JOB_STATE_LOG="${JOB_DIR}/dryrun.log"; export JOB_STATE_LOG
    "$fn" || true
    return 0
  fi
  st="$(job_state_status "$name")"
  if [[ "$st" == "COMPLETED" ]]; then
    log_info "state ${idx}/${#RESTORE_STATES[@]} ${name}: already COMPLETED earlier, skipped"
    return 0
  fi
  if [[ "$st" == "RUNNING" ]]; then
    pid="$(job_get "$name" PID)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      die "state ${name} is still RUNNING (process ${pid}) from another dbctl run; wait for it or stop it first"
    fi
    log_warn "state ${name} was interrupted earlier; checking the real instance state before repeating it"
  fi
  log="${JOB_DIR}/$(printf '%02d' "$idx")_${name}.log"
  start="$(date +%s)"
  job_put "$name" STATUS=RUNNING "START=$(date '+%Y-%m-%d %H:%M:%S')" "START_EPOCH=${start}" "LOG=${log}" END= RC= ERROR= DURATION=
  log_section "state ${idx}/${#RESTORE_STATES[@]} ${name}"
  JOB_STATE_LOG="$log"; export JOB_STATE_LOG
  ( "$fn" ) > >(tee -a "$log") 2>&1 &
  pid=$!
  job_put "$name" "PID=${pid}"
  wait "$pid" || rc=$?
  sleep 0.1   # let the state log catch up
  end="$(date +%s)"
  if (( rc == 0 )); then
    job_put "$name" STATUS=COMPLETED "END=$(date '+%Y-%m-%d %H:%M:%S')" RC=0 "DURATION=$((end - start))"
    log_info "state ${name}: COMPLETED in $(_job_fmt_dur $((end - start)))"
    return 0
  fi
  err="$(grep -E '^(ERROR|.*(RMAN|ORA)-[0-9]+)' "$log" "${CUR_LOG:-/dev/null}" 2>/dev/null | tail -n 1 | cut -c1-300 || true)"
  if (( rc > 128 )); then err="interrupted by signal $((rc - 128))"; fi
  job_put "$name" STATUS=FAILED "END=$(date '+%Y-%m-%d %H:%M:%S')" "RC=${rc}" "DURATION=$((end - start))" "ERROR=${err}"
  JOB_FAILED_STATE="$name"
  log_error "state ${name}: FAILED (exit code ${rc}) after $(_job_fmt_dur $((end - start)))"
  return "$rc"
}

# --------------------------------------------------------------------------
# Time limits and process monitoring
# --------------------------------------------------------------------------
_kill_tree() {
  local p="$1" c
  for c in $(pgrep -P "$p" 2>/dev/null || true); do _kill_tree "$c"; done
  kill -TERM "$p" 2>/dev/null || true
}

# rman_watched SCRIPTFILE LOGFILE : run RMAN as the Oracle user, keep the full output in LOGFILE and in the run log.
# Fails (rc 124) when the log does not grow for RMAN_STALL_MINUTES, or after RMAN_TIMEOUT_MINUTES in total.
rman_watched() {
  local script="$1" logf="$2" pid rc=0 size=0 cur last now begin stall total
  stall=$(( ${RMAN_STALL_MINUTES:-30} * 60 )); total=$(( ${RMAN_TIMEOUT_MINUTES:-0} * 60 ))
  if (( DRY_RUN )); then
    log_cmd "RUN(${OS_USER}): rman  (script below)"
    sed 's/^/    | /' "$script" | while IFS= read -r l; do log_info "$l"; done
    return 0
  fi
  : >"$logf"
  _oracle_exec rman <"$script" >"$logf" 2>&1 &
  pid=$!
  begin="$(date +%s)"; last="$begin"
  local nextcheck=$(( begin + ${RMAN_POLL_SECONDS:-5} ))
  while kill -0 "$pid" 2>/dev/null; do
    sleep 0.2
    now="$(date +%s)"
    if (( now < nextcheck )); then continue; fi
    nextcheck=$(( now + ${RMAN_POLL_SECONDS:-5} ))
    cur="$(stat -c %s "$logf" 2>/dev/null || echo 0)"
    if [[ "$cur" != "$size" ]]; then size="$cur"; last="$now"; fi
    if (( stall > 0 && now - last >= stall )); then
      log_error "RMAN produced no output for ${RMAN_STALL_MINUTES} minutes: stopping it (the restore can be resumed; completed files are not repeated)"
      _kill_tree "$pid"; rc=124; break
    fi
    if (( total > 0 && now - begin >= total )); then
      log_error "RMAN ran longer than RMAN_TIMEOUT_MINUTES=${RMAN_TIMEOUT_MINUTES}: stopping it"
      _kill_tree "$pid"; rc=124; break
    fi
  done
  if (( rc == 0 )); then wait "$pid" || rc=$?; else wait "$pid" 2>/dev/null || true; fi
  sed -E 's/(identified by )[^ ;]*/\1***/I' "$logf" >>"${CUR_LOG:-/dev/null}" 2>/dev/null || true
  if (( rc != 0 )); then grep -E 'RMAN-[0-9]+|ORA-[0-9]+' "$logf" | tail -n 8 >&2 || true; fi
  return "$rc"
}
