#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl remote: run a workflow on every server of the config over SSH, from one control host.
# Works for all workflows (install, create, dataguard) and for any mix of on-premises and cloud
# servers: each server can have its own SSH address and user, and a jump host can be used.
# shellcheck shell=bash

_ssh_opts() {
  local -a extra=()
  SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -p "$SSH_PORT")
  if [[ -n "$SSH_KEY" ]]; then SSH_OPTS+=(-i "$SSH_KEY"); fi
  if [[ -n "$SSH_JUMP" ]]; then SSH_OPTS+=(-J "$SSH_JUMP"); fi
  if [[ -n "$SSH_EXTRA_OPTS" ]]; then
    read -ra extra <<<"$SSH_EXTRA_OPTS"
    SSH_OPTS+=("${extra[@]}")
  fi
}

# Per-server SSH login user and address (see TARGET_SSH_USERS / TARGET_SSH_ADDRS and the
# PRIMARY_/STANDBY_ equivalents). Address order: explicit SSH address, then IP if SSH_USE_IP=1,
# then the host name.
node_user() { echo "${NODE_SSH_USERS[$1]:-$SSH_USER}"; }
node_addr() {
  local i="$1"
  if [[ -n "${NODE_SSH[i]:-}" ]]; then echo "${NODE_SSH[i]}"
  elif [[ "$SSH_USE_IP" == "1" && -n "${NODE_IPS[i]:-}" ]]; then echo "${NODE_IPS[i]}"
  else echo "${NODE_HOSTS[i]}"; fi
}
_sudo_prefix() { if [[ "$(node_user "$1")" == "root" ]]; then echo ""; else echo "sudo -n "; fi; }
_ssh() {
  local i="$1"
  shift
  ssh "${SSH_OPTS[@]}" "$(node_user "$i")@$(node_addr "$i")" "$@"
}
_label() { echo "${NODE_HOSTS[$1]%%.*}"; }

# 1-based position of server I among the servers with the same role
_node_index() {
  local i="$1" j n=0
  for j in "${!NODE_ROLES[@]}"; do
    if [[ "${NODE_ROLES[j]}" == "${NODE_ROLES[i]}" ]]; then
      n=$((n + 1))
      if (( j == i )); then echo "$n"; return 0; fi
    fi
  done
}

# RARGS: "--role R --index N" for server I.  FWD: options every remote run must carry.
_role_args() { RARGS=(--role "${NODE_ROLES[$1]}" --index "$(_node_index "$1")"); }
_fwd_flags() {
  local kv
  FWD=(--workflow "$WORKFLOW")
  for kv in "${SET_OVERRIDES[@]+"${SET_OVERRIDES[@]}"}"; do FWD+=(--set "$kv"); done
  if (( ALLOW_RESTART )); then FWD+=(--allow-restart); fi
  if (( SKIP_PREFLIGHT )); then FWD+=(--skip-preflight); fi
  if (( VERBOSE )); then FWD+=(--verbose); fi
}

# remote_push I : copy the toolkit, the config and this server's override file
remote_push() {
  local i="$1" short hf
  short="$(_label "$i")"
  hf="${HOST_CONF_DIR:-${DBCTL_HOME}/conf/hosts.d}/${short}.conf"
  log_info "push toolkit to $(node_user "$i")@$(node_addr "$i"):${REMOTE_DIR}"
  if (( DRY_RUN )); then return 0; fi
  tar -C "$DBCTL_HOME" --exclude=./logs --exclude=./tests --exclude=./dist \
      --exclude=./conf/dbctl.conf --exclude='./conf/hosts.d/*.conf' -cf - . \
    | _ssh "$i" "mkdir -p '${REMOTE_DIR}/conf/hosts.d' && tar -C '${REMOTE_DIR}' -xf -"
  _ssh "$i" "umask 077 && cat > '${REMOTE_DIR}/conf/dbctl.conf'" <"$CONFIG_FILE"
  if [[ -r "$hf" ]]; then
    log_info "push per-server overrides for ${short}"
    _ssh "$i" "umask 077 && cat > '${REMOTE_DIR}/conf/hosts.d/${short}.conf'" <"$hf"
  fi
}

