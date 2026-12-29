#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl pre-flight checks (analyze mode). Read-only: nothing here changes the host.
# shellcheck shell=bash

get_cpu_count() { echo "${DBCTL_NPROC:-$(nproc 2>/dev/null || echo 1)}"; }
get_mem_mb() { awk '/^MemTotal:/ {printf "%d", $2/1024}' "$MEMINFO_FILE" 2>/dev/null || echo 0; }
get_swap_mb() { awk '/^SwapTotal:/ {printf "%d", $2/1024}' "$MEMINFO_FILE" 2>/dev/null || echo 0; }

free_gb() {
  local p="$1"
  while [[ ! -d "$p" && "$p" != "/" ]]; do p="$(dirname "$p")"; done
  df -Pk "$p" | awk 'NR==2 {printf "%d", $4/1048576}'
}

# Does this workflow create database files on the server?
wants_database() { [[ "$WORKFLOW" != "install" ]]; }

pf_root() {
  if _can_root; then
    chk PASS privileges "running as root"
  elif [[ "$(id -un)" == "$OS_USER" ]]; then
    chk WARN privileges "running as ${OS_USER}: os_prep and root.sh need root (skip those steps or use sudo)"
  else
    chk WARN privileges "not root and not ${OS_USER}: most steps will fail"
  fi
}

pf_os() {
  detect_os
  if [[ "$OS_FAMILY" == "unknown" ]]; then
    chk WARN os "${OS_NAME}: not RHEL/OEL family, untested"
    return 0
  fi
  if [[ " ${OS_SUPPORTED_MAJORS} " == *" ${OS_MAJOR} "* ]]; then
    chk PASS os "${OS_NAME} (${OS_FAMILY}, major ${OS_MAJOR})"
  else
    chk WARN os "${OS_NAME}: major ${OS_MAJOR} not in supported list (${OS_SUPPORTED_MAJORS})"
  fi
  if [[ "$OS_ID" != "ol" && "$OS_ID" != "rhel" ]]; then
    chk WARN os-variant "${OS_ID} is binary-compatible but not certified for Oracle Database"
  fi
  if [[ -z "$PKG_MGR" ]]; then chk FAIL pkg-manager "neither dnf nor yum found"; fi
  if [[ "$ORACLE_VERSION" == "19c" ]] && (( OS_MAJOR >= 8 )) && [[ -z "$CV_ASSUME_DISTID" && -z "$APPLY_RU_DIR" ]] \
     && [[ ! -x "${ORACLE_HOME}/bin/oracle" ]]; then
    chk WARN installer "19c base image on OS ${OS_MAJOR}: the installer OS check usually needs CV_ASSUME_DISTID (e.g. OL8) or a gold image with a recent RU"
  fi
}

pf_cpu() {
  local n
  n="$(get_cpu_count)"
  if (( n >= MIN_CPU )); then chk PASS cpu "${n} CPUs (min ${MIN_CPU})"
  else chk FAIL cpu "${n} CPUs, need at least ${MIN_CPU}"; fi
}

pf_mem() {
  local m s
  m="$(get_mem_mb)"; s="$(get_swap_mb)"
  if (( m >= MIN_MEM_MB )); then chk PASS memory "${m} MB RAM (min ${MIN_MEM_MB})"
  else chk FAIL memory "${m} MB RAM, need at least ${MIN_MEM_MB}"; fi
  if (( s == 0 )); then chk WARN swap "no swap configured"
  else chk PASS swap "${s} MB swap"; fi
}

pf_disk() {
  local label path min free spec
  local -a specs=("software:${ORACLE_BASE}:${MIN_SW_GB}")
  if wants_database; then
    specs+=("datafiles:${DATA_DEST}:${MIN_DATA_GB}" "fra:${FRA_DEST}:${FRA_SIZE_GB}")
  fi
  for spec in "${specs[@]}"; do
    label="${spec%%:*}"; path="${spec#*:}"; min="${path##*:}"; path="${path%:*}"
    free="$(free_gb "$path")"
    if (( free >= min )); then chk PASS "disk-${label}" "${free} GB free under ${path} (min ${min})"
    else chk FAIL "disk-${label}" "${free} GB free under ${path}, need ${min}"; fi
  done
}

