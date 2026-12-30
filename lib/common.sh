#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl common library: logging, command runners, config, templates, SQL helpers.
# shellcheck shell=bash disable=SC2034

shopt -u patsub_replacement 2>/dev/null || true

DBCTL_VERSION="2.7.0"
DBCTL_HOME="${DBCTL_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_DIR="${LOG_DIR:-${DBCTL_HOME}/logs}"
DRY_RUN="${DRY_RUN:-0}"
CUR_LOG=""
RUN_OK_RCS=""
WORK_DIR=""
FILE_CHANGED=0
CHK_PASS=0
CHK_WARN=0
CHK_FAIL=0

# DG_SYS_PASSWORD (the variable name used by earlier versions) is still accepted as an alias.
if [[ -z "${DB_SYS_PASSWORD:-}" && -n "${DG_SYS_PASSWORD:-}" ]]; then DB_SYS_PASSWORD="$DG_SYS_PASSWORD"; fi

# --------------------------------------------------------------------------
# Logging
#   Log file : every line, with timestamp and level (full detail, always).
#   Console  : short and readable. Commands, SQL and dgmgrl text are shown only for
#              --dry-run (as "would run ...") or with -v / --verbose.
# --------------------------------------------------------------------------
VERBOSE="${VERBOSE:-${DBCTL_VERBOSE:-0}}"
_ts() { date '+%Y-%m-%d %H:%M:%S'; }

# color only on a real terminal; NO_COLOR or TERM=dumb switch it off
_COLOR=0
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then _COLOR=1; fi
_use_color() { (( _COLOR )); }
_c() { # color text
  local code
  if ! _use_color; then printf '%s' "$2"; return 0; fi
  case "$1" in
    red) code='1;31' ;; green) code='32' ;; yellow) code='33' ;; blue) code='1;34' ;;
    cyan) code='1;36' ;; bold) code='1' ;; dim) code='2' ;; *) code='0' ;;
  esac
  printf '\033[%sm%s\033[0m' "$code" "$2"
}

_mask() {
  local s="$1"
  if [[ -n "${DB_SYS_PASSWORD:-}" ]]; then s="${s//"${DB_SYS_PASSWORD}"/********}"; fi
  printf '%s' "$s"
}

_log_file() {
  if [[ -n "$CUR_LOG" ]]; then printf '%s\n' "$1" >>"$CUR_LOG"; fi
}

# _emit LEVEL MESSAGE...   LEVEL: INFO WARN ERROR SECTION CMD
_emit() {
  local level="$1"
  shift
  local msg flevel="$level" out=""
  msg="$(_mask "$*")"
  case "$level" in
    SECTION) _log_file "$(_ts) [INFO] === ${msg} ==="; _use_color && out="$(_c bold "=== ${msg} ===")" || out="=== ${msg} ==="
             printf '\n%s\n' "$out"; return 0 ;;
    CMD)     _log_file "$(_ts) [INFO] ${msg}"
             if (( DRY_RUN )); then
               msg="${msg/#RUN(/would run (}"; msg="${msg/#RUN:/would run:}"
               case "$msg" in "would run"*) ;; *) msg="would run ${msg}" ;; esac
               printf '  %s\n' "$(_c dim "$msg")"
             elif (( VERBOSE )); then
               printf '  %s\n' "$(_c dim "> ${msg}")"
             fi
             return 0 ;;
  esac
  _log_file "$(_ts) [${flevel}] ${msg}"
  case "$level" in
    ERROR) printf '%s\n' "$(_c red "ERROR  ${msg}")" >&2 ;;
    WARN)  printf '  %s\n' "$(_c yellow "WARN  ${msg}")" ;;
    *)
      case "$msg" in
        "PASS  "*) printf '  %s%s\n' "$(_c green "PASS")" "${msg:4}" ;;
        "WARN  "*) printf '  %s%s\n' "$(_c yellow "WARN")" "${msg:4}" ;;
        "FAIL  "*) printf '  %s%s\n' "$(_c red "FAIL")" "${msg:4}" ;;
        *) printf '  %s\n' "$msg" ;;
      esac ;;
  esac
}

