#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl - Oracle Database deployment automation (19c / 26ai) for RHEL and Oracle Linux.
# Workflows: install | create | dataguard | standby.  On-premises or any cloud (OCI, AWS, Azure, GCP, ...).
set -Eeuo pipefail

if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4) )); then
  echo "dbctl requires bash 4.4 or newer" >&2
  exit 1
fi

DBCTL_HOME="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
export DBCTL_HOME

# shellcheck disable=SC1090
for _lib in common config cloud preflight os_prep software network database primary primary_check standby jobstate restore broker remote init; do
  source "${DBCTL_HOME}/lib/${_lib}.sh"
done
unset _lib

usage() {
  cat <<'EOT'
dbctl - Oracle Database deployment automation

Workflows (run on every server of the config over SSH; add --local for this server only):
  install      OS preparation + Oracle software on one or more servers
  create       install, then create a standalone database on each server
  dataguard    install + primary + standbys (RMAN duplicate) + broker + verification
  standby      add standbys to an EXISTING primary: read-only audit, then RMAN backup or active duplicate

Commands:
  init [--workflow W] [--cloud C] [-o FILE]   write a starter configuration
  workflows                                   list the workflows and their steps
  analyze [--fixup]                           pre-flight checks on this server (--fixup repairs the OS)
  deploy [--steps LIST]                       run steps on this server, then post-checks
  verify                                      Data Guard health check + log-switch test (primary)
  remote analyze|deploy                       the same, for every server in the config, over SSH
  config show|get KEY                         show the effective settings for this server
  version | help

Options:
  -c, --config FILE      configuration file (default: conf/dbctl.conf or $DBCTL_CONFIG)
      --workflow W       install | create | dataguard | standby (overrides WORKFLOW in the config)
      --role ROLE        primary | standby | standalone (auto-detected from hostname/IP)
      --index N          which server of that role, 1-based (default 1)
      --steps LIST       os_prep,software,database,dg_primary,primary_check,standby_db,broker,verify
      --set KEY=VALUE    override one setting for this run (repeatable; never for passwords)
      --pwfile FILE      primary's orapw file (standby_db, when not using the dataguard workflow over SSH)
      --skip-preflight   skip the blocking pre-flight check before deploy
      --allow-restart    let dbctl restart a database it did not create (ARCHIVELOG)
      --local            with install/create/dataguard: run on this server only
  -n, --dry-run          print every command and rendered change, execute nothing
  -v, --verbose          also show every command, SQL and dgmgrl text on screen (always kept in the log file)

Environment:
  DB_SYS_PASSWORD        SYS/SYSTEM password (database steps; never put it in the config)
  DBCTL_CONFIG           default config path
  LOG_DIR                where per-operation logs are written (default: ./logs)

Exit codes: 0 ok, 1 error, 2 pre-flight or verification failures
EOT
}

