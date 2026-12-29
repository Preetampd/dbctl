#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl helper commands: workflows, init, config show/get.
# shellcheck shell=bash

cmd_workflows() {
  local w
  for w in $WORKFLOWS; do
    printf '%-10s steps: %s\n' "$w" "$(workflow_blurb "$w")"
    printf '           %s\n' "$(workflow_text "$w")"
  done
}

# init --workflow W [--cloud C] [-o FILE] [--force]
cmd_init() {
  local wf="${INIT_WORKFLOW:-}" cloud="${INIT_CLOUD:-}" out="${INIT_OUT:-${CONFIG_FILE:-${DBCTL_HOME}/conf/dbctl.conf}}"
  local src user useip tmp
  if [[ -z "$wf" ]]; then
    cmd_workflows >&2
    die "pass --workflow install|create|dataguard|standby to choose a starter configuration"
  fi
  case " ${WORKFLOWS} " in *" ${wf} "*) ;; *) die "unknown workflow '${wf}' (use install, create, dataguard or standby)" ;; esac
  src="${DBCTL_HOME}/conf/examples/${wf}.conf"
  [[ -r "$src" ]] || die "example config missing: ${src}"
  if [[ -n "$cloud" ]]; then
    case " ${CLOUD_PROVIDERS} " in *" ${cloud} "*) ;; *) die "unknown cloud '${cloud}' (use: ${CLOUD_PROVIDERS})" ;; esac
  fi
  if [[ -e "$out" && "$INIT_FORCE" != "1" ]]; then die "${out} already exists (use --force to overwrite)"; fi

  mkdir -p "$(dirname "$out")"
  tmp="$(mktemp "${TMPDIR:-/tmp}/dbctl-init.XXXXXX")"
  cp "$src" "$tmp"
  if [[ -n "$cloud" ]]; then
    user="$(platform_ssh_user "$cloud")"
    useip=0
    case "$cloud" in oci|aws|azure|gcp|alibaba|openstack) useip=1 ;; esac
    sed -i -e "s|^CLOUD_PROVIDER=.*|CLOUD_PROVIDER=${cloud}|" \
           -e "s|^SSH_USER=.*|SSH_USER=${user}|" \
           -e "s|^SSH_USE_IP=.*|SSH_USE_IP=${useip}|" "$tmp"
  fi
  install -m 600 "$tmp" "$out"
  rm -f "$tmp"
  echo "wrote ${out} (workflow ${wf}${cloud:+, platform ${cloud}}, mode 600)"
  echo "next: edit it, export DB_SYS_PASSWORD, then:  ./dbctl.sh ${wf} --dry-run   and   ./dbctl.sh ${wf}"
}

CONFIG_SHOW_KEYS="ORACLE_VERSION ORACLE_BASE ORACLE_HOME DB_EDITION DUPLICATE_METHOD BACKUP_LOCATION RMAN_RATE CHANGE_TICKET MEDIA_DIR DB_ZIP MEDIA_URL OS_USER DB_NAME DB_UNIQUE_NAME ORACLE_SID DB_CDB PDB_NAME DB_PDB_COUNT DB_CHARSET DB_NCHARSET DB_TOTAL_MEMORY_MB DB_ARCHIVELOG DATA_DEST FRA_DEST FRA_SIZE_GB LISTENER_PORT CLOUD_PROVIDER SSH_USER SSH_JUMP"

# config show | config get KEY : the effective settings for this server after all overrides
cmd_config() {
  local sub="${1:-show}" key k
  case "$sub" in
    show)
      echo "workflow      : ${WORKFLOW}"
      echo "this server   : ${THIS_HOST} (${THIS_ROLE} ${THIS_INDEX})"
      echo "host overrides: ${HOST_OVERRIDE_FILE:-none}"
      echo "--set values  : ${SET_OVERRIDES[*]:-none}"
      for k in $CONFIG_SHOW_KEYS; do printf '%-14s: %s\n' "$k" "${!k:-}"; done ;;
    get)
      key="${2:-}"
      [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "config get expects an upper-case setting name"
      [[ "$key" != *PASSWORD* ]] || die "config get does not print passwords"
      printf '%s\n' "${!key:-}" ;;
    *) die "usage: config show | config get KEY" ;;
  esac
}