log_info() { _emit INFO "$@"; }

# For functions whose stdout is captured by the caller: log to stderr + file.
log_info_err() { _emit INFO "$@" >&2; }
log_warn() { _emit WARN "$@"; }
log_error() { _emit ERROR "$@"; }
log_section() { _emit SECTION "$@"; }
# A command / SQL / dgmgrl line: always in the log file, on the console only for dry-run or -v.
log_cmd() { _emit CMD "$@"; }
log_cmd_err() { _emit CMD "$@" >&2; }

die() {
  log_error "$@"
  exit 1
}

# --------------------------------------------------------------------------
# Run mode banner and closing line: tell analyze, fixup, dry-run and live runs apart.
#   MODE  = ANALYZE | ANALYZE + FIXUP | DRY-RUN | DEPLOY | VERIFY
# --------------------------------------------------------------------------
run_mode() { # kind: analyze | deploy | verify
  if (( DRY_RUN )); then echo "DRY-RUN"
  elif [[ "$1" == "analyze" ]]; then if (( FIXUP )); then echo "ANALYZE + FIXUP"; else echo "ANALYZE"; fi
  elif [[ "$1" == "verify" ]]; then echo "VERIFY"
  else echo "DEPLOY"; fi
}

run_mode_text() { # mode
  case "$1" in
    "DRY-RUN") echo "nothing is executed or changed; shows what WOULD happen" ;;
    "ANALYZE") echo "read-only checks; nothing is changed" ;;
    "ANALYZE + FIXUP") echo "checks, then repairs operating-system items on the server(s)" ;;
    "VERIFY") echo "Data Guard health check; read-only apart from one log switch" ;;
    *) echo "LIVE run: changes WILL be made" ;;
  esac
}

mode_banner() { # kind where
  local mode text color line
  mode="$(run_mode "$1")"
  text="$(run_mode_text "$mode")"
  case "$mode" in
    "DRY-RUN") color=blue ;; "ANALYZE") color=cyan ;; "ANALYZE + FIXUP") color=yellow ;; VERIFY) color=cyan ;; *) color=red ;;
  esac
  line="------------------------------------------------------------------------"
  _log_file "$(_ts) [INFO] MODE ${mode}: ${text} | ${2}"
  if [[ "${DBCTL_REMOTE:-0}" == "1" ]]; then   # started by the control machine: one short line
    printf '  %s\n' "-- ${mode} on ${2}"
    return 0
  fi
  printf '\n%s\n %s  %s\n %s  %s\n%s\n' "$(_c dim "$line")" "$(_c "$color" "MODE ")" "$(_c "$color" "${mode}")  ($text)" \
    "$(_c bold "WHERE")" "$2" "$(_c dim "$line")"
}

# mode_result KIND RC NEXT-HINT : one closing line
mode_result() {
  local mode text
  if [[ "${DBCTL_REMOTE:-0}" == "1" ]]; then return 0; fi   # the control machine prints the summary
  mode="$(run_mode "$1")"
  if (( $2 == 0 )); then text="${mode} finished OK"; else text="${mode} finished with problems"; fi
  case "$mode" in
    "DRY-RUN") text="${text}: NOTHING was changed. Repeat the command without --dry-run to apply it." ;;
    "ANALYZE") text="${text}: nothing was changed (on remote servers only the dbctl toolkit was copied)." ;;
  esac
  _log_file "$(_ts) [INFO] RESULT ${text}"
  if (( $2 == 0 )); then printf '\n%s\n' "$(_c green "RESULT  ${text}")"; else printf '\n%s\n' "$(_c red "RESULT  ${text}")"; fi
  if [[ -n "${3:-}" ]]; then printf '%s\n' "  ${3}"; _log_file "$(_ts) [INFO] ${3}"; fi
}

