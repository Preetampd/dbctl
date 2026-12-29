#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: os_prep - packages, groups, user, directories, kernel, limits, hosts, firewall.
# shellcheck shell=bash

SYSCTL_PARAMS=(
  "fs.aio-max-nr=1048576"
  "fs.file-max=6815744"
  "kernel.shmall=1073741824"
  "kernel.shmmax=4398046511104"
  "kernel.shmmni=4096"
  "kernel.sem=250 32000 100 128"
  "net.ipv4.ip_local_port_range=9000 65500"
  "net.core.rmem_default=262144"
  "net.core.rmem_max=4194304"
  "net.core.wmem_default=262144"
  "net.core.wmem_max=1048576"
)

_rpm_has() { command -v rpm >/dev/null 2>&1 && rpm -q "$1" >/dev/null 2>&1; }

os_packages() {
  local pkg
  local -a missing=()
  if [[ -z "$PKG_MGR" ]]; then
    if (( DRY_RUN )); then
      log_warn "no dnf/yum on this machine; showing commands as for dnf"
      PKG_MGR="dnf"
    else
      die "no package manager (dnf/yum) found"
    fi
  fi
  if [[ "$OS_FAMILY" == "oel" && -n "$PREINSTALL_PKG" ]] && ! _rpm_has "$PREINSTALL_PKG"; then
    RUN_QUIET_FAIL=1 as_root "$PKG_MGR" install -y "$PREINSTALL_PKG" \
      || log_warn "${PREINSTALL_PKG} could not be installed (wrong name for this OS, or the repository is not enabled); continuing with the manual package list. Set PREINSTALL_PKG to the right name, or empty to skip it"
  fi
  for pkg in $PACKAGES $EXTRA_PACKAGES; do
    _rpm_has "$pkg" || missing+=("$pkg")
  done
  if (( ${#missing[@]} > 0 )); then
    as_root "$PKG_MGR" install -y "${missing[@]}"
  else
    log_info "all required packages present"
  fi
}

os_groups_user() {
  local spec name gid g present=""
  local -a need=()
  for spec in "${GROUP_SPECS[@]}"; do
    name="${spec%%:*}"; gid="${spec##*:}"
    if getent group "$name" >/dev/null 2>&1; then
      present+="${present:+ }${name}"
    else
      as_root groupadd -g "$gid" "$name"
    fi
  done
  if [[ -n "$present" ]]; then log_info "groups already present: ${present}"; fi
  if id "$OS_USER" >/dev/null 2>&1; then
    log_info "user exists: ${OS_USER}"
    local have
    have=" $(id -nG "$OS_USER" | tr ' ' ' ') "
    for g in ${SECONDARY_GROUPS//,/ }; do
      [[ "$have" == *" $g "* ]] || need+=("$g")
    done
    if (( ${#need[@]} > 0 )); then
      as_root usermod -a -G "$(IFS=,; echo "${need[*]}")" "$OS_USER"
    fi
  else
    as_root useradd -u "$OS_UID" -g "$OINSTALL_GROUP" -G "$SECONDARY_GROUPS" \
      -d "/home/${OS_USER}" -m -s /bin/bash "$OS_USER"
  fi
}

# Create a directory and any missing parents, owned by the Oracle user.
ensure_tree() {
  local path="$1" mode="$2" p="$1" i
  local -a missing=()
  while [[ ! -d "$p" && -z "${PLANNED_DIRS[$p]:-}" && "$p" != "/" && "$p" != "." ]]; do
    missing+=("$p")
    p="$(dirname "$p")"
  done
  for (( i=${#missing[@]}-1; i>=0; i-- )); do
    ensure_dir "${missing[i]}" "$mode" "$OS_USER" "$OINSTALL_GROUP"
  done
  if (( ${#missing[@]} == 0 )); then log_info "directory exists: ${path}"; fi
}

os_dirs() {
  ensure_tree "$ORACLE_BASE" 775
  ensure_tree "$INVENTORY_DIR" 775
  ensure_tree "$ORACLE_HOME" 755
  if wants_database; then
    ensure_tree "$DATA_DEST" 750
    ensure_tree "$FRA_DEST" 750
  fi
}

os_sysctl() {
  local kv
  SYSCTL_BODY=""
  for kv in "${SYSCTL_PARAMS[@]}"; do
    SYSCTL_BODY+="${kv%%=*} = ${kv#*=}"$'\n'
  done
  # SYSCTL_EXTRA="key=value;key=value": extra kernel parameters (these win over the defaults above)
  if [[ -n "$SYSCTL_EXTRA" ]]; then
    SYSCTL_BODY+="# extra parameters from SYSCTL_EXTRA"$'\n'
    local item
    local -a extra=()
    IFS=';' read -ra extra <<<"$SYSCTL_EXTRA"
    for item in "${extra[@]}"; do
      item="${item#"${item%%[![:space:]]*}"}"; item="${item%"${item##*[![:space:]]}"}"
      [[ "$item" == *=* ]] || die "SYSCTL_EXTRA entry '${item}' must be key=value"
      SYSCTL_BODY+="${item%%=*} = ${item#*=}"$'\n'
    done
  fi
  install_file "${DBCTL_HOME}/templates/sysctl.conf.tpl" "$SYSCTL_FILE" 644 root root
  if (( FILE_CHANGED )); then
    RUN_TOLERATE=1 as_root sysctl -p "$SYSCTL_FILE" || log_warn "some kernel parameters could not be applied (container or read-only /proc?)"
  fi
}

os_limits() {
  MEMLOCK_KB="$(awk '/^MemTotal:/ {printf "%d", $2*0.9}' "$MEMINFO_FILE" 2>/dev/null || echo 0)"
  install_file "${DBCTL_HOME}/templates/limits.conf.tpl" "$LIMITS_FILE" 644 root root
}

os_hosts() {
  local i host ip line
  if [[ "$MANAGE_HOSTS" != "1" ]]; then log_info "MANAGE_HOSTS=0: leaving ${HOSTS_FILE} alone"; return 0; fi
  for i in $(_dns_targets); do
    host="${ALL_HOSTS[i]}"; ip="${ALL_IPS[i]:-}"
    [[ -n "$ip" ]] || continue
    if grep -qE "^[[:space:]]*${ip}[[:space:]].*${host%%.*}" "$HOSTS_FILE" 2>/dev/null; then
      log_info "hosts entry present: ${host}"
    else
      line="${ip} ${host} ${host%%.*}"
      log_info "adding hosts entry: ${line}"
      if (( ! DRY_RUN )); then printf '%s\n' "$line" | as_root tee -a "$HOSTS_FILE"; fi
    fi
  done
}

# MOUNT_SPECS=("/dev/sdb:/u02:xfs" ...): mount (and, only if empty, format) data volumes.
# A device is formatted only when it has no filesystem signature and is not in use.
os_mounts() {
  local spec dev mp fs sig uuid="<uuid>"
  local -a specs=("${MOUNT_SPECS[@]+"${MOUNT_SPECS[@]}"}")
  if (( ${#specs[@]} == 0 )); then return 0; fi
  for spec in "${specs[@]}"; do
    IFS=: read -r dev mp fs <<<"$spec"
    fs="${fs:-xfs}"
    if mountpoint -q "$mp" 2>/dev/null; then log_info "already mounted: ${mp}"; continue; fi
    if [[ "$dev" == /* ]]; then
      if (( ! DRY_RUN )) && [[ ! -b "$dev" ]]; then die "mount ${mp}: device ${dev} not found (attach the volume first)"; fi
      sig=""
      if (( ! DRY_RUN )); then sig="$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)"; fi
      if [[ -z "$sig" ]]; then
        if (( ! DRY_RUN )) && command -v findmnt >/dev/null 2>&1 && findmnt -rn -S "$dev" >/dev/null 2>&1; then
          die "mount ${mp}: ${dev} is in use; refusing to format it"
        fi
        log_info "formatting ${dev} as ${fs} (no filesystem found)"
        case "$fs" in
          xfs|ext4) as_root "mkfs.${fs}" -q "$dev" ;;
          *) as_root "mkfs.${fs}" "$dev" ;;
        esac
      elif [[ "$sig" != "$fs" ]]; then
        die "mount ${mp}: ${dev} already holds a ${sig} filesystem (expected ${fs}); refusing to touch it"
      else
        log_info "${dev} already has a ${fs} filesystem; mounting without formatting"
      fi
      if (( ! DRY_RUN )); then uuid="$(blkid -o value -s UUID "$dev" 2>/dev/null || true)"; fi
      dev="UUID=${uuid}"
    fi
    ensure_dir "$mp" 755 root root
    if grep -qE "[[:space:]]${mp}[[:space:]]" "$FSTAB_FILE" 2>/dev/null; then
      log_info "fstab already has ${mp}"
    else
      log_info "adding ${mp} to ${FSTAB_FILE}"
      if (( ! DRY_RUN )); then printf '%s %s %s defaults,nofail 0 2\n' "$dev" "$mp" "$fs" | as_root tee -a "$FSTAB_FILE" >/dev/null; fi
    fi
    as_root mount "$mp"
    as_root chown "${OS_USER}:${OINSTALL_GROUP}" "$mp"
  done
}

os_firewall() {
  if [[ "$OPEN_FIREWALL" != "1" ]]; then return 0; fi
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    if firewall-cmd --query-port="${LISTENER_PORT}/tcp" >/dev/null 2>&1; then
      log_info "firewalld already allows ${LISTENER_PORT}/tcp"
    else
      as_root firewall-cmd --permanent --add-port="${LISTENER_PORT}/tcp"
      as_root firewall-cmd --reload
    fi
  else
    log_info "firewalld not active: nothing to open"
  fi
}

# The host name is always VERIFIED. It is changed only when SET_HOSTNAME=1 (never in the standby workflow).
os_hostname() {
  local fq sh ips
  fq="$(hostname -f 2>/dev/null || uname -n)"; sh="${fq%%.*}"; ips=" $(hostname -I 2>/dev/null || true) "
  if [[ "$fq" == "$THIS_HOST" || "$sh" == "${THIS_HOST%%.*}" || "$ips" == *" ${THIS_HOST} "* ]]; then
    log_info "hostname verified: this server is ${fq} (configured as ${THIS_HOST}); not modified"
    return 0
  fi
  if [[ "$WORKFLOW" == "standby" || "$SET_HOSTNAME" != "1" ]]; then
    if [[ "$WORKFLOW" == "standby" ]]; then
      die "hostname check failed: this server is '${fq}' but the configuration says '${THIS_HOST}'. dbctl does not change host names. Fix the host name in the configuration (or DNS /etc/hosts) so they agree"
    fi
    log_warn "hostname is '${fq}', the configuration says '${THIS_HOST}' (SET_HOSTNAME=0: left unchanged)"
    return 0
  fi
  as_root hostnamectl set-hostname "$THIS_HOST"
}

step_os_prep() {
  log_section "os_prep on ${THIS_HOST} (${THIS_ROLE})"
  detect_os
  os_packages
  os_groups_user
  os_mounts
  os_dirs
  os_sysctl
  os_limits
  os_hosts
  os_firewall
  os_hostname
}
