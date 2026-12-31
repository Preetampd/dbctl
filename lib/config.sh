#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl configuration: workflows, server list, per-host overrides, --set, defaults, validation.
# shellcheck shell=bash disable=SC2034

# --------------------------------------------------------------------------
# Workflows
#   install   : OS preparation + Oracle software on one or more servers (TARGET_HOSTS)
#   create    : install + a standalone database on each server (TARGET_HOSTS)
#   dataguard : install + primary + standbys + broker + verification (PRIMARY_HOST, STANDBY_HOSTS)
#   standby   : standbys only, for a primary that already exists (production): the primary is
#               audited read-only and never changed unless you explicitly allow it
# --------------------------------------------------------------------------
WORKFLOWS="install create dataguard standby"
ALL_STEPS="os_prep software database dg_primary primary_check standby_db broker verify"

# Workflows that have a primary and standbys (the standby workflow has an existing, external primary).
wf_is_dg() { [[ "$WORKFLOW" == "dataguard" || "$WORKFLOW" == "standby" ]]; }

workflow_blurb() {
  case "$1" in
    install) echo "os_prep, software" ;;
    create) echo "os_prep, software, database" ;;
    dataguard) echo "os_prep, software, database, dg_primary, standby_db, broker, verify" ;;
    standby) echo "os_prep, software, primary_check, standby_db  (broker, verify optional)" ;;
  esac
}

workflow_text() {
  case "$1" in
    install) echo "Prepare the OS and install Oracle software on one or more servers" ;;
    create) echo "Install, then create a standalone database on each server" ;;
    dataguard) echo "Full automatic Data Guard: primary, standbys (RMAN duplicate), broker, verification" ;;
    standby) echo "Add standbys to an EXISTING primary (audit it read-only; RMAN backup or active duplicate)" ;;
  esac
}

# --------------------------------------------------------------------------
# OS detection
# --------------------------------------------------------------------------
detect_os() {
  local f="${OS_RELEASE_FILE:-/etc/os-release}"
  OS_ID="unknown"; OS_VERSION_ID="0"; OS_NAME="unknown"; OS_MAJOR=0; OS_FAMILY="unknown"; PKG_MGR=""
  if [[ -r "$f" ]]; then
    OS_ID="$(. "$f"; echo "${ID:-unknown}")"
    OS_VERSION_ID="$(. "$f"; echo "${VERSION_ID:-0}")"
    OS_NAME="$(. "$f"; echo "${PRETTY_NAME:-${ID:-unknown}}")"
  fi
  OS_MAJOR="${OS_VERSION_ID%%.*}"
  [[ "$OS_MAJOR" =~ ^[0-9]+$ ]] || OS_MAJOR=0
  case "$OS_ID" in
    ol) OS_FAMILY="oel" ;;
    rhel|centos|rocky|almalinux) OS_FAMILY="rhel" ;;
  esac
  if command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
  elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
  fi
}

# --------------------------------------------------------------------------
# Server list
# --------------------------------------------------------------------------

# _arr_copy DEST SRC : copy a possibly undeclared array
_arr_copy() {
  local -n _ac_dest="$1"
  if declare -p "$2" >/dev/null 2>&1; then
    local -n _ac_src="$2"
    _ac_dest=("${_ac_src[@]+"${_ac_src[@]}"}")
  else
    _ac_dest=()
  fi
}

infer_workflow() {
  if [[ -n "${WORKFLOW_CLI:-}" ]]; then WORKFLOW="$WORKFLOW_CLI"; fi
  if [[ -z "${WORKFLOW:-}" ]]; then
    if [[ -n "${PRIMARY_HOST:-}" ]]; then
      WORKFLOW="dataguard"
    else
      die "WORKFLOW is not set: add WORKFLOW=install|create|dataguard|standby to the config or pass --workflow"
    fi
  fi
  case " ${WORKFLOWS} " in
    *" ${WORKFLOW} "*) ;;
    *) die "unknown workflow '${WORKFLOW}' (use install, create, dataguard or standby)" ;;
  esac
}