# Expand the legacy step name primary_db into database + dg_primary.
normalize_steps() {
  local s out=""
  for s in ${1//,/ }; do
    if [[ "$s" == "primary_db" ]]; then s="database,dg_primary"; fi
    out+="${out:+,}${s}"
  done
  echo "$out"
}

cmd_analyze() {
  local rc=0 hint=""
  log_init "analyze_${THIS_ROLE}"
  init_workdir
  mode_banner analyze "${THIS_HOST} / ${THIS_ROLE} / workflow ${WORKFLOW}"
  run_preflight || rc=2
  if (( FIXUP )); then
    log_section "fixup: this CHANGES the operating system of ${THIS_HOST}"
    log_info "It will, where needed: install OS packages, create the ${OS_USER} user and groups, mount configured volumes,"
    log_info "write ${SYSCTL_FILE} and the limits file, add host entries to ${HOSTS_FILE}, open port ${LISTENER_PORT}/tcp in firewalld."
    log_info "It does NOT unpack or install Oracle software and does NOT create a database."
    if (( rc != 0 )); then log_warn "pre-flight has failures; applying fixups for what can be fixed"; fi
    step_os_prep
    log_section "re-running pre-flight after fixups"
    rc=0
    run_preflight || rc=2
  fi
  if (( rc == 0 )); then hint="Next: ./dbctl.sh ${WORKFLOW} --dry-run   (preview), then ./dbctl.sh ${WORKFLOW}"
  elif (( FIXUP )); then hint="Some items could not be repaired automatically: fix the FAIL lines by hand, then run analyze again."
  else hint="Repair the OS items automatically with: ./dbctl.sh analyze --fixup   (FAIL items must be fixed by hand)"; fi
  mode_result analyze "$rc" "$hint"
  return "$rc"
}

node_postcheck() {
  CHK_PASS=0; CHK_WARN=0; CHK_FAIL=0
  log_section "post-checks on ${THIS_HOST}"
  if (( DRY_RUN )); then log_info "dry-run: post-checks skipped"; return 0; fi
  if [[ -x "${ORACLE_HOME}/bin/oracle" ]]; then chk PASS software "binaries present in ${ORACLE_HOME}"
  else chk FAIL software "no Oracle binaries in ${ORACLE_HOME}"; fi
  case ",${STEPS}," in
    *,database,*|*,standby_db,*)
      if listener_running; then chk PASS listener "${LISTENER_NAME} is running"; else chk FAIL listener "${LISTENER_NAME} is not running"; fi
      local st role
      st="$(sql_value 'select status from v$instance;')" || st=""
      role="$(sql_value 'select database_role from v$database;')" || role=""
      if [[ -n "$st" ]]; then chk PASS instance "${ORACLE_SID} status ${st}, role ${role}"; else chk FAIL instance "${ORACLE_SID} is not up"; fi ;;
  esac
  print_summary
  (( CHK_FAIL == 0 ))
}