# remote_push_media I : upload the gold-image zip from the control host when MEDIA_PUSH_FROM is set
remote_push_media() {
  local i="$1" src zip="${MEDIA_DIR}/${DB_ZIP}" pre
  if [[ -z "$MEDIA_PUSH_FROM" ]]; then return 0; fi
  src="${MEDIA_PUSH_FROM//\{zip\}/${DB_ZIP}}"
  if (( DRY_RUN )); then log_info "upload ${src} to $(_label "$i"):${zip} (skipped if it is already there)"; return 0; fi
  [[ -r "$src" ]] || die "MEDIA_PUSH_FROM file not readable on the control host: ${src}"
  pre="$(_sudo_prefix "$i")"
  if _ssh "$i" "${pre}test -s '${zip}'"; then
    log_info "$(_label "$i"): ${zip} already present, not uploading"
    return 0
  fi
  log_info "$(_label "$i"): uploading ${DB_ZIP} (this can take a while)"
  _ssh "$i" "${pre}sh -c 'install -d -m 755 \"${MEDIA_DIR}\" && cat > \"${zip}.part\" && chmod 644 \"${zip}.part\" && mv \"${zip}.part\" \"${zip}\"'" <"$src"
}

# remote_run I ARGS... : run dbctl on server I; the password travels on stdin only
remote_run() {
  local i="$1"
  shift
  local inner='IFS= read -r DB_SYS_PASSWORD; export DB_SYS_PASSWORD DBCTL_REMOTE=1; exec "$0" "$@"'
  local cmd quoted
  quoted="$(printf '%q ' "$@")"
  quoted="${quoted//\\,/,}"   # commas need no escaping; keeps --steps lists readable
  cmd="$(_sudo_prefix "$i")bash -c '${inner}' ${REMOTE_DIR}/dbctl.sh ${quoted}-c ${REMOTE_DIR}/conf/dbctl.conf"
  if (( DRY_RUN )); then
    log_info "ssh ${SSH_OPTS[*]} $(node_user "$i")@$(node_addr "$i") ${cmd}"
    return 0
  fi
  printf '%s\n' "${DB_SYS_PASSWORD:-}" | _ssh "$i" "$cmd"
}

# remote_fetch_pwfile : copy the primary's password file to the control host
remote_fetch_pwfile() {
  local dest="${WORK_DIR}/orapw${ORACLE_SID}"
  log_info "fetch password file from ${PRIMARY_HOST}"
  if (( DRY_RUN )); then return 0; fi
  _ssh 0 "$(_sudo_prefix 0)cat '${ORACLE_HOME}/dbs/orapw${ORACLE_SID}'" >"$dest"
  chmod 600 "$dest"
}

remote_stage_pwfile() {
  local i="$1" src="${WORK_DIR}/orapw${ORACLE_SID}"
  log_info "stage password file on $(_label "$i"):${REMOTE_DIR}/stage"
  if (( DRY_RUN )); then return 0; fi
  _ssh "$i" "umask 077 && mkdir -p '${REMOTE_DIR}/stage' && cat > '${REMOTE_DIR}/stage/orapw${ORACLE_SID}'" <"$src"
}

# _remote_parallel LABEL FUNCTION INDEX... : call FUNCTION INDEX for every server; in parallel
# unless REMOTE_PARALLEL=0 or this is a dry run (which keeps the output in order).
_remote_parallel() {
  local label="$1" fn="$2" i pid fail=0
  shift 2
  local -a pids=()
  for i in "$@"; do
    if (( DRY_RUN || ! REMOTE_PARALLEL )); then
      "$fn" "$i" || fail=1
    else
      ( "$fn" "$i" 2>&1 | sed "s/^/[$(_label "$i")] /" ) &
      pids+=("$!")
    fi
  done
  for pid in "${pids[@]+"${pids[@]}"}"; do wait "$pid" || fail=1; done
  if (( fail )); then die "phase '${label}' failed on at least one server"; fi
}

