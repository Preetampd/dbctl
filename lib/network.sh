#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl: Oracle Net configuration (listener.ora with static entries, tnsnames.ora).
# shellcheck shell=bash

# Extra primary listener addresses: PRIMARY_LISTENERS array plus PRIMARY_LISTENERS_FILE (host[:port] per line).
primary_addresses() {
  local a l
  local -a out=("${PRIMARY_HOST}:${PRIMARY_PORT}")
  for a in "${PRIMARY_LISTENERS[@]+"${PRIMARY_LISTENERS[@]}"}"; do out+=("$a"); done
  if [[ -n "${PRIMARY_LISTENERS_FILE:-}" && -r "$PRIMARY_LISTENERS_FILE" ]]; then
    while IFS= read -r l || [[ -n "$l" ]]; do
      l="${l%%#*}"; l="${l//[[:space:]]/}"
      [[ -n "$l" ]] && out+=("$l")
    done <"$PRIMARY_LISTENERS_FILE"
  fi
  for a in "${out[@]}"; do
    [[ "$a" == *:* ]] || a="${a}:${PRIMARY_PORT}"
    echo "$a"
  done | awk '!seen[$0]++'
}

tns_entry() {
  local name="$1" host="$2" addrs="" a svc="$1"
  if [[ "$WORKFLOW" == "standby" && "$name" == "$PRIMARY_UNIQUE_NAME" ]]; then
    svc="$PRIMARY_SERVICE_NAME"
    # one or more listeners on the existing primary: try them in order
    while IFS= read -r a; do
      addrs+="(ADDRESS = (PROTOCOL = TCP)(HOST = ${a%%:*})(PORT = ${a##*:}))"
    done < <(primary_addresses)
    addrs="(ADDRESS_LIST = (FAILOVER = ON)(LOAD_BALANCE = OFF)${addrs})"
  else
    addrs="(ADDRESS = (PROTOCOL = TCP)(HOST = ${host})(PORT = ${LISTENER_PORT}))"
  fi
  cat <<EOF
${name} =
  (DESCRIPTION =
    ${addrs}
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = ${svc}))
  )

EOF
}

net_config() {
  local i reload=0
  TNS_ENTRIES=""
  if wf_is_dg; then
    # every member must be able to reach every other member
    for i in "${!ALL_HOSTS[@]}"; do
      TNS_ENTRIES+="$(tns_entry "${ALL_UNIQUE[i]}" "${ALL_HOSTS[i]}")"$'\n'
    done
  else
    TNS_ENTRIES="$(tns_entry "$THIS_UNIQUE" "$THIS_HOST")"$'\n'
  fi

  ensure_tree "$TNS_ADMIN_DIR" 755
  install_file "${DBCTL_HOME}/templates/listener.ora.tpl" "${TNS_ADMIN_DIR}/listener.ora" 644 "$OS_USER" "$OINSTALL_GROUP"
  reload="$FILE_CHANGED"
  install_file "${DBCTL_HOME}/templates/tnsnames.ora.tpl" "${TNS_ADMIN_DIR}/tnsnames.ora" 644 "$OS_USER" "$OINSTALL_GROUP"

  if listener_running; then
    if (( reload )); then as_oracle lsnrctl reload "$LISTENER_NAME"; else log_info "listener running, configuration unchanged"; fi
  else
    as_oracle lsnrctl start "$LISTENER_NAME"
  fi
}