cmd_deploy() {
  local s why rc=0
  if [[ -z "$STEPS" ]]; then STEPS="$(default_steps)"; fi
  STEPS="$(normalize_steps "$STEPS")"
  log_init "deploy_${THIS_ROLE}"
  init_workdir
  mode_banner deploy "${THIS_HOST} / ${THIS_ROLE} / workflow ${WORKFLOW} / steps ${STEPS}"
  log_info "server ${THIS_HOST}: workflow ${WORKFLOW}, role ${THIS_ROLE}, steps ${STEPS}, dry-run=${DRY_RUN}"
  if [[ -n "$HOST_OVERRIDE_FILE" ]]; then log_info "per-host overrides from ${HOST_OVERRIDE_FILE}"; fi
  if (( ${#SET_OVERRIDES[@]} )); then log_info "command-line overrides: ${SET_OVERRIDES[*]}"; fi

  for s in ${STEPS//,/ }; do
    if ! why="$(step_allowed "$s")"; then die "$why"; fi
  done

  if (( ! SKIP_PREFLIGHT )); then
    if ! run_preflight; then
      mode_result deploy 1 "Nothing was installed. Fix the FAIL lines (OS items: ./dbctl.sh analyze --fixup), or use --skip-preflight."
      die "pre-flight checks failed; fix the FAIL items (try: analyze --fixup) or use --skip-preflight"
    fi
  fi

  for s in ${STEPS//,/ }; do
    PWFILE_SRC="$PWFILE_SRC" "step_${s}" || rc=$?
    if (( rc != 0 )); then die "step '${s}' failed (rc=${rc}); see ${CUR_LOG}"; fi
  done

  case ",${STEPS}," in
    *,verify,*) ;;   # verify already reported its own results
    *) node_postcheck || die "post-checks failed; see ${CUR_LOG}" ;;
  esac
  log_info "deploy finished on ${THIS_HOST}"
  mode_result deploy 0 ""
}

cmd_verify() {
  log_init "verify"
  init_workdir
  mode_banner verify "${THIS_HOST} / ${THIS_ROLE} / workflow ${WORKFLOW}"
  step_verify || { mode_result verify 1 "See the FAIL lines above and the log file for the cause."; return 2; }
  mode_result verify 0 ""
}

main() {
  local cmd="${1:-help}"
  if (( $# > 0 )); then shift; fi
  CONFIG_FILE="${DBCTL_CONFIG:-${DBCTL_HOME}/conf/dbctl.conf}"
  ROLE=""; INDEX=""; STEPS=""; FIXUP=0; SKIP_PREFLIGHT=0; PWFILE_SRC=""; LOCAL=0
  WORKFLOW_CLI=""; SET_OVERRIDES=(); INIT_WORKFLOW=""; INIT_CLOUD=""; INIT_OUT=""; INIT_FORCE=0
  local -a pos=()
  while (( $# )); do
    case "$1" in
      -c|--config) CONFIG_FILE="${2:?missing value for $1}"; shift 2 ;;
      --workflow) WORKFLOW_CLI="${2:?missing value for --workflow}"; INIT_WORKFLOW="$WORKFLOW_CLI"; shift 2 ;;
      --role) ROLE="${2:?missing value for --role}"; shift 2 ;;
      --index) INDEX="${2:?missing value for --index}"; shift 2 ;;
      --steps) STEPS="${2:?missing value for --steps}"; shift 2 ;;
      --set) SET_OVERRIDES+=("${2:?missing value for --set}"); shift 2 ;;
      --pwfile) PWFILE_SRC="${2:?missing value for --pwfile}"; shift 2 ;;
      --cloud) INIT_CLOUD="${2:?missing value for --cloud}"; shift 2 ;;
      -o|--output) INIT_OUT="${2:?missing value for $1}"; shift 2 ;;
      --force) INIT_FORCE=1; shift ;;
      --fixup) FIXUP=1; shift ;;
      --skip-preflight) SKIP_PREFLIGHT=1; shift ;;
      --allow-restart) ALLOW_RESTART=1; shift ;;
      --local) LOCAL=1; shift ;;
      -v|--verbose) VERBOSE=1; shift ;;
      -n|--dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; return 0 ;;
      -*) die "unknown option: $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done

  case "$cmd" in
    help|-h|--help) usage; return 0 ;;
    version|--version) echo "dbctl ${DBCTL_VERSION}"; return 0 ;;
    workflows) cmd_workflows; return 0 ;;
    init) cmd_init; return 0 ;;
    analyze|deploy|verify|remote|config|install|create|dataguard|standby) ;;
    *) usage >&2; die "unknown command: ${cmd}" ;;
  esac

  # install / create / dataguard are shortcuts for "remote deploy" with that workflow
  case "$cmd" in install|create|dataguard|standby) WORKFLOW_CLI="$cmd" ;; esac

  # verify and the broker steps run on the primary of a Data Guard configuration
  VERIFY_DEFAULT_ROLE=0
  if [[ "$cmd" == "verify" && -z "$ROLE" ]]; then ROLE="primary"; VERIFY_DEFAULT_ROLE=1; fi
  case "$cmd" in
    analyze|deploy|verify|config) load_config "$CONFIG_FILE" 1 ;;
    install|create|dataguard|standby) if (( LOCAL )); then load_config "$CONFIG_FILE" 1; else load_config "$CONFIG_FILE" 0; fi ;;
    *) load_config "$CONFIG_FILE" 0 ;;
  esac

  case "$cmd" in
    analyze) cmd_analyze ;;
    deploy) cmd_deploy ;;
    verify) cmd_verify ;;
    config) cmd_config "${pos[@]+"${pos[@]}"}" ;;
    remote) remote_main "${pos[0]:-}" ;;
    install|create|dataguard|standby) if (( LOCAL )); then cmd_deploy; else remote_main deploy; fi ;;
  esac
}

main "$@"