remote_main() {
  local sub="${1:-}"
  case "$sub" in
    analyze|deploy) ;;
    *) die "usage: dbctl remote <analyze|deploy>" ;;
  esac
  _ssh_opts
  _fwd_flags
  log_init "remote_${sub}"
  init_workdir
  if [[ "$sub" == "analyze" ]]; then mode_banner analyze "control machine / ${#NODE_HOSTS[@]} server(s): ${NODE_HOSTS[*]} / workflow ${WORKFLOW}"
  else mode_banner deploy "control machine / ${#NODE_HOSTS[@]} server(s): ${NODE_HOSTS[*]} / workflow ${WORKFLOW}"; fi
  log_info "workflow ${WORKFLOW}: ${#NODE_HOSTS[@]} server(s): ${NODE_HOSTS[*]}"
  if [[ "$sub" == "analyze" ]]; then
    log_info "analyze copies the dbctl toolkit and config into ${REMOTE_DIR} on each server so it can run there; it installs no Oracle software and creates no database"
    if (( FIXUP )); then log_warn "--fixup also changes the operating system of each server (packages, oracle user, sysctl, hosts, firewall)"; fi
  fi
  local rc=0 hint=""
  if [[ "$sub" == "analyze" ]]; then
    remote_analyze_all || rc=$?
    if (( rc == 0 )); then hint="Next: ./dbctl.sh ${WORKFLOW} --dry-run   (preview), then ./dbctl.sh ${WORKFLOW}"
    else hint="Fix the FAIL lines above (OS items: ./dbctl.sh remote analyze --fixup), then run analyze again."; fi
  elif [[ "$WORKFLOW" == "dataguard" ]]; then
    remote_deploy_dataguard
  elif [[ "$WORKFLOW" == "standby" ]]; then
    remote_deploy_standby
  else
    remote_deploy_servers
  fi
  mode_result "$([[ "$sub" == analyze ]] && echo analyze || echo deploy)" "$rc" "$hint"
  return "$rc"
}

remote_analyze_all() {
  local i fx=() bad=0
  if (( FIXUP )); then fx=(--fixup); fi
  for i in "${!NODE_HOSTS[@]}"; do remote_push "$i"; done
  for i in "${!NODE_HOSTS[@]}"; do
    _role_args "$i"
    remote_run "$i" analyze "${RARGS[@]}" "${FWD[@]}" "${fx[@]+"${fx[@]}"}" \
      || { log_warn "analyze reported failures on ${NODE_HOSTS[i]}"; bad=2; }
  done
  return "$bad"
}

# install and create: every server is independent, so they all run at once.
_deploy_one_server() {
  local i="$1"
  local -a st=()
  _role_args "$i"
  if [[ -n "$STEPS" ]]; then st=(--steps "$STEPS"); fi
  remote_run "$i" deploy "${RARGS[@]}" "${FWD[@]}" "${st[@]+"${st[@]}"}"
}

remote_deploy_servers() {
  local i
  local -a all=("${!NODE_HOSTS[@]}")
  if [[ "$WORKFLOW" == "create" ]]; then require_password; fi
  log_section "phase 0: push toolkit${MEDIA_PUSH_FROM:+ and installation media}"
  for i in "${all[@]}"; do remote_push "$i"; remote_push_media "$i"; done
  log_section "phase 1: ${WORKFLOW} on all servers"
  _remote_parallel "$WORKFLOW" _deploy_one_server "${all[@]}"
  log_info "remote ${WORKFLOW} finished on ${#all[@]} server(s)"
}

# dataguard: OS + software everywhere at once, then the primary, then each standby, then the broker.
_deploy_base() {
  local i="$1"
  _role_args "$i"
  remote_run "$i" deploy "${RARGS[@]}" "${FWD[@]}" --steps os_prep,software
}

remote_deploy_dataguard() {
  local i
  local -a all=("${!NODE_HOSTS[@]}")
  require_password
  log_section "phase 0: push toolkit${MEDIA_PUSH_FROM:+ and installation media}"
  for i in "${all[@]}"; do remote_push "$i"; remote_push_media "$i"; done

  log_section "phase 1: pre-flight, OS preparation and software (all servers)"
  _remote_parallel "os_prep+software" _deploy_base "${all[@]}"

  log_section "phase 2: primary database"
  remote_run 0 deploy --role primary --index 1 "${FWD[@]}" --steps database,dg_primary --skip-preflight

  log_section "phase 3: standby databases"
  remote_fetch_pwfile
  for i in "${all[@]}"; do
    if [[ "${NODE_ROLES[i]}" != "standby" ]]; then continue; fi
    _role_args "$i"
    remote_stage_pwfile "$i"
    remote_run "$i" deploy "${RARGS[@]}" "${FWD[@]}" --steps standby_db --skip-preflight \
      --pwfile "${REMOTE_DIR}/stage/orapw${ORACLE_SID}"
  done

  log_section "phase 4: broker configuration and verification"
  remote_run 0 deploy --role primary --index 1 "${FWD[@]}" --steps broker,verify --skip-preflight
  log_info "remote dataguard deployment finished"
}