# NODE_ROLES / NODE_HOSTS / NODE_IPS / NODE_SSH are parallel arrays, one entry per server.
build_topology() {
  local i
  local -a sh=() si=() ss=() su=() th=() ti=() ts=() tu=()
  NODE_ROLES=(); NODE_HOSTS=(); NODE_IPS=(); NODE_SSH=(); NODE_SSH_USERS=()
  if [[ "$WORKFLOW" == "standby" ]]; then
    # the primary exists already and is not a managed server: only the standbys are nodes
    _arr_copy sh STANDBY_HOSTS; _arr_copy si STANDBY_IPS; _arr_copy ss STANDBY_SSH_ADDRS; _arr_copy su STANDBY_SSH_USERS
    for i in "${!sh[@]}"; do
      NODE_ROLES+=(standby); NODE_HOSTS+=("${sh[i]}"); NODE_IPS+=("${si[i]:-}")
      NODE_SSH+=("${ss[i]:-}"); NODE_SSH_USERS+=("${su[i]:-}")
    done
  elif [[ "$WORKFLOW" == "dataguard" ]]; then
    _arr_copy sh STANDBY_HOSTS; _arr_copy si STANDBY_IPS; _arr_copy ss STANDBY_SSH_ADDRS; _arr_copy su STANDBY_SSH_USERS
    NODE_ROLES=(primary); NODE_HOSTS=("${PRIMARY_HOST:-}"); NODE_IPS=("${PRIMARY_IP:-}")
    NODE_SSH=("${PRIMARY_SSH_ADDR:-}"); NODE_SSH_USERS=("${PRIMARY_SSH_USER:-}")
    for i in "${!sh[@]}"; do
      NODE_ROLES+=(standby); NODE_HOSTS+=("${sh[i]}"); NODE_IPS+=("${si[i]:-}")
      NODE_SSH+=("${ss[i]:-}"); NODE_SSH_USERS+=("${su[i]:-}")
    done
  else
    _arr_copy th TARGET_HOSTS; _arr_copy ti TARGET_IPS; _arr_copy ts TARGET_SSH_ADDRS; _arr_copy tu TARGET_SSH_USERS
    for i in "${!th[@]}"; do
      NODE_ROLES+=(standalone); NODE_HOSTS+=("${th[i]}"); NODE_IPS+=("${ti[i]:-}")
      NODE_SSH+=("${ts[i]:-}"); NODE_SSH_USERS+=("${tu[i]:-}")
    done
  fi
}

_node_matches() {
  local host="$1" ip="$2" short fqdn ips
  short="$(uname -n | cut -d. -f1)"
  fqdn="$(hostname -f 2>/dev/null || uname -n)"
  ips=" $(hostname -I 2>/dev/null || true) "
  if [[ "${host%%.*}" == "$short" || "$host" == "$fqdn" ]]; then return 0; fi
  if [[ -n "$ip" && "$ips" == *" $ip "* ]]; then return 0; fi
  return 1
}

# Which server is this? Sets ROLE, INDEX (1-based among the servers of that role) and NODE_POS.
resolve_node_role() {
  local i n=0 idx
  NODE_POS=-1
  if [[ "${ROLE:-}" == "primary" && "$WORKFLOW" == "standby" && "${VERIFY_DEFAULT_ROLE:-0}" == "1" ]]; then ROLE="standby"; INDEX=1; fi
  if [[ -n "${ROLE:-}" ]]; then
    case "$ROLE" in
      primary|standby)
        wf_is_dg \
          || die "role '${ROLE}' belongs to the dataguard workflow (this is '${WORKFLOW}': use --role standalone)"
        if [[ "$ROLE" == "primary" && "$WORKFLOW" == "standby" ]]; then
          die "the standby workflow never runs on the primary (it is an existing server dbctl does not manage); use --role standby"
        fi ;;
      standalone)
        ! wf_is_dg \
          || die "role 'standalone' does not exist in the dataguard workflow (use primary or standby)" ;;
      *) die "invalid role '${ROLE}' (use primary, standby or standalone)" ;;
    esac
    if [[ "$ROLE" == "primary" ]]; then idx=1; else idx="${INDEX:-1}"; fi
    for i in "${!NODE_ROLES[@]}"; do
      if [[ "${NODE_ROLES[i]}" == "$ROLE" ]]; then
        n=$((n + 1))
        if [[ "$idx" =~ ^[0-9]+$ ]] && (( n == idx )); then NODE_POS="$i"; fi
      fi
    done
    if (( NODE_POS < 0 )); then die "${ROLE} index '${idx}' out of range (1..${n})"; fi
    INDEX="$idx"
    return 0
  fi
  local pc=0 sc=0 tc=0
  for i in "${!NODE_HOSTS[@]}"; do
    case "${NODE_ROLES[i]}" in
      primary) pc=$((pc + 1)); n=$pc ;;
      standby) sc=$((sc + 1)); n=$sc ;;
      *) tc=$((tc + 1)); n=$tc ;;
    esac
    if _node_matches "${NODE_HOSTS[i]}" "${NODE_IPS[i]:-}"; then
      NODE_POS="$i"; ROLE="${NODE_ROLES[i]}"; INDEX="$n"
      return 0
    fi
  done
  die "cannot tell which server this is from the config; pass --role (and --index)"
}

# --------------------------------------------------------------------------
# Overrides
# --------------------------------------------------------------------------

_warn_if_writable() {
  local f="$1" perm
  perm="$(stat -c '%a' "$f" 2>/dev/null || echo 600)"
  if [[ "${perm: -1}" =~ [2367] ]]; then log_warn "config $f is writable by other users (mode ${perm})"; fi
}

# Per-server overrides: <HOST_CONF_DIR>/<short host name>.conf is sourced after the main config.
apply_host_overrides() {
  local short dir f
  HOST_OVERRIDE_FILE=""
  short="${NODE_HOSTS[NODE_POS]%%.*}"
  dir="${HOST_CONF_DIR:-${DBCTL_HOME}/conf/hosts.d}"
  f="${dir}/${short}.conf"
  if [[ -r "$f" ]]; then
    HOST_OVERRIDE_FILE="$f"
    _warn_if_writable "$f"
    # shellcheck disable=SC1090
    source "$f"
  fi
}