# Start a per-operation log file.
log_init() {
  local name="$1" host
  host="$(uname -n | cut -d. -f1)"
  mkdir -p "$LOG_DIR" || { echo "cannot create log dir $LOG_DIR" >&2; exit 1; }
  CUR_LOG="${LOG_DIR}/$(date +%Y%m%d_%H%M%S)_${host}_${name}.log"
  : >"$CUR_LOG"
  chmod 600 "$CUR_LOG"
  log_info "log file: ${CUR_LOG}"
}

init_workdir() {
  if [[ -z "$WORK_DIR" ]]; then
    WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dbctl.XXXXXX")"
    chmod 700 "$WORK_DIR"
    trap cleanup_workdir EXIT
  fi
}

cleanup_workdir() {
  if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}

# URLs can carry secrets (pre-signed query strings, user:password@): show only scheme, host and path.
redact_url() {
  # Show only scheme, host and file name. Pre-authenticated URLs (OCI PAR, S3 / Azure / GCS
  # signed URLs) can carry a secret in the user info, the path or the query string.
  local u="$1" scheme host file
  u="${u%%[?#]*}"
  scheme="${u%%://*}"
  u="${u#*://}"
  u="${u#*@}"
  host="${u%%/*}"
  file="${u##*/}"
  if [[ "$u" == */* && -n "$file" ]]; then printf '%s://%s/.../%s\n' "$scheme" "$host" "$file"
  else printf '%s://%s\n' "$scheme" "$host"; fi
}

# --------------------------------------------------------------------------
# Command runners
# --------------------------------------------------------------------------
_is_ok_rc() { [[ " ${RUN_OK_RCS} " == *" $1 "* ]]; }

_fail_report() {
  local rc="$1"
  shift
  # RUN_QUIET_FAIL=1: the caller handles the failure itself (for example "try this package, else go on"),
  # so it is written to the log only, not shown as an ERROR on the screen.
  if [[ "${RUN_QUIET_FAIL:-0}" == "1" ]]; then
    log_cmd "command failed (rc=${rc}), handled by the caller: $*"
    return 0
  fi
  log_error "command failed (rc=${rc}): $*"
  if [[ -n "$CUR_LOG" && -f "$CUR_LOG" ]]; then
    tail -n 15 "$CUR_LOG" >&2 || true
  fi
}

# A command that fails STOPS the run. Steps are called as "step_x || rc=$?", which switches "set -e" off inside
# the whole step, so a failure in the middle of a step would otherwise be ignored (a failed installer would be
# treated as installed). A caller that really wants to carry on says so: RUN_TOLERATE=1 as_root ...  (or
# RUN_QUIET_FAIL=1 when the failure is expected and should not be shown as an error).
_run_result() {
  local rc="$1"
  shift
  if (( rc == 0 )) || _is_ok_rc "$rc"; then return 0; fi
  _fail_report "$rc" "$@"
  if [[ "${RUN_TOLERATE:-0}" == "1" || "${RUN_QUIET_FAIL:-0}" == "1" ]]; then return "$rc"; fi
  die "stopped: a command failed (rc=${rc}), see above and ${CUR_LOG:-the log}. Fix the cause and run the same command again: every step is safe to repeat"
}

run() {
  log_cmd "RUN: $*"
  if (( DRY_RUN )); then return 0; fi
  local rc=0
  "$@" >>"${CUR_LOG:-/dev/null}" 2>&1 || rc=$?
  _run_result "$rc" "$@"
}

_can_root() {
  (( EUID == 0 )) || [[ "${DBCTL_ASSUME_ROOT:-0}" == "1" ]]
}

as_root() {
  if (( DRY_RUN )); then
    log_cmd "RUN(root): $*"
    return 0
  fi
  if _can_root; then
    run "$@"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    run sudo -n "$@"
  else
    die "root privileges required for: $*"
  fi
}

# Execute a command as the Oracle OS user with a clean Oracle environment.
# Raw: honours stdin/stdout of the caller.
_oracle_exec() {
  local -a e=(
    "ORACLE_HOME=${ORACLE_HOME}" "ORACLE_BASE=${ORACLE_BASE}" "ORACLE_SID=${ORACLE_SID}"
    "PATH=${DBCTL_EXTRA_PATH:+${DBCTL_EXTRA_PATH}:}${ORACLE_HOME}/bin:${ORACLE_HOME}/OPatch:/usr/sbin:/usr/bin:/bin"
    "LD_LIBRARY_PATH=${ORACLE_HOME}/lib" "TNS_ADMIN=${TNS_ADMIN_DIR}"
    "NLS_LANG=AMERICAN_AMERICA.AL32UTF8"
  )
  if [[ -n "${CV_ASSUME_DISTID:-}" ]]; then
    e+=("CV_ASSUME_DISTID=${CV_ASSUME_DISTID}")
  fi
  if [[ "$(id -un)" == "$OS_USER" ]]; then
    env "${e[@]}" "$@"
  elif _can_root; then
    runuser -u "$OS_USER" -- env "${e[@]}" "$@"
  else
    log_error "must run as root or ${OS_USER} to execute: $1"
    return 1
  fi
}

as_oracle() {
  log_cmd "RUN(${OS_USER}): $*"
  if (( DRY_RUN )); then return 0; fi
  local rc=0
  _oracle_exec "$@" >>"${CUR_LOG:-/dev/null}" 2>&1 || rc=$?
  _run_result "$rc" "$@"
}

# Same as as_oracle but the command's stdout is returned to the caller.
oracle_capture() {
  if (( DRY_RUN )); then return 0; fi
  _oracle_exec "$@" 2>>"${CUR_LOG:-/dev/null}"
}

# --------------------------------------------------------------------------
# SQL / broker helpers (credentials only ever travel over stdin)
# --------------------------------------------------------------------------
sql_exec() {
  local sql="$1"
  log_cmd "SQL: $(printf '%s' "$sql" | tr '\n' ' ' | cut -c1-170)"
  if (( DRY_RUN )); then return 0; fi
  local -a tmo=()
  if [[ "${SQL_TIMEOUT:-0}" =~ ^[1-9][0-9]*$ ]]; then tmo=(timeout "$SQL_TIMEOUT"); fi
  printf 'set echo off feedback on heading on pagesize 200 linesize 250 trimspool on\nwhenever sqlerror exit failure\n%s\nexit\n' "$sql" \
    | as_oracle "${tmo[@]+"${tmo[@]}"}" sqlplus -s / as sysdba
}

# First non-empty line of a single-value query. Returns 1 if sqlplus fails
# (e.g. instance down). Empty output in dry-run.
sql_value() {
  local sql="$1" out
  local -a tmo=()
  if (( DRY_RUN )); then return 0; fi
  if [[ "${SQL_TIMEOUT:-0}" =~ ^[1-9][0-9]*$ ]]; then tmo=(timeout "$SQL_TIMEOUT"); fi
  out="$(printf 'set heading off feedback off pagesize 0 linesize 1000 trimspool on verify off echo off\nwhenever sqlerror exit failure\n%s\nexit\n' "$sql" \
    | oracle_capture "${tmo[@]+"${tmo[@]}"}" sqlplus -s / as sysdba)" || return 1
  printf '%s\n' "$out" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' | head -n1 || true
}

# Run a query against another database over Oracle Net as SYS.
sql_remote() {
  local alias="$1" sql="$2"
  log_cmd_err "SQL@${alias}: $(printf '%s' "$sql" | tr '\n' ' ' | cut -c1-170)"
  if (( DRY_RUN )); then return 0; fi
  printf 'set heading off feedback off pagesize 0 linesize 1000 trimspool on verify off echo off\nwhenever sqlerror exit failure\nconnect sys/"%s"@%s as sysdba\n%s\nexit\n' \
    "$DB_SYS_PASSWORD" "$alias" "$sql" \
    | oracle_capture sqlplus -s /nolog \
    | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' | head -n1 || true
}

dgmgrl_run() {
  local cmds="$1"
  log_cmd_err "DGMGRL: $(printf '%s' "$cmds" | tr '\n' ' ' | cut -c1-170)"
  if (( DRY_RUN )); then return 0; fi
  printf 'connect sys/"%s"@%s\n%s\nexit\n' "$DB_SYS_PASSWORD" "$PRIMARY_UNIQUE_NAME" "$cmds" \
    | oracle_capture dgmgrl -silent
}

require_password() {
  if [[ -z "${DB_SYS_PASSWORD:-}" ]]; then
    if (( DRY_RUN )); then
      DB_SYS_PASSWORD="DryRun_Placeholder1"
      log_warn "DB_SYS_PASSWORD not set (dry-run: using placeholder)"
      return 0
    fi
    die "DB_SYS_PASSWORD is not set. Export it (never put it in the config file)."
  fi
  if [[ "$DB_SYS_PASSWORD" == *\"* || "$DB_SYS_PASSWORD" == *$'\n'* ]]; then
    die "DB_SYS_PASSWORD must not contain a double quote or newline."
  fi
  if (( ${#DB_SYS_PASSWORD} < 8 )); then
    log_warn "DB_SYS_PASSWORD is shorter than 8 characters."
  fi
}

# --------------------------------------------------------------------------
# Check results (used by preflight / verify)
# --------------------------------------------------------------------------
chk() {
  local level="$1" name="$2" detail="$3"
  case "$level" in
    PASS) CHK_PASS=$((CHK_PASS + 1)) ;;
    WARN) CHK_WARN=$((CHK_WARN + 1)) ;;
    FAIL) CHK_FAIL=$((CHK_FAIL + 1)) ;;
  esac
  _emit INFO "$(printf '%-4s  %-22s %s' "$level" "$name" "$detail")"
}

print_summary() {
  log_info "summary: ${CHK_PASS} passed, ${CHK_WARN} warnings, ${CHK_FAIL} failed"
}

# --------------------------------------------------------------------------
# Templates and file installation
# --------------------------------------------------------------------------
render_template() {
  local tpl="$1" out="$2" content name val
  [[ -r "$tpl" ]] || die "template missing: $tpl"
  content="$(<"$tpl")"
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    name="${name//@@/}"
    if [[ -z "${!name+x}" ]]; then
      die "template $(basename "$tpl"): variable ${name} is not set"
    fi
    val="${!name}"
    content="${content//"@@${name}@@"/${val}}"
  done < <(grep -o '@@[A-Za-z_][A-Za-z0-9_]*@@' <<<"$content" | sort -u)
  printf '%s\n' "$content" >"$out"
}

# install_file TEMPLATE DEST MODE OWNER GROUP ; sets FILE_CHANGED=0|1
install_file() {
  local tpl="$1" dest="$2" mode="$3" owner="$4" group="$5" tmp
  init_workdir
  tmp="${WORK_DIR}/$(basename "$dest").rendered"
  render_template "$tpl" "$tmp"
  if [[ -f "$dest" ]] && cmp -s "$tmp" "$dest"; then
    FILE_CHANGED=0
    log_info "unchanged: ${dest}"
    return 0
  fi
  FILE_CHANGED=1
  log_info "installing ${dest} (mode ${mode}, ${owner}:${group})"
  as_root install -D -m "$mode" -o "$owner" -g "$group" "$tmp" "$dest"
}

declare -gA PLANNED_DIRS=()
ensure_dir() {
  local path="$1" mode="$2" owner="$3" group="$4"
  if (( DRY_RUN )); then PLANNED_DIRS["$path"]=1; fi
  as_root install -d -m "$mode" -o "$owner" -g "$group" "$path"
}

db_exists() {
  [[ -f "${ORACLE_HOME}/dbs/spfile${ORACLE_SID}.ora" ]] \
    || grep -q "^${ORACLE_SID}:" "$ORATAB" 2>/dev/null
}

listener_running() {
  if (( DRY_RUN )); then return 1; fi
  oracle_capture lsnrctl status "$LISTENER_NAME" >/dev/null 2>&1
}