# standby workflow: the primary already exists and is never logged into over SSH. Only the standby
# servers are managed. Standbys are built one at a time so a production primary is never read by
# several duplicates at once.
_build_one_standby() {
  local i="$1"
  _role_args "$i"
  remote_run "$i" deploy "${RARGS[@]}" "${FWD[@]}" --steps standby_db --skip-preflight \
    --pwfile "${REMOTE_DIR}/stage/orapw${ORACLE_SID}"
}

remote_deploy_standby() {
  local i
  local -a all=("${!NODE_HOSTS[@]}")
  require_password
  if [[ -z "${PWFILE_SRC:-}" ]] && (( ! DRY_RUN )); then
    die "standby workflow: pass the primary's password file with --pwfile <file> (dbctl does not log in to the production primary)"
  fi
  log_section "phase 0: push toolkit${MEDIA_PUSH_FROM:+ and installation media}"
  for i in "${all[@]}"; do remote_push "$i"; remote_push_media "$i"; done

  log_section "phase 1: pre-flight, OS preparation and software (standbys, in parallel)"
  _remote_parallel "os_prep+software" _deploy_base "${all[@]}"

  log_section "phase 2: audit the primary (the DBA applies any required changes, then confirms)"
  local rc ans
  for i in "${all[@]}"; do
    _role_args "$i"
    log_info "standby $(_label "$i")"
    if (( DRY_RUN )); then log_info "stage password file ${PWFILE_SRC:-<--pwfile>} on $(_label "$i")"
    else
      _ssh "$i" "umask 077 && mkdir -p '${REMOTE_DIR}/stage' && cat > '${REMOTE_DIR}/stage/orapw${ORACLE_SID}'" <"$PWFILE_SRC"
    fi
    # the audit runs on the standby over SSH (no terminal there): the pause for the DBA happens here, on the control machine
    while true; do
      rc=0
      remote_run "$i" deploy "${RARGS[@]}" "${FWD[@]}" --steps primary_check --skip-preflight --set WAIT_FOR_DBA=2 || rc=$?
      (( rc == 0 )) && break
      if [[ "$WAIT_FOR_DBA" != "1" || ! -t 0 ]]; then
        die "the primary is not ready (see the parameter-change file listed above). Apply it, then run the same command again"
      fi
      printf '\n  Ask the primary DBA to apply the changes listed above.\n  Type Done when they are applied (dbctl audits again), or Quit to stop: ' >&2
      read -r ans || die "no answer; stopped"
      case "${ans,,}" in done|yes|y|ok) ;; *) die "stopped by the operator; no standby was built" ;; esac
    done
  done

  if [[ "$STANDBY_PARALLEL" == "1" ]]; then
    log_section "phase 3: build the standbys at the same time (each reads the primary: use RMAN_RATE to limit the load)"
    _remote_parallel "standby_db" _build_one_standby "${all[@]}"
  else
    log_section "phase 3: build each standby, one at a time"
    for i in "${all[@]}"; do _build_one_standby "$i"; done
  fi

  log_section "phase 4: broker and verification (from the first standby)"
  if [[ "$USE_BROKER" == "1" && ( "$CONFIRM_PRIMARY_CHANGES" != "1" || -z "$CHANGE_TICKET" ) ]]; then
    log_warn "the broker would change the production primary's configuration: not done without CONFIRM_PRIMARY_CHANGES=1 and CHANGE_TICKET"
    _role_args 0
    remote_run 0 deploy "${RARGS[@]}" "${FWD[@]}" --steps broker --skip-preflight
    log_info "run 'dbctl verify' after the DBA has added the standbys to the broker"
  else
    _role_args 0
    remote_run 0 deploy "${RARGS[@]}" "${FWD[@]}" --steps broker,verify --skip-preflight
  fi
  log_info "remote standby deployment finished"
}