# TARGET_DB_NAMES=(SALES HR): one database name per server of the create workflow.
apply_target_db_name() {
  local -a names=()
  _arr_copy names TARGET_DB_NAMES
  if ! wf_is_dg && (( NODE_POS >= 0 )) && [[ -n "${names[NODE_POS]:-}" ]]; then
    DB_NAME="${names[NODE_POS]}"
  fi
}

# --set KEY=VALUE on the command line: scalar settings only, applied after the config files.
apply_set_overrides() {
  local kv k v
  for kv in "${SET_OVERRIDES[@]+"${SET_OVERRIDES[@]}"}"; do
    k="${kv%%=*}"; v="${kv#*=}"
    if [[ "$kv" != *=* || ! "$k" =~ ^[A-Z][A-Z0-9_]*$ ]]; then
      die "--set expects KEY=VALUE with an upper-case KEY (got '${kv}')"
    fi
    if [[ "$k" == *PASSWORD* ]]; then die "--set cannot be used for passwords (use the ${k} environment variable)"; fi
    if [[ "$k" =~ ^(PATH|HOME|IFS|SHELL|USER|BASH_ENV|ENV|PS4|PROMPT_COMMAND|EUID|UID|WORKFLOW|LD_[A-Z_]*|BASH[A-Z_]*)$ ]]; then
      die "--set cannot change ${k}"
    fi
    printf -v "$k" '%s' "$v"
  done
}