# Which MOUNT_SPECS entry (if any) will provide this path? Prints the mount point.
_spec_covering() {
  local path="$1" spec mp
  for spec in "${MOUNT_SPECS[@]+"${MOUNT_SPECS[@]}"}"; do
    mp="$(cut -d: -f2 <<<"$spec")"
    if [[ "$path" == "$mp" || "$path" == "$mp"/* ]]; then echo "$mp"; return 0; fi
  done
  return 1
}

# Database files must live on real, persistent storage.
pf_storage() {
  local label path fs mp covering
  if ! wants_database; then return 0; fi
  for label in datafiles fra; do
    if [[ "$label" == "datafiles" ]]; then path="$DATA_DEST"; else path="$FRA_DEST"; fi
    if covering="$(_spec_covering "$path")" && ! mountpoint -q "$covering" 2>/dev/null; then
      chk PASS "storage-${label}" "${path} will be on ${covering}, created from MOUNT_SPECS"
      continue
    fi
    read -r fs mp <<<"$(path_fs_info "$path")"
    case "$fs" in
      tmpfs|ramfs)
        chk FAIL "storage-${label}" "${path} is on ${fs} (memory): data would be lost on reboot" ;;
      *)
        if [[ "$CLOUD_NAME" == "azure" && ( "$path" == /mnt || "$path" == /mnt/* ) ]]; then
          chk WARN "storage-${label}" "${path} is on the Azure temporary disk: data is lost on redeploy; use a managed data disk"
        elif [[ "$mp" == "/" ]]; then
          chk WARN "storage-${label}" "${path} is on the root filesystem: attach a dedicated volume (see MOUNT_SPECS)"
        else
          chk PASS "storage-${label}" "${path} is on its own ${fs} volume (${mp})"
        fi ;;
    esac
  done
}

pf_tools() {
  local t missing="" spec
  for t in unzip runuser sed awk grep df getent install; do
    command -v "$t" >/dev/null 2>&1 || missing+="${t} "
  done
  if [[ -n "$MEDIA_URL" ]]; then command -v curl >/dev/null 2>&1 || missing+="curl "; fi
  if (( ${#MOUNT_SPECS[@]} > 0 )); then
    for t in blkid mount mountpoint; do command -v "$t" >/dev/null 2>&1 || missing+="${t} "; done
  fi
  if [[ -z "$missing" ]]; then chk PASS tools "required utilities present"
  elif [[ "$missing" == "unzip " && -x "${ORACLE_HOME}/bin/oracle" ]]; then chk PASS tools "unzip missing but software already installed"
  else chk FAIL tools "missing utilities: ${missing}(fixup installs unzip; others are base OS)"; fi
}

pf_media() {
  if [[ -x "${ORACLE_HOME}/bin/oracle" ]]; then
    chk PASS media "software already installed in ${ORACLE_HOME}"
  elif [[ -r "${MEDIA_DIR}/${DB_ZIP}" ]]; then
    chk PASS media "${MEDIA_DIR}/${DB_ZIP} present"
  elif [[ -n "$MEDIA_URL" ]]; then
    chk PASS media "${DB_ZIP} will be downloaded from $(redact_url "${MEDIA_URL//\{zip\}/${DB_ZIP}}")"
  elif [[ -n "$MEDIA_PUSH_FROM" ]]; then
    chk PASS media "${DB_ZIP} will be uploaded by the control host"
  else
    chk FAIL media "${MEDIA_DIR}/${DB_ZIP} not found (copy it there, or set MEDIA_URL)"
  fi
}

pf_mounts() {
  local spec dev mp fs
  for spec in "${MOUNT_SPECS[@]+"${MOUNT_SPECS[@]}"}"; do
    IFS=: read -r dev mp fs <<<"$spec"
    if mountpoint -q "$mp" 2>/dev/null; then
      chk PASS "mount-${mp}" "${mp} is mounted"
    elif [[ "$dev" == /* && ! -b "$dev" ]]; then
      chk FAIL "mount-${mp}" "device ${dev} not found (attach the volume first)"
    else
      chk WARN "mount-${mp}" "${dev} is not mounted on ${mp}; fixup will mount it (formatting only if it has no filesystem)"
    fi
  done
}

# Peers are needed only by Data Guard; install/create servers are independent.
_dns_targets() {
  local i
  if wf_is_dg; then
    for i in "${!ALL_HOSTS[@]}"; do echo "$i"; done
  else
    echo "$NODE_POS"
  fi
}

pf_dns() {
  local i host ip
  for i in $(_dns_targets); do
    host="${ALL_HOSTS[i]}"; ip="${ALL_IPS[i]:-}"
    if getent hosts "$host" >/dev/null 2>&1; then
      chk PASS "dns-${host%%.*}" "${host} resolves"
    elif [[ -n "$ip" && "$MANAGE_HOSTS" == "1" ]]; then
      chk WARN "dns-${host%%.*}" "${host} does not resolve; fixup adds ${ip} to ${HOSTS_FILE}"
    else
      chk FAIL "dns-${host%%.*}" "${host} does not resolve and no IP configured for a hosts entry"
    fi
  done
}

pf_selinux() {
  if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
    chk WARN selinux "SELinux is Enforcing; Oracle needs permissive/disabled or a tuned policy"
  else
    chk PASS selinux "not enforcing"
  fi
}

pf_firewall() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --query-port="${LISTENER_PORT}/tcp" >/dev/null 2>&1; then
      chk PASS firewall "firewalld allows ${LISTENER_PORT}/tcp"
    else
      chk WARN firewall "firewalld active and ${LISTENER_PORT}/tcp not open (fixup opens it)"
    fi
  else
    chk PASS firewall "firewalld not active"
  fi
}

pf_users() {
  local spec name missing=""
  for spec in "${GROUP_SPECS[@]}"; do
    name="${spec%%:*}"
    getent group "$name" >/dev/null 2>&1 || missing+="${name} "
  done
  if id "$OS_USER" >/dev/null 2>&1; then
    chk PASS os-user "${OS_USER} exists"
  else
    chk WARN os-user "${OS_USER} missing (fixup creates uid ${OS_UID})"
  fi
  if [[ -z "$missing" ]]; then chk PASS os-groups "all Oracle groups exist"
  else chk WARN os-groups "missing groups: ${missing}(fixup creates them)"; fi
}

pf_sysctl() {
  local kv key want have drift=""
  if ! command -v sysctl >/dev/null 2>&1; then chk WARN kernel "sysctl not available"; return 0; fi
  for kv in "${SYSCTL_PARAMS[@]}"; do
    key="${kv%%=*}"; want="${kv#*=}"
    have="$(sysctl -n "$key" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/ $//' || true)"
    [[ "$have" == "$want" ]] || drift+="${key} "
  done
  if [[ -z "$drift" ]]; then chk PASS kernel "kernel parameters match"
  else
    local -a d=()
    read -ra d <<<"$drift"
    local shown="${d[*]:0:3}"
    if (( ${#d[@]} > 3 )); then shown+=" ... (+$(( ${#d[@]} - 3 )) more)"; fi
    chk WARN kernel "${#d[@]} parameter(s) differ from target: ${shown}. Fixed by --fixup / the deploy (writes ${SYSCTL_FILE}); full list in the log"
    _log_file "$(_ts) [INFO] kernel parameters that differ: ${drift}"
  fi
}

pf_net() {
  local h unreachable="" me
  if ! wf_is_dg; then return 0; fi
  me="$(uname -n | cut -d. -f1)"
  for h in "${ALL_HOSTS[@]}"; do
    [[ "${h%%.*}" == "$me" ]] && continue
    getent hosts "$h" >/dev/null 2>&1 || continue
    command -v timeout >/dev/null 2>&1 || continue
    timeout 3 bash -c "exec 3<>/dev/tcp/${h}/${LISTENER_PORT}" >/dev/null 2>&1 || unreachable+="${h} "
  done
  if [[ -z "$unreachable" ]]; then chk PASS network "peers reachable on ${LISTENER_PORT}/tcp (or none to test)"
  else chk WARN network "no answer on ${LISTENER_PORT}/tcp from: ${unreachable}(expected before their listeners exist)"; fi
}

pf_cloud() {
  local hint
  detect_cloud
  case "$CLOUD_NAME" in
    oci|aws|azure|gcp|alibaba|openstack) chk PASS platform "running on ${CLOUD_NAME}" ;;
    vmware) chk PASS platform "VMware virtual machine" ;;
    *) chk PASS platform "on-premises / other" ;;
  esac
  if [[ "$CLOUD_PROVIDER" != "auto" && "$CLOUD_DETECTED" != "none" && "$CLOUD_DETECTED" != "$CLOUD_PROVIDER" ]]; then
    chk WARN platform-override "CLOUD_PROVIDER=${CLOUD_PROVIDER} but this machine looks like ${CLOUD_DETECTED}"
  fi
  hint="$(cloud_network_hint "$CLOUD_NAME")"
  if [[ -n "$hint" ]] && wf_is_dg; then chk PASS cloud-network "${hint} (not changeable from inside the server)"; fi
  hint="$(cloud_storage_hint "$CLOUD_NAME")"
  if [[ -n "$hint" ]] && wants_database; then chk PASS cloud-storage "$hint"; fi
}

# cloud-init may rewrite /etc/hosts at every boot, undoing the entries dbctl adds.
pf_cloudinit() {
  local f="${CLOUD_CFG_FILE:-/etc/cloud/cloud.cfg}"
  if [[ "$MANAGE_HOSTS" != "1" || ! -r "$f" ]]; then return 0; fi
  if grep -Eq '^[[:space:]]*manage_etc_hosts:[[:space:]]*(true|localhost)' "$f" 2>/dev/null; then
    chk WARN cloud-init "cloud-init manages ${HOSTS_FILE} and may remove dbctl's entries at boot: set 'manage_etc_hosts: false' in ${f}, or use DNS"
  fi
}

pf_thp() {
  local f="${THP_FILE:-/sys/kernel/mm/transparent_hugepage/enabled}"
  if [[ -r "$f" ]] && grep -q '\[always\]' "$f" 2>/dev/null; then
    chk WARN thp "Transparent HugePages is 'always': Oracle recommends 'never' or 'madvise' (kernel boot option transparent_hugepage=never)"
  fi
}

pf_time() {
  local hint
  if command -v timedatectl >/dev/null 2>&1 && [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then
    chk PASS clock "NTP synchronised"
  else
    hint="$(cloud_time_hint "$CLOUD_NAME")"
    chk WARN clock "clock sync not confirmed; Data Guard lag metrics need synchronised clocks${hint:+ - ${hint}}"
  fi
}

run_preflight() {
  CHK_PASS=0; CHK_WARN=0; CHK_FAIL=0
  detect_cloud
  log_section "pre-flight checks: ${THIS_ROLE} ${THIS_HOST} (${WORKFLOW} workflow)"
  pf_root; pf_os; pf_cpu; pf_mem; pf_disk; pf_mounts; pf_storage; pf_tools; pf_media
  pf_dns; pf_users; pf_sysctl; pf_selinux; pf_firewall; pf_net; pf_cloud; pf_cloudinit; pf_thp; pf_time
  print_summary
  (( CHK_FAIL == 0 ))
}