# --------------------------------------------------------------------------
# Defaults
# --------------------------------------------------------------------------
apply_defaults() {
  : "${ORACLE_VERSION:=19c}"
  : "${ORACLE_BASE:=/u01/app/oracle}"
  case "$ORACLE_VERSION" in
    19c)
      : "${ORACLE_HOME:=${ORACLE_BASE}/product/19.0.0/dbhome_1}"
      : "${RSP_SCHEMA:=v19.0.0}"
      : "${PREINSTALL_PKG=oracle-database-preinstall-19c}" ;;   # '=' (not ':='): an empty value in the config disables it
    26ai)
      : "${ORACLE_HOME:=${ORACLE_BASE}/product/26.0.0/dbhome_1}"
      : "${RSP_SCHEMA:=v23.0.0}"
      : "${PREINSTALL_PKG=oracle-ai-database-preinstall-26ai}" ;;
    *)
      : "${ORACLE_HOME:=${ORACLE_BASE}/product/db/dbhome_1}"
      : "${RSP_SCHEMA:=v19.0.0}"
      : "${PREINSTALL_PKG=}" ;;
  esac
  : "${INVENTORY_DIR:=/u01/app/oraInventory}"
  : "${OS_USER:=oracle}"
  : "${OS_UID:=54321}"
  : "${OINSTALL_GROUP:=oinstall}"; : "${OINSTALL_GID:=54321}"
  : "${DBA_GROUP:=dba}"; : "${DBA_GID:=54322}"
  : "${OPER_GROUP:=oper}"; : "${OPER_GID:=54323}"
  : "${BACKUPDBA_GROUP:=backupdba}"; : "${BACKUPDBA_GID:=54324}"
  : "${DGDBA_GROUP:=dgdba}"; : "${DGDBA_GID:=54325}"
  : "${KMDBA_GROUP:=kmdba}"; : "${KMDBA_GID:=54326}"
  : "${RACDBA_GROUP:=racdba}"; : "${RACDBA_GID:=54330}"
  GROUP_SPECS=(
    "${OINSTALL_GROUP}:${OINSTALL_GID}" "${DBA_GROUP}:${DBA_GID}" "${OPER_GROUP}:${OPER_GID}"
    "${BACKUPDBA_GROUP}:${BACKUPDBA_GID}" "${DGDBA_GROUP}:${DGDBA_GID}"
    "${KMDBA_GROUP}:${KMDBA_GID}" "${RACDBA_GROUP}:${RACDBA_GID}"
  )
  SECONDARY_GROUPS="${DBA_GROUP},${OPER_GROUP},${BACKUPDBA_GROUP},${DGDBA_GROUP},${KMDBA_GROUP},${RACDBA_GROUP}"

  : "${DB_NAME:=}"
  : "${ORACLE_SID:=${DB_NAME}}"
  : "${DB_UNIQUE_NAME:=${DB_NAME}}"
  : "${DB_EDITION:=EE}"
  : "${DB_CHARSET:=AL32UTF8}"
  : "${DB_NCHARSET:=AL16UTF16}"
  : "${DB_CDB:=1}"
  : "${PDB_NAME:=PDB1}"
  : "${DB_PDB_COUNT:=1}"
  : "${DB_TEMPLATE:=General_Purpose.dbc}"
  : "${DB_TYPE:=MULTIPURPOSE}"
  : "${DB_TOTAL_MEMORY_MB:=2048}"
  : "${DB_ARCHIVELOG:=0}"
  : "${DBCA_INIT_PARAMS:=}"
  : "${DBCA_EXTRA_ARGS:=}"
  : "${INSTALL_RSP_EXTRA_FILE:=}"
  : "${DBCA_PASSWORD_MODE:=stdin}"
  : "${ALLOW_RESTART:=0}"
  : "${DATA_DEST:=/u02/oradata}"
  : "${FRA_DEST:=/u03/fra}"
  : "${FRA_SIZE_GB:=20}"
  : "${LISTENER_NAME:=LISTENER}"
  : "${LISTENER_PORT:=1521}"
  : "${DG_CONFIG_NAME:=dg_cfg}"
  : "${PROTECTION_MODE:=MaxPerformance}"
  : "${REDO_TRANSPORT:=ASYNC}"
  : "${USE_BROKER:=1}"
  : "${RMAN_PARALLELISM:=2}"
  # existing-primary (standby workflow) settings
  : "${DUPLICATE_METHOD:=active}"        # active | backup
  : "${BACKUP_SOURCE:=target}"           # backup method: target = RMAN reads the primary's backup records (metadata only) and finds the pieces
                                         #   at the SAME path on this server (recommended) | location = search BACKUP_LOCATION, no primary connection
  : "${BACKUP_LOCATION:=}"               # backup method: directory (on the standby) holding the RMAN backup pieces
  : "${RMAN_RATE:=}"                     # active method: throttle each channel on the primary, e.g. 50M
  : "${PRIMARY_PORT:=${LISTENER_PORT}}"
  : "${STANDBY_SPFILE:=create}"          # backup method: create = write the parameters and the spfile first, then restore | backup = use the SPFILE inside the backup
  : "${STANDBY_SGA_EXPLICIT:=$([[ -n "${STANDBY_SGA:-}" ]] && echo 1 || echo 0)}"   # 1 when the user set STANDBY_SGA
  : "${STANDBY_SGA:=1G}"                 # memory of the standby instance while it is built (raise it afterwards if needed)
  : "${STANDBY_PGA:=256M}"
  : "${STANDBY_COMPATIBLE:=}"            # only if the primary's compatible differs from the software default
  : "${PRIMARY_SERVICE_NAME:=${PRIMARY_UNIQUE_NAME:-}}"   # service name clients use; differs from db_unique_name when db_domain is set
  : "${PRIMARY_LISTENERS_FILE:=}"        # extra primary listener addresses, one host[:port] per line
  : "${WAIT_FOR_DBA:=1}"                 # 1 = after writing primary_changes_*.sql, ask the DBA to apply them and type Done, then re-audit
                                         #     (needs a terminal; 0 = no pause, the build stops if the primary is not ready)
  : "${BACKUP_STRATEGY:=duplicate}"      # backup method only. duplicate = one RMAN duplicate command (default) |
                                         #   restore = checkpointed: discover/validate the backup, standby control file first, catalog, restore, recover
  : "${PRIMARY_DBID:=}"                  # restore strategy: the DBID (read from the primary audit when empty)
  : "${RESTORE_PARALLELISM:=4}"          # restore strategy: RMAN disk channels
  : "${RESTORE_NEWNAME:=omf}"            # omf = restore into DATA_DEST with Oracle-managed names | none = same paths as the primary
  : "${RESTORE_VALIDATE:=preview}"       # preview = RMAN restore preview | full = also read every piece (restore validate, slow)
  : "${RESTORE_CONTROLFILE_PIECE:=}"     # force this backup piece as the standby control file backup
  : "${STANDBY_WALLET_DIR:=}"            # TDE: folder holding the copied wallet (required when the database or its backups are encrypted)
  : "${RMAN_STALL_MINUTES:=30}"          # restore strategy: stop RMAN when its log does not grow for this long (0 = never)
  : "${RMAN_TIMEOUT_MINUTES:=0}"         # restore strategy: overall RMAN limit (0 = none)
  : "${RESTORE_SQL_TIMEOUT:=600}"        # restore strategy: seconds a SQL*Plus call may take
  : "${RESTORE_CONTROLFILE_TRIES:=40}"    # restore strategy: most backup files tried as a standby control file backup (names only set the order)
  : "${RESET_JOB:=0}"                    # 1 = forget the recorded job states and start the restore workflow over
  : "${STANDBY_PARALLEL:=0}"             # 1 = build the standbys at the same time (default: one at a time, to spare the production primary)
  : "${PRIMARY_CHANGES:=script}"         # script = write primary_changes.sql only | apply = run the safe, online ones
  : "${CONFIRM_PRIMARY_CHANGES:=0}"
  : "${CONFIRM_ACTIVE_DUPLICATE:=0}"     # active method on an existing primary needs an explicit yes
  : "${CHANGE_TICKET:=}"
  : "${REPORT_DIR:=${LOG_DIR:-${DBCTL_HOME}/logs}}"
  : "${VERIFY_TIMEOUT:=300}"
  : "${VERIFY_INTERVAL:=10}"

  : "${MIN_CPU:=2}"
  : "${MIN_MEM_MB:=2048}"
  : "${MIN_SW_GB:=10}"
  : "${MIN_DATA_GB:=20}"
  : "${OS_SUPPORTED_MAJORS:=8 9}"

  : "${MEDIA_DIR:=/stage}"
  : "${DB_ZIP:=LINUX.X64_193000_db_home.zip}"
  : "${MEDIA_URL:=}"
  : "${MEDIA_SHA256:=}"
  : "${MEDIA_PUSH_FROM:=}"
  : "${APPLY_RU_DIR:=}"
  : "${CV_ASSUME_DISTID:=}"
  : "${SET_HOSTNAME:=0}"
  : "${MANAGE_HOSTS:=1}"
  : "${OPEN_FIREWALL:=1}"
  : "${EXTRA_PACKAGES:=}"
  : "${SYSCTL_EXTRA:=}"
  : "${PACKAGES:=bc binutils elfutils-libelf fontconfig glibc-devel ksh libaio libaio-devel libgcc libnsl libstdc++ libxcb libX11 libXau libXi libXrender libXtst make net-tools smartmontools sysstat unzip}"

  : "${CLOUD_PROVIDER:=auto}"
  : "${SSH_PORT:=22}"
  : "${SSH_KEY:=}"
  : "${SSH_JUMP:=}"
  : "${SSH_EXTRA_OPTS:=}"
  : "${SSH_USE_IP:=0}"
  : "${REMOTE_DIR:=dbctl}"
  : "${REMOTE_PARALLEL:=1}"
  : "${SSH_USER:=$(platform_ssh_user "$CLOUD_PROVIDER")}"

  : "${SYSCTL_FILE:=/etc/sysctl.d/99-oracle-dbctl.conf}"
  : "${LIMITS_FILE:=/etc/security/limits.d/99-oracle-dbctl.conf}"
  : "${HOSTS_FILE:=/etc/hosts}"
  : "${ORATAB:=/etc/oratab}"
  : "${FSTAB_FILE:=/etc/fstab}"
  : "${MEMINFO_FILE:=/proc/meminfo}"
  : "${TNS_ADMIN_DIR:=${ORACLE_HOME}/network/admin}"

  if ! declare -p STANDBY_IPS >/dev/null 2>&1; then STANDBY_IPS=(); fi
  if ! declare -p PRIMARY_LISTENERS >/dev/null 2>&1; then PRIMARY_LISTENERS=(); fi
  if ! declare -p MOUNT_SPECS >/dev/null 2>&1; then MOUNT_SPECS=(); fi
  : "${PRIMARY_IP:=}"
}

# --------------------------------------------------------------------------
# Validation
# --------------------------------------------------------------------------
validate_config() {
  local -a err=() tnames=() tips=()
  local need_db=0 u seen e spec
  if [[ "$WORKFLOW" != "install" ]]; then need_db=1; fi

  case "$ORACLE_VERSION" in 19c|26ai) ;; *) err+=("ORACLE_VERSION must be 19c or 26ai (got '${ORACLE_VERSION}')") ;; esac
  case "$DB_EDITION" in EE|SE2) ;; *) err+=("DB_EDITION must be EE or SE2") ;; esac
  [[ "$DB_ARCHIVELOG" =~ ^[01]$ ]] || err+=("DB_ARCHIVELOG must be 0 or 1")
  [[ "$SSH_USE_IP" =~ ^[01]$ ]] || err+=("SSH_USE_IP must be 0 or 1")
  case " ${CLOUD_PROVIDERS} " in
    *" ${CLOUD_PROVIDER} "*) ;;
    *) err+=("CLOUD_PROVIDER must be one of: ${CLOUD_PROVIDERS}") ;;
  esac
  if [[ -n "$DB_NAME" ]] && ! [[ "$DB_NAME" =~ ^[A-Za-z][A-Za-z0-9_]{0,7}$ ]]; then
    err+=("DB_NAME must be 1-8 characters, start with a letter, alphanumeric/underscore")
  fi
  if (( need_db )) && [[ -z "$DB_NAME" ]] && wf_is_dg; then err+=("DB_NAME is required"); fi
  if [[ -n "$DB_UNIQUE_NAME" ]] && ! [[ "$DB_UNIQUE_NAME" =~ ^[A-Za-z][A-Za-z0-9_]{0,29}$ ]]; then
    err+=("invalid DB_UNIQUE_NAME '${DB_UNIQUE_NAME}'")
  fi
  if [[ "$ORACLE_VERSION" == "26ai" && "$DB_CDB" != "1" ]] && (( need_db )); then
    err+=("26ai supports container databases only: set DB_CDB=1")
  fi
  [[ "$DB_PDB_COUNT" =~ ^[0-9]+$ ]] || err+=("DB_PDB_COUNT must be a whole number")
  [[ "$LISTENER_PORT" =~ ^[0-9]+$ ]] || err+=("LISTENER_PORT must be numeric")
  [[ "$FRA_SIZE_GB" =~ ^[0-9]+$ ]] || err+=("FRA_SIZE_GB must be a whole number")
  case "$DBCA_PASSWORD_MODE" in stdin|arg) ;; *) err+=("DBCA_PASSWORD_MODE must be stdin or arg") ;; esac
  for spec in "${MOUNT_SPECS[@]+"${MOUNT_SPECS[@]}"}"; do
    [[ "$spec" =~ ^[^:[:space:]]+:/[^:[:space:]]+(:[a-z0-9]+)?$ ]] \
      || err+=("MOUNT_SPECS entry '${spec}' must look like DEVICE:/mount/point[:fstype]")
  done

  if wf_is_dg; then
    [[ -n "${PRIMARY_HOST:-}" ]] || err+=("PRIMARY_HOST is required")
    [[ -n "${PRIMARY_UNIQUE_NAME:-}" ]] || err+=("PRIMARY_UNIQUE_NAME is required")
    if ! declare -p STANDBY_HOSTS >/dev/null 2>&1 || (( ${#STANDBY_HOSTS[@]} == 0 )); then
      err+=("STANDBY_HOSTS must list at least one standby host")
    else
      if ! declare -p STANDBY_UNIQUE_NAMES >/dev/null 2>&1 || (( ${#STANDBY_UNIQUE_NAMES[@]} != ${#STANDBY_HOSTS[@]} )); then
        err+=("STANDBY_UNIQUE_NAMES must have one entry per STANDBY_HOSTS entry")
      fi
      if (( ${#STANDBY_IPS[@]} != 0 && ${#STANDBY_IPS[@]} != ${#STANDBY_HOSTS[@]} )); then
        err+=("STANDBY_IPS must be empty or have one entry per STANDBY_HOSTS entry")
      fi
    fi
    if declare -p STANDBY_UNIQUE_NAMES >/dev/null 2>&1; then
      seen=" ${PRIMARY_UNIQUE_NAME:-} "
      for u in "${STANDBY_UNIQUE_NAMES[@]}"; do
        if [[ "$seen" == *" $u "* ]]; then err+=("db_unique_name '$u' is duplicated"); fi
        seen+="$u "
        [[ "$u" =~ ^[A-Za-z][A-Za-z0-9_]{0,29}$ ]] || err+=("invalid db_unique_name '$u'")
      done
    fi
    case "$PROTECTION_MODE" in MaxPerformance|MaxAvailability|MaxProtection) ;; *) err+=("PROTECTION_MODE must be MaxPerformance|MaxAvailability|MaxProtection") ;; esac
    case "$REDO_TRANSPORT" in ASYNC|SYNC) ;; *) err+=("REDO_TRANSPORT must be ASYNC or SYNC") ;; esac
    if [[ "$PROTECTION_MODE" != "MaxPerformance" && "$REDO_TRANSPORT" != "SYNC" ]]; then
      err+=("PROTECTION_MODE ${PROTECTION_MODE} requires REDO_TRANSPORT=SYNC")
    fi
    [[ "$DG_CONFIG_NAME" =~ ^[A-Za-z][A-Za-z0-9_]{0,29}$ ]] || err+=("DG_CONFIG_NAME must be alphanumeric/underscore")
    if [[ "$WORKFLOW" == "standby" ]]; then
      case "$DUPLICATE_METHOD" in active|backup) ;; *) err+=("DUPLICATE_METHOD must be active or backup") ;; esac
      case "$BACKUP_STRATEGY" in duplicate|restore) ;; *) err+=("BACKUP_STRATEGY must be duplicate or restore") ;; esac
      if [[ "$BACKUP_STRATEGY" == "restore" && "$DUPLICATE_METHOD" != "backup" ]]; then err+=("BACKUP_STRATEGY=restore needs DUPLICATE_METHOD=backup"); fi
      [[ -z "$PRIMARY_DBID" || "$PRIMARY_DBID" =~ ^[0-9]+$ ]] || err+=("PRIMARY_DBID must be numeric")
      [[ "$RESTORE_PARALLELISM" =~ ^[1-9][0-9]?$ ]] || err+=("RESTORE_PARALLELISM must be 1-99")
      case "$RESTORE_NEWNAME" in omf|none) ;; *) err+=("RESTORE_NEWNAME must be omf or none") ;; esac
      case "$RESTORE_VALIDATE" in preview|full) ;; *) err+=("RESTORE_VALIDATE must be preview or full") ;; esac
      [[ "$RMAN_STALL_MINUTES" =~ ^[0-9]+$ && "$RMAN_TIMEOUT_MINUTES" =~ ^[0-9]+$ && "$RESTORE_SQL_TIMEOUT" =~ ^[0-9]+$ ]] \
        || err+=("RMAN_STALL_MINUTES, RMAN_TIMEOUT_MINUTES and RESTORE_SQL_TIMEOUT must be numbers")
      case "$RESET_JOB" in 0|1) ;; *) err+=("RESET_JOB must be 0 or 1") ;; esac
      [[ "$RESTORE_CONTROLFILE_TRIES" =~ ^[1-9][0-9]*$ ]] || err+=("RESTORE_CONTROLFILE_TRIES must be a positive number")
      case "$BACKUP_SOURCE" in target|location) ;; *) err+=("BACKUP_SOURCE must be target or location") ;; esac
      if [[ "$DUPLICATE_METHOD" == "backup" && "$BACKUP_SOURCE" == "location" && -z "$BACKUP_LOCATION" && "$BACKUP_STRATEGY" != "restore" ]]; then
        err+=("BACKUP_SOURCE=location needs BACKUP_LOCATION (a directory on the standby with the RMAN backup pieces)")
      fi
      if [[ -n "$RMAN_RATE" && ! "$RMAN_RATE" =~ ^[0-9]+[KMGkmg]?$ ]]; then err+=("RMAN_RATE must look like 50M (bytes per second)"); fi
      case "$STANDBY_SPFILE" in create|backup) ;; *) err+=("STANDBY_SPFILE must be create or backup") ;; esac
      [[ "$STANDBY_SGA" =~ ^[0-9]+[KMGkmg]$ && "$STANDBY_PGA" =~ ^[0-9]+[KMGkmg]$ ]] || err+=("STANDBY_SGA and STANDBY_PGA must look like 1G or 512M")
      [[ -z "$STANDBY_COMPATIBLE" || "$STANDBY_COMPATIBLE" =~ ^[0-9]+(\.[0-9]+)*$ ]] || err+=("STANDBY_COMPATIBLE must look like 19.0.0")
      [[ "$PRIMARY_PORT" =~ ^[0-9]+$ ]] || err+=("PRIMARY_PORT must be numeric")
      [[ "$PRIMARY_SERVICE_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || err+=("PRIMARY_SERVICE_NAME may contain letters, digits and . _ - only")
      [[ "$WAIT_FOR_DBA" =~ ^[0-2]$ && "$STANDBY_PARALLEL" =~ ^[01]$ ]] || err+=("WAIT_FOR_DBA must be 0 or 1 and STANDBY_PARALLEL 0 or 1")
      [[ "$SET_HOSTNAME" == "1" ]] && err+=("SET_HOSTNAME=1 is not allowed in the standby workflow: dbctl verifies the host name but never changes it")
      case "$PRIMARY_CHANGES" in script|apply) ;; *) err+=("PRIMARY_CHANGES must be script or apply") ;; esac
      [[ "$CONFIRM_PRIMARY_CHANGES" =~ ^[01]$ && "$CONFIRM_ACTIVE_DUPLICATE" =~ ^[01]$ ]] \
        || err+=("CONFIRM_PRIMARY_CHANGES and CONFIRM_ACTIVE_DUPLICATE must be 0 or 1")
      for spec in "${PRIMARY_LISTENERS[@]+"${PRIMARY_LISTENERS[@]}"}"; do
        [[ "$spec" =~ ^[A-Za-z0-9._-]+(:[0-9]+)?$ ]] || err+=("PRIMARY_LISTENERS entry '${spec}' must look like host or host:port")
      done
      if [[ -n "$PRIMARY_LISTENERS_FILE" && ! -r "$PRIMARY_LISTENERS_FILE" ]]; then
        err+=("PRIMARY_LISTENERS_FILE not readable: ${PRIMARY_LISTENERS_FILE}")
      fi
    fi
  else
    if (( ${#NODE_HOSTS[@]} == 0 )); then err+=("TARGET_HOSTS must list at least one server"); fi
    _arr_copy tips TARGET_IPS
    if (( ${#tips[@]} != 0 && ${#tips[@]} != ${#NODE_HOSTS[@]} )); then
      err+=("TARGET_IPS must be empty or have one entry per TARGET_HOSTS entry")
    fi
    _arr_copy tnames TARGET_DB_NAMES
    local -a tsu=() tsa=()
    _arr_copy tsu TARGET_SSH_USERS; _arr_copy tsa TARGET_SSH_ADDRS
    if (( ${#tsu[@]} != 0 && ${#tsu[@]} != ${#NODE_HOSTS[@]} )); then
      err+=("TARGET_SSH_USERS must be empty or have one entry per TARGET_HOSTS entry")
    fi
    if (( ${#tsa[@]} != 0 && ${#tsa[@]} != ${#NODE_HOSTS[@]} )); then
      err+=("TARGET_SSH_ADDRS must be empty or have one entry per TARGET_HOSTS entry")
    fi
    if (( ${#tnames[@]} != 0 && ${#tnames[@]} != ${#NODE_HOSTS[@]} )); then
      err+=("TARGET_DB_NAMES must be empty or have one entry per TARGET_HOSTS entry")
    fi
    for u in "${tnames[@]+"${tnames[@]}"}"; do
      [[ "$u" =~ ^[A-Za-z][A-Za-z0-9_]{0,7}$ ]] || err+=("TARGET_DB_NAMES entry '${u}' must be 1-8 characters, letters/digits/underscore")
    done
    if [[ "$WORKFLOW" == "create" && -z "$DB_NAME" ]] && (( ${#tnames[@]} == 0 )); then
      err+=("DB_NAME (or TARGET_DB_NAMES) is required for the create workflow")
    fi
  fi
  if (( ${#err[@]} )); then
    for e in "${err[@]}"; do log_error "config: ${e}"; done
    exit 1
  fi
}

finalize_topology() {
  ALL_HOSTS=("${NODE_HOSTS[@]}")
  ALL_IPS=("${NODE_IPS[@]}")
  if [[ "$WORKFLOW" == "standby" ]]; then
    # name resolution and tnsnames need the external primary as well as the standbys
    ALL_HOSTS=("$PRIMARY_HOST" "${NODE_HOSTS[@]}")
    ALL_IPS=("${PRIMARY_IP:-}" "${NODE_IPS[@]}")
    ALL_UNIQUE=("$PRIMARY_UNIQUE_NAME" "${STANDBY_UNIQUE_NAMES[@]}")
  elif [[ "$WORKFLOW" == "dataguard" ]]; then
    ALL_UNIQUE=("$PRIMARY_UNIQUE_NAME" "${STANDBY_UNIQUE_NAMES[@]}")
  else
    ALL_UNIQUE=()
  fi
}

set_node_context() {
  THIS_ROLE="$ROLE"
  THIS_HOST="${NODE_HOSTS[NODE_POS]}"
  THIS_IP="${NODE_IPS[NODE_POS]:-}"
  case "$THIS_ROLE" in
    primary) THIS_INDEX=0; THIS_UNIQUE="$PRIMARY_UNIQUE_NAME" ;;
    standby) THIS_INDEX="$INDEX"; THIS_UNIQUE="${STANDBY_UNIQUE_NAMES[INDEX-1]}" ;;
    *) THIS_INDEX="$INDEX"; THIS_UNIQUE="$DB_UNIQUE_NAME" ;;
  esac
}

# load_config FILE NEEDS_NODE : read config, apply overrides and defaults, validate.
# Order: config file -> workflow -> this server's database name -> per-host file -> --set
#        -> defaults -> validation.
load_config() {
  local f="$1" needs_node="${2:-0}"
  [[ -r "$f" ]] || die "config file not readable: $f"
  _warn_if_writable "$f"
  CONFIG_FILE="$f"
  # shellcheck disable=SC1090
  source "$f"
  infer_workflow
  build_topology
  NODE_POS=-1
  HOST_OVERRIDE_FILE=""
  if (( needs_node )); then
    resolve_node_role
    apply_target_db_name
    apply_host_overrides
  fi
  apply_set_overrides
  apply_defaults
  validate_config
  finalize_topology
  if (( needs_node )); then set_node_context; fi
}

# Steps that run by default for this server.
default_steps() {
  case "$WORKFLOW" in
    install) echo "os_prep,software" ;;
    create) echo "os_prep,software,database" ;;
    standby) echo "os_prep,software,primary_check,standby_db" ;;
    *) if [[ "$THIS_ROLE" == "primary" ]]; then echo "os_prep,software,database,dg_primary"
       else echo "os_prep,software,standby_db"; fi ;;
  esac
}

# Is step $1 valid for this workflow and role? Prints a reason when not.
step_allowed() {
  local s="$1"
  case "$s" in
    os_prep|software) return 0 ;;
    database)
      if [[ "$WORKFLOW" == "install" ]]; then echo "step 'database' needs the create or dataguard workflow"; return 1; fi
      if [[ "$THIS_ROLE" == "standby" ]]; then echo "step 'database' does not run on a standby (standby_db builds it)"; return 1; fi ;;
    dg_primary)
      if [[ "$WORKFLOW" != "dataguard" ]]; then echo "step 'dg_primary' belongs to the dataguard workflow (the standby workflow audits instead: primary_check)"; return 1; fi
      if [[ "$THIS_ROLE" != "primary" ]]; then echo "step 'dg_primary' only runs on the primary"; return 1; fi ;;
    broker|verify)
      if ! wf_is_dg; then echo "step '${s}' belongs to the dataguard or standby workflow"; return 1; fi
      # standby workflow: the primary is not a managed server, so these run from the first standby over Oracle Net
      if [[ "$WORKFLOW" == "dataguard" && "$THIS_ROLE" != "primary" ]]; then echo "step '${s}' only runs on the primary"; return 1; fi
      if [[ "$WORKFLOW" == "standby" && "$THIS_INDEX" != "1" ]]; then echo "step '${s}' runs from the first standby only (--index 1)"; return 1; fi ;;
    primary_check)
      if [[ "$WORKFLOW" != "standby" ]]; then echo "step 'primary_check' belongs to the standby workflow"; return 1; fi
      if [[ "$THIS_ROLE" != "standby" ]]; then echo "step 'primary_check' runs on a standby"; return 1; fi ;;
    standby_db)
      if ! wf_is_dg; then echo "step 'standby_db' belongs to the dataguard or standby workflow"; return 1; fi
      if [[ "$THIS_ROLE" != "standby" ]]; then echo "step 'standby_db' only runs on a standby"; return 1; fi ;;
    *) echo "unknown step '${s}' (valid: ${ALL_STEPS})"; return 1 ;;
  esac
  return 0
}
