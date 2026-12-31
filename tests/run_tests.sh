#!/usr/bin/env bash
# dbctl test suite. Runs the real scripts against mock Oracle/OS binaries (tests/mock/bin).
# No root, no Oracle software and no network are needed.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
T="$(mktemp -d "${TMPDIR:-/tmp}/dbctl-test.XXXXXX")"
mkdir -p "$T/mockbkp"; echo "mock backup piece" >"$T/mockbkp/piece"
export MOCK_BKP_FILE="$T/mockbkp/piece"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tmp"

PASSED=0
FAILED=0
PW='Secr3t-Pass_word'
OUT=""
RC=0

pass() { PASSED=$((PASSED + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$1"; if [[ -n "${2:-}" ]]; then printf '       %s\n' "$2"; fi; }

assert_rc() { # name expected
  if [[ "$RC" == "$2" ]]; then pass "$1"; else fail "$1" "expected rc $2, got $RC"; printf '%s\n' "$OUT" | tail -n 15 | sed 's/^/       | /'; fi
}
assert_has() { # name haystack needle
  if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1" "missing: $3"; fi
}
assert_lacks() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1" "unexpected: $3"; else pass "$1"; fi
}
assert_file_has() { # name file needle
  if [[ -f "$2" ]] && grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1" "$2 lacks: $3"; fi
}
count_in_file() { grep -cF -- "$2" "$1" 2>/dev/null || true; }
assert_count() { # name file needle expected
  local n
  n="$(count_in_file "$2" "$3")"
  if [[ "${n:-0}" == "$4" ]]; then pass "$1"; else fail "$1" "'$3' appeared ${n:-0} times, expected $4"; fi
}

# mkconf NODE [extra config lines...] : fresh sandbox + config for one simulated host
mkconf() {
  local node="$1" n="$T/$1"
  shift
  mkdir -p "$n"/{home,data,fra,base,inv,stage,state,logs,etc,dmi}
  : >"$n/stage/db.zip"
  cat >"$n/os-release" <<'EOF'
ID=ol
VERSION_ID="8.9"
PRETTY_NAME="Oracle Linux Server 8.9"
EOF
  printf 'MemTotal:       8000000 kB\nSwapTotal:      2000000 kB\n' >"$n/meminfo"
  cat >"$n/dbctl.conf" <<EOF
ORACLE_VERSION=19c
ORACLE_BASE=$n/base
ORACLE_HOME=$n/home
INVENTORY_DIR=$n/inv
MEDIA_DIR=$n/stage
DB_ZIP=db.zip
OS_USER=$(id -un)
OINSTALL_GROUP=$(id -gn); DBA_GROUP=$(id -gn); OPER_GROUP=$(id -gn); BACKUPDBA_GROUP=$(id -gn)
DGDBA_GROUP=$(id -gn); KMDBA_GROUP=$(id -gn); RACDBA_GROUP=$(id -gn)
PREINSTALL_PKG=
DB_NAME=ORCL
DATA_DEST=$n/data
FRA_DEST=$n/fra
FRA_SIZE_GB=1
MIN_CPU=2; MIN_MEM_MB=1024; MIN_SW_GB=1; MIN_DATA_GB=1
PRIMARY_HOST=dgp1.example.com
PRIMARY_IP=10.0.0.11
PRIMARY_UNIQUE_NAME=ORCLP
STANDBY_HOSTS=(dgs1.example.com dgs2.example.com)
STANDBY_IPS=(10.0.0.12 10.0.0.13)
STANDBY_UNIQUE_NAMES=(ORCLS1 ORCLS2)
SYSCTL_FILE=$n/etc/sysctl.conf
LIMITS_FILE=$n/etc/limits.conf
HOSTS_FILE=$n/etc/hosts
ORATAB=$n/etc/oratab
MEMINFO_FILE=$n/meminfo
OS_RELEASE_FILE=$n/os-release
DMI_DIR=$n/dmi
VERIFY_TIMEOUT=5
VERIFY_INTERVAL=1
EOF
  local line
  for line in "$@"; do printf '%s\n' "$line" >>"$n/dbctl.conf"; done
  : >"$n/etc/hosts"
}

# dg NODE ARGS... : run dbctl for a simulated node; sets OUT and RC
dg() {
  local node="$1"
  shift
  OUT="$(
    export MOCK_LOG="$T/$node/mock.log" MOCK_STATE="$T/$node/state" MOCK_INVENTORY="$T/$node/inv"
    export DBCTL_ASSUME_ROOT=1 DBCTL_EXTRA_PATH="$HERE/mock/bin" PATH="$HERE/mock/bin:$PATH"
    export DBCTL_NPROC="${NPROC_OVERRIDE:-4}" LOG_DIR="$T/$node/logs" TMPDIR="$T/tmp"
    export DB_SYS_PASSWORD="${PW_OVERRIDE-$PW}"
    "$ROOT/dbctl.sh" "$@" -c "$T/$node/dbctl.conf" 2>&1
  )"
  RC=$?
}

section() { printf '\n%s\n' "$1"; }

# ---------------------------------------------------------------------------
section "static checks"
bad=0
for f in "$ROOT/dbctl.sh" "$ROOT"/lib/*.sh "$HERE/run_tests.sh" "$HERE"/mock/bin/*; do
  bash -n "$f" 2>/dev/null || { bad=1; echo "       syntax error: $f"; }
done
if (( bad == 0 )); then pass "bash -n on every script"; else fail "bash -n on every script"; fi

mkconf cli
OUT="$("$ROOT/dbctl.sh" help 2>&1)"; RC=$?
assert_rc "help exits 0" 0
assert_has "help lists commands" "$OUT" "analyze [--fixup]"
OUT="$("$ROOT/dbctl.sh" version 2>&1)"; RC=$?
assert_has "version prints" "$OUT" "dbctl 2."
dg cli frobnicate
assert_rc "unknown command rejected" 1

# ---------------------------------------------------------------------------
section "configuration validation"
mkconf bad1 'STANDBY_UNIQUE_NAMES=(ONLYONE)'
dg bad1 analyze --role primary
assert_rc "mismatched standby arrays rejected" 1
assert_has "message names the problem" "$OUT" "STANDBY_UNIQUE_NAMES must have one entry"

mkconf bad2 'ORACLE_VERSION=26ai' 'DB_CDB=0'
dg bad2 analyze --role primary
assert_rc "26ai non-CDB rejected" 1
assert_has "message explains CDB rule" "$OUT" "26ai supports container databases only"

mkconf bad3 'PROTECTION_MODE=MaxAvailability' 'REDO_TRANSPORT=ASYNC'
dg bad3 analyze --role primary
assert_rc "MaxAvailability with ASYNC rejected" 1

mkconf bad4 'DB_NAME=TOOLONGNAME1'
dg bad4 analyze --role primary
assert_rc "over-long DB_NAME rejected" 1

# ---------------------------------------------------------------------------
section "analyze mode"
mkconf an
dg an analyze --role primary
assert_rc "analyze passes on a healthy host" 0
assert_has "analyze prints cpu check" "$OUT" "PASS  cpu"
assert_has "analyze detects OEL" "$OUT" "Oracle Linux Server 8.9 (oel"
assert_lacks "analyze changes nothing" "$(cat "$T/an/mock.log" 2>/dev/null)" "groupadd"
[[ ! -e "$T/an/etc/sysctl.conf" ]] && pass "analyze wrote no files" || fail "analyze wrote no files"

NPROC_OVERRIDE=1 dg an analyze --role primary
assert_rc "analyze fails when CPUs below minimum" 2
assert_has "failure is reported" "$OUT" "FAIL  cpu"

mkconf an2
printf 'MemTotal:       512000 kB\nSwapTotal:      0 kB\n' >"$T/an2/meminfo"
dg an2 analyze --role standby --index 2
assert_rc "analyze fails on low memory" 2
assert_has "memory failure reported" "$OUT" "FAIL  memory"

mkconf an3
rm -f "$T/an3/stage/db.zip"
dg an3 analyze --role primary
assert_rc "analyze fails when media is missing" 2
assert_has "media failure reported" "$OUT" "FAIL  media"

printf 'sys_vendor\n' >/dev/null
echo "Amazon EC2" >"$T/an/dmi/sys_vendor"
dg an analyze --role primary
assert_has "cloud provider detected (aws)" "$OUT" "running on aws"

mkconf fx
dg fx analyze --role primary --fixup
assert_rc "analyze --fixup succeeds" 0
assert_has "fixup says it changes the OS" "$OUT" "this CHANGES the operating system"
assert_has "fixup says it installs no Oracle software" "$OUT" "does NOT create a database"
assert_lacks "plain analyze has no fixup notice" "$(dg an analyze --role primary; echo "$OUT")" "this CHANGES the operating system"
assert_file_has "fixup wrote sysctl file" "$T/fx/etc/sysctl.conf" "fs.aio-max-nr = 1048576"
assert_file_has "fixup wrote limits file" "$T/fx/etc/limits.conf" "hard nofile 65536"
assert_file_has "fixup added hosts entry" "$T/fx/etc/hosts" "10.0.0.12 dgs1.example.com dgs1"
assert_file_has "fixup installed packages" "$T/fx/mock.log" "dnf install -y"
[[ -d "$T/fx/home" && -d "$T/fx/data" ]] && pass "fixup created directories" || fail "fixup created directories"

# ---------------------------------------------------------------------------
section "dry-run"
mkconf dry 'OS_USER=dgtest_nouser'
dg dry deploy --role primary --dry-run --skip-preflight
assert_rc "dry-run deploy exits 0" 0
assert_has "dry-run shows useradd" "$OUT" "useradd -u 54321"
assert_has "dry-run shows dbca" "$OUT" "dbca -silent -createDatabase"
assert_lacks "dry-run never leaks the password" "$OUT" "$PW"
# read-only queries (rpm -q, getent...) may run in dry-run; nothing that changes the system may
if [[ ! -e "$T/dry/etc/sysctl.conf" ]] && ! grep -Eq '^(useradd|groupadd|usermod|sysctl|install|dbca|rman|unzip|dnf install|yum install|firewall-cmd --permanent|lsnrctl start|SQL\||RMAN\|)' "$T/dry/mock.log" 2>/dev/null; then
  pass "dry-run executed nothing"
else
  fail "dry-run executed nothing" "$(grep -E '^(useradd|groupadd|install|dbca|rman|SQL)' "$T/dry/mock.log" 2>/dev/null | head -3)"
fi
assert_lacks "empty PREINSTALL_PKG disables the preinstall package" "$(cat "$T/dry/mock.log" 2>/dev/null)" "oracle-database-preinstall"

dg dry deploy --role standby --index 2 --steps standby_db --dry-run --skip-preflight
assert_rc "dry-run standby 2 exits 0" 0
assert_has "rman script targets standby 2" "$OUT" "set db_unique_name='ORCLS2'"
assert_has "rman script hides password" "$OUT" 'sys/"<hidden>"@ORCLP'
assert_lacks "no password in dry-run output" "$OUT" "$PW"

# ---------------------------------------------------------------------------
section "deploy: primary"
mkconf prim
dg prim deploy --role primary
assert_rc "primary deploy succeeds" 0
M="$T/prim/mock.log"
assert_file_has "binaries unzipped" "$M" "unzip -q -o $T/prim/stage/db.zip"
assert_file_has "silent install used a response file" "$M" "runInstaller -silent -ignorePrereqFailure"
assert_file_has "response file rendered" "$M" "RSP| oracle.install.option=INSTALL_DB_SWONLY"
assert_file_has "response file has ORACLE_HOME" "$M" "RSP| ORACLE_HOME=$T/prim/home"
assert_file_has "root.sh executed" "$M" "root.sh ran"
assert_file_has "dbca silent create" "$M" "-gdbName ORCL"
assert_file_has "unique name passed to dbca" "$M" "db_unique_name=ORCLP"
assert_file_has "passwords sent on stdin, not args" "$M" "dbca stdin-lines=3"
assert_file_has "archivelog enabled" "$M" "alter database archivelog;"
assert_file_has "force logging enabled" "$M" "alter database force logging;"
assert_file_has "flashback enabled" "$M" "alter database flashback on;"
assert_file_has "standby redo logs added" "$M" "add standby logfile thread 1"
assert_file_has "DG_CONFIG covers all databases" "$M" "DG_CONFIG=(ORCLP,ORCLS1,ORCLS2)"
assert_file_has "dest_2 ships to standby 1" "$M" "log_archive_dest_2='SERVICE=ORCLS1 ASYNC"
assert_file_has "dest_3 ships to standby 2" "$M" "log_archive_dest_3='SERVICE=ORCLS2 ASYNC"
assert_file_has "fal_server lists standbys" "$M" "fal_server='ORCLS1,ORCLS2'"
assert_file_has "broker enabled" "$M" "dg_broker_start=TRUE"
assert_file_has "listener has static DGMGRL service" "$T/prim/home/network/admin/listener.ora" "ORCLP_DGMGRL"
assert_file_has "listener host" "$T/prim/home/network/admin/listener.ora" "HOST = dgp1.example.com"
assert_file_has "tnsnames has primary" "$T/prim/home/network/admin/tnsnames.ora" "ORCLP ="
assert_file_has "tnsnames has standby 2" "$T/prim/home/network/admin/tnsnames.ora" "HOST = dgs2.example.com"
assert_file_has "listener started" "$M" "lsnrctl start LISTENER"
assert_has "post-checks ran" "$OUT" "PASS  instance"
assert_lacks "password absent from console output" "$OUT" "$PW"
if grep -rqF -- "$PW" "$T/prim" 2>/dev/null; then fail "password absent from logs, mock calls and rendered files"; else pass "password absent from logs, mock calls and rendered files"; fi

section "deploy: primary is idempotent"
dg prim deploy --role primary
assert_rc "second run succeeds" 0
assert_has "install skipped" "$OUT" "already installed and configured"
assert_has "dbca skipped" "$OUT" "already exists; skipping dbca"
assert_count "dbca ran exactly once" "$M" "dbca -silent" 1
assert_count "runInstaller ran exactly once" "$M" "runInstaller -silent" 1
assert_count "archivelog statement ran exactly once" "$M" "alter database archivelog;" 1
assert_has "unchanged config files detected" "$OUT" "unchanged:"

# ---------------------------------------------------------------------------
section "deploy: standby"
mkconf stby
dg stby deploy --role standby --index 1 --steps os_prep,software,standby_db --skip-preflight
assert_rc "standby without password file fails clearly" 1
assert_has "message tells what to do" "$OUT" "pass --pwfile"

echo "fake-password-file" >"$T/orapw_src"
dg stby deploy --role standby --index 1 --pwfile "$T/orapw_src"
assert_rc "standby deploy succeeds" 0
M="$T/stby/mock.log"
assert_file_has "password file placed" "$T/stby/home/dbs/orapwORCL" "fake-password-file"
assert_file_has "aux pfile written" "$T/stby/home/dbs/initORCL.ora" "db_unique_name='ORCLS1'"
assert_file_has "aux instance started nomount" "$M" "startup force nomount"
assert_file_has "rman duplicate for standby" "$M" "duplicate target database for standby from active database dorecover"
assert_file_has "rman targets primary alias" "$M" 'RMAN| connect target sys/"***"@ORCLP'
assert_file_has "rman auxiliary is this standby" "$M" 'RMAN| connect auxiliary sys/"***"@ORCLS1'
assert_file_has "standby unique name set" "$M" "set db_unique_name='ORCLS1'"
assert_file_has "standby gets its own control files" "$M" "set control_files='$T/stby/data/ORCLS1/control01.ctl','$T/stby/fra/ORCLS1/control02.ctl'"
assert_file_has "standby gets its own audit dir" "$M" "set audit_file_dest='$T/stby/base/admin/ORCLS1/adump'"
assert_file_has "standby control-file dir created" "$M" "install -d"
[[ -d "$T/stby/data/ORCLS1" && -d "$T/stby/fra/ORCLS1" && -d "$T/stby/base/admin/ORCLS1/adump" ]] && pass "standby directories exist" || fail "standby directories exist"
assert_file_has "standby redo logs ensured on the standby" "$M" "add standby logfile thread 1"
assert_file_has "standby dest_2 ships redo back to the primary" "$M" "set log_archive_dest_2='SERVICE=ORCLP ASYNC VALID_FOR=(ONLINE_LOGFILES,PRIMARY_ROLE) DB_UNIQUE_NAME=ORCLP'"
assert_file_has "standby dest_state_2 enabled" "$M" "set log_archive_dest_state_2='ENABLE'"
assert_file_has "stale dest_3 cleared" "$M" "set log_archive_dest_3=''"
assert_count "dest_2 is not cleared on the standby" "$M" "set log_archive_dest_2=''" 0
assert_file_has "dest_2 repaired in the live standby when empty" "$M" "alter system set log_archive_dest_2='SERVICE=ORCLP ASYNC"
assert_file_has "managed recovery started on the standby (broker on)" "$M" "alter database recover managed standby database using current logfile disconnect from session;"
assert_has "MRP confirmed running" "$OUT" "managed recovery (MRP) is running"
assert_file_has "fal_server points at peers" "$M" "set fal_server='ORCLP,ORCLS2'"
assert_file_has "parallel channels allocated" "$M" "allocate auxiliary channel a2"
assert_file_has "oratab updated" "$T/stby/etc/oratab" "ORCL:"
assert_has "role verified" "$OUT" "PHYSICAL STANDBY"
if grep -rqF -- "$PW" "$T/stby" 2>/dev/null; then fail "standby: password absent from logs and mock calls"; else pass "standby: password absent from logs and mock calls"; fi

dg stby deploy --role standby --index 1 --steps standby_db --skip-preflight
assert_rc "standby re-run succeeds" 0
assert_has "re-run sees MRP already running" "$OUT" "managed recovery (MRP) already running"
assert_has "re-run keeps dest_2" "$OUT" "log_archive_dest_2 already set"
assert_count "MRP started exactly once" "$M" "recover managed standby" 1
assert_count "rman duplicate ran exactly once" "$M" "duplicate target database" 1

dg stby deploy --role primary --steps standby_db --skip-preflight
assert_rc "standby step refuses to run on a primary" 1

# ---------------------------------------------------------------------------
section "broker and verify"
dg prim deploy --role primary --steps broker,verify --skip-preflight
assert_rc "broker + verify succeed" 0
M="$T/prim/mock.log"
assert_file_has "configuration created" "$M" "create configuration 'dg_cfg' as primary database is 'ORCLP'"
assert_file_has "standby 1 added" "$M" "add database 'ORCLS1' as connect identifier is ORCLS1 maintained as physical;"
assert_file_has "standby 2 added" "$M" "add database 'ORCLS2' as connect identifier is ORCLS2 maintained as physical;"
assert_file_has "transport mode set" "$M" "LogXptMode='ASYNC'"
assert_file_has "protection mode set" "$M" "protection mode as MaxPerformance"
assert_file_has "configuration enabled" "$M" "enable configuration;"
assert_file_has "apply switched on for standby 1" "$M" "edit database 'ORCLS1' set state='apply-on';"
assert_file_has "apply switched on for standby 2" "$M" "edit database 'ORCLS2' set state='apply-on';"
assert_has "broker health checked" "$OUT" "PASS  broker"
assert_has "standby 1 MRP checked" "$OUT" "PASS  mrp-ORCLS1"
assert_has "standby 1 apply checked" "$OUT" "PASS  apply-ORCLS1"
assert_has "standby 2 apply checked" "$OUT" "PASS  apply-ORCLS2"

MOCK_APPLIED=3 dg prim verify
assert_rc "verify fails when a standby is behind" 2
assert_has "the lag is reported" "$OUT" "applied 3 < primary 42"
assert_has "diagnosis names the destination" "$OUT" "diagnosis for ORCLS1"
assert_has "diagnosis shows apply is running" "$OUT" "apply is running"
MOCK_APPLIED=3 MOCK_DEST_ERROR=ORA-12541 dg prim verify
assert_has "a transport error is called out" "$OUT" "PRIMARY cannot ship redo"
MOCK_APPLIED=3 MOCK_GAP=2 dg prim verify
assert_has "an archive gap is called out" "$OUT" "archive gap"

dg prim deploy --role primary --steps broker --skip-preflight
assert_rc "broker re-run succeeds" 0
assert_count "configuration created exactly once" "$M" "create configuration" 1
assert_has "existing standbys recognised" "$OUT" "already in configuration"

dg prim verify
assert_rc "verify command works" 0

# ---------------------------------------------------------------------------
section "remote orchestration (dry-run)"
mkconf rem 'SSH_USER=ops' 'SSH_KEY=/keys/id_ed25519'
dg rem remote deploy --dry-run
assert_rc "remote deploy dry-run exits 0" 0
assert_lacks "password never on a command line" "$OUT" "$PW"
l1="$(grep -n -- '--role primary --index 1 --workflow dataguard --steps os_prep,software' <<<"$OUT" | head -n1 | cut -d: -f1)"
l2="$(grep -n -- '--steps database,dg_primary' <<<"$OUT" | head -n1 | cut -d: -f1)"
l3="$(grep -n -- '--role standby --index 1 --workflow dataguard --steps standby_db' <<<"$OUT" | head -n1 | cut -d: -f1)"
l4="$(grep -n -- '--role standby --index 2 --workflow dataguard --steps standby_db' <<<"$OUT" | head -n1 | cut -d: -f1)"
l5="$(grep -n -- '--steps broker,verify' <<<"$OUT" | head -n1 | cut -d: -f1)"
if [[ -n "$l1" && -n "$l2" && -n "$l3" && -n "$l4" && -n "$l5" ]] && (( l1 < l2 && l2 < l3 && l3 < l4 && l4 < l5 )); then
  pass "phases run in order: software, primary, standby 1, standby 2, broker"
else
  fail "phases run in order" "line numbers: $l1 $l2 $l3 $l4 $l5"
fi
assert_has "non-root SSH user gets sudo" "$OUT" "ops@dgp1.example.com sudo -n bash -c"
assert_has "ssh key passed" "$OUT" "-i /keys/id_ed25519"
assert_has "password read from stdin remotely" "$OUT" "IFS= read -r DB_SYS_PASSWORD"

dg rem remote bogus
assert_rc "remote rejects unknown sub-command" 1

# ---------------------------------------------------------------------------
section "robustness"
PW_OVERRIDE='bad"password1' dg prim deploy --role primary --steps primary_db --skip-preflight
assert_rc "password with a double quote rejected" 1

PW_OVERRIDE='' dg prim deploy --role primary --steps primary_db --skip-preflight
assert_rc "missing password rejected outside dry-run" 1
assert_has "message names the variable" "$OUT" "DB_SYS_PASSWORD is not set"

dg prim deploy --role primary --steps nonsense --skip-preflight
assert_rc "unknown step rejected" 1

dg prim deploy --role standby --index 9 --dry-run --skip-preflight
assert_rc "out-of-range standby index rejected" 1

printf 'x=@@NOT_DEFINED_ANYWHERE@@\n' >"$T/bad.tpl"
OUT="$( ( export TMPDIR="$T/tmp"; export DBCTL_HOME="$ROOT"; source "$ROOT/lib/common.sh"; render_template "$T/bad.tpl" "$T/bad.out" ) 2>&1 )"; RC=$?
assert_rc "template with unset variable fails" 1
assert_has "template error names the variable" "$OUT" "NOT_DEFINED_ANYWHERE"

lf="$(ls "$T"/prim/logs/*deploy_primary.log 2>/dev/null | head -n1)"
if [[ -n "$lf" && "$(stat -c '%a' "$lf")" == "600" ]]; then pass "log files are mode 600"; else fail "log files are mode 600"; fi

# ---------------------------------------------------------------------------
# New in dbctl: workflows, overrides, init, cloud platforms, SSH options, volumes, media download
# ---------------------------------------------------------------------------
# mkwf NODE WORKFLOW [extra config lines...] : sandbox for the install / create workflows
mkwf() {
  local node="$1" wf="$2" c
  shift 2
  mkconf "$node"
  c="$T/$node/dbctl.conf"
  grep -vE '^(PRIMARY_|STANDBY_)' "$c" >"$c.new"
  { printf 'WORKFLOW=%s\nTARGET_HOSTS=(srv1.example.com srv2.example.com)\nTARGET_IPS=(10.0.1.11 10.0.1.12)\n' "$wf"
    cat "$c.new"; printf '%s\n' "$@"; } >"$c"
  rm -f "$c.new"
}
# setdmi NODE VENDOR PRODUCT ASSET_TAG : fake the hardware identifiers a cloud VM exposes
setdmi() {
  local d="$T/$1/dmi"
  mkdir -p "$d"
  printf '%s\n' "$2" >"$d/sys_vendor"; printf '%s\n' "$3" >"$d/product_name"; printf '%s\n' "$4" >"$d/chassis_asset_tag"
}

section "workflow: install (one or many servers)"
mkwf inst install
dg inst deploy --role standalone --index 2 --skip-preflight
assert_rc "install workflow deploys a server" 0
M="$T/inst/mock.log"
assert_has "output names the workflow" "$OUT" "workflow install"
assert_has "the second server was selected" "$OUT" "srv2.example.com"
assert_file_has "software unzipped" "$M" "unzip -q -o"
assert_file_has "installer ran" "$M" "runInstaller -silent"
assert_lacks "no database is created" "$(cat "$M")" "dbca"
assert_lacks "no SQL is run" "$(cat "$M")" "SQL|"
assert_lacks "no database password needed or leaked" "$OUT" "$PW"
dg inst deploy --role standalone --index 1 --steps database --skip-preflight
assert_rc "database step refused by the install workflow" 1
assert_has "reason is given" "$OUT" "needs the create or dataguard workflow"
dg inst deploy --role primary --skip-preflight
assert_rc "dataguard role refused by the install workflow" 1
assert_has "role mismatch explained" "$OUT" "belongs to the dataguard workflow"
dg inst deploy --role standalone --index 5 --skip-preflight
assert_rc "server index out of range rejected" 1
dg inst analyze --role standalone --index 1
assert_lacks "install analysis skips database storage checks" "$OUT" "disk-datafiles"
PW_OVERRIDE='' dg inst remote deploy --dry-run
assert_rc "remote install dry-run needs no password" 0
n="$(grep -c -- '--role standalone --index [12] --workflow install' <<<"$OUT")"
if [[ "$n" == "2" ]]; then pass "remote install targets both servers"; else fail "remote install targets both servers" "found $n"; fi
assert_lacks "remote install has no Data Guard steps" "$OUT" "dg_primary"
dg inst install --dry-run
assert_rc "install shortcut command works" 0
assert_has "shortcut runs the remote workflow" "$OUT" "workflow install: 2 server(s)"

section "workflow: create (install + database)"
mkwf crt create 'DB_NAME=SALES' 'TARGET_DB_NAMES=(SALES HR)'
dg crt deploy --role standalone --index 1
assert_rc "create workflow deploys a server" 0
M="$T/crt/mock.log"
assert_file_has "dbca creates the database" "$M" "-gdbName SALES"
assert_file_has "unique name defaults to the database name" "$M" "db_unique_name=SALES"
assert_lacks "no Data Guard parameters" "$(cat "$M")" "log_archive_config"
assert_lacks "ARCHIVELOG is not forced on by default" "$(cat "$M")" "alter database archivelog"
assert_has "post-checks ran" "$OUT" "PASS  instance"
dg crt deploy --role standalone --index 1
assert_rc "create is idempotent" 0
assert_count "dbca ran exactly once" "$M" "dbca -silent" 1
dg crt deploy --role standalone --index 2 --skip-preflight
assert_rc "second server of the same config" 0
assert_file_has "each server gets its own database name" "$M" "-gdbName HR"

mkwf crt3 create 'DB_NAME=ORCL'
dg crt3 deploy --role standalone --index 1 --skip-preflight --set DB_ARCHIVELOG=1 \
   --set DBCA_INIT_PARAMS=open_cursors=500,processes=600 --set DB_TOTAL_MEMORY_MB=4096
assert_rc "create with --set overrides" 0
M="$T/crt3/mock.log"
assert_file_has "--set memory reached dbca" "$M" "-totalMemory 4096"
assert_file_has "--set init parameters reached dbca" "$M" "open_cursors=500,processes=600"
assert_file_has "--set ARCHIVELOG enabled it" "$M" "alter database archivelog;"
dg crt3 analyze --role standalone --set DB_SYS_PASSWORD=x
assert_rc "--set refuses passwords" 1
dg crt3 analyze --role standalone --set WORKFLOW=install
assert_rc "--set refuses WORKFLOW" 1
dg crt3 analyze --role standalone --set PATH=/x
assert_rc "--set refuses PATH" 1
dg crt3 analyze --role standalone --set lowercase=1
assert_rc "--set needs an upper-case key" 1

mkwf crt4 create 'TARGET_DB_NAMES=(AAA BBB)'
mkdir -p "$T/crt4/hosts.d"
printf 'DB_TOTAL_MEMORY_MB=3072\n' >"$T/crt4/hosts.d/srv2.conf"
export HOST_CONF_DIR="$T/crt4/hosts.d"
dg crt4 deploy --role standalone --index 1 --skip-preflight
assert_rc "server 1 without an override file" 0
assert_has "no override file for server 1" "$(grep -c 'per-host overrides' <<<"$OUT")" "0"
dg crt4 deploy --role standalone --index 2 --skip-preflight
assert_rc "server 2 with an override file" 0
assert_has "override file is reported" "$OUT" "per-host overrides from"
M="$T/crt4/mock.log"
assert_file_has "override applied to server 2" "$M" "-gdbName BBB -sid BBB"
assert_file_has "server 2 memory overridden" "$M" "-totalMemory 3072"
assert_file_has "server 1 keeps the default memory" "$M" "-gdbName AAA -sid AAA"
dg crt4 config show --role standalone --index 2
assert_rc "config show works" 0
assert_has "config show lists the override" "$OUT" "DB_TOTAL_MEMORY_MB: 3072"
unset HOST_CONF_DIR
dg crt remote deploy --dry-run --set 'DBCA_EXTRA_ARGS=-dbOptions JSERVER:false'
assert_rc "remote create dry-run" 0
assert_has "overrides are forwarded to every server" "$OUT" 'DBCA_EXTRA_ARGS=-dbOptions\ JSERVER:false'
assert_lacks "remote create keeps the password off the command line" "$OUT" "$PW"

section "workflow: dataguard keeps working"
dg dry deploy --role primary --steps primary_db --dry-run --skip-preflight
assert_rc "legacy step name primary_db still accepted" 0
assert_has "it expands to database creation" "$OUT" "dbca -silent -createDatabase"
assert_has "and to Data Guard preparation" "$OUT" "log_archive_config"
dg dry deploy --role standalone --dry-run --skip-preflight
assert_rc "standalone role refused in dataguard" 1

section "init, workflows and the example configs"
OUT="$("$ROOT/dbctl.sh" workflows 2>&1)"; RC=$?
assert_rc "workflows command" 0
assert_has "workflows lists install" "$OUT" "install"
assert_has "workflows lists create" "$OUT" "create"
assert_has "workflows lists dataguard" "$OUT" "dataguard"
OUT="$("$ROOT/dbctl.sh" init --workflow install -o "$T/init1.conf" 2>&1)"; RC=$?
assert_rc "init writes a starter config" 0
assert_file_has "starter config has the workflow" "$T/init1.conf" "WORKFLOW=install"
if [[ "$(stat -c '%a' "$T/init1.conf")" == "600" ]]; then pass "starter config is mode 600"; else fail "starter config is mode 600"; fi
OUT="$("$ROOT/dbctl.sh" init --workflow install -o "$T/init1.conf" 2>&1)"; RC=$?
assert_rc "init will not overwrite" 1
OUT="$("$ROOT/dbctl.sh" init --workflow install -o "$T/init1.conf" --force 2>&1)"; RC=$?
assert_rc "init --force overwrites" 0
OUT="$("$ROOT/dbctl.sh" init --workflow create --cloud oci -o "$T/init2.conf" 2>&1)"; RC=$?
assert_rc "init --cloud oci" 0
assert_file_has "oci default SSH user" "$T/init2.conf" "SSH_USER=opc"
assert_file_has "oci platform set" "$T/init2.conf" "CLOUD_PROVIDER=oci"
OUT="$("$ROOT/dbctl.sh" init --workflow dataguard --cloud aws -o "$T/init3.conf" 2>&1)"; RC=$?
assert_file_has "aws default SSH user" "$T/init3.conf" "SSH_USER=ec2-user"
OUT="$("$ROOT/dbctl.sh" init --workflow bogus -o "$T/init4.conf" 2>&1)"; RC=$?
assert_rc "init rejects an unknown workflow" 1
OUT="$("$ROOT/dbctl.sh" init --workflow install --cloud nowhere -o "$T/init5.conf" 2>&1)"; RC=$?
assert_rc "init rejects an unknown cloud" 1
for wf in install create dataguard; do
  if [[ "$wf" == dataguard ]]; then r="primary"; else r="standalone"; fi
  OUT="$("$ROOT/dbctl.sh" config show -c "$ROOT/conf/examples/$wf.conf" --role "$r" 2>&1)"; RC=$?
  assert_rc "example config '$wf' loads" 0
done
OUT="$("$ROOT/dbctl.sh" config get ORACLE_VERSION -c "$ROOT/conf/examples/install.conf" --role standalone 2>&1)"; RC=$?
assert_has "config get prints a setting" "$OUT" "19c"
OUT="$("$ROOT/dbctl.sh" config get DB_SYS_PASSWORD -c "$ROOT/conf/examples/install.conf" --role standalone 2>&1)"; RC=$?
assert_rc "config get refuses passwords" 1

section "cloud platforms"
declare -A want=( [oci]="running on oci" [aws]="running on aws" [azure]="running on azure" [gcp]="running on gcp"
                  [alibaba]="running on alibaba" [openstack]="running on openstack" [vmware]="VMware virtual machine" [bare]="on-premises / other" )
setdmi inst "QEMU" "Standard PC" "OracleCloud.com";                         dg inst analyze --role standalone; assert_has "detects OCI" "$OUT" "${want[oci]}"
setdmi inst "Amazon EC2" "m5.large" "";                                     dg inst analyze --role standalone; assert_has "detects AWS" "$OUT" "${want[aws]}"
setdmi inst "Microsoft Corporation" "Virtual Machine" "7783-7084-3265-9085-8269-3286-77"
dg inst analyze --role standalone; assert_has "detects Azure" "$OUT" "${want[azure]}"
setdmi inst "Google" "Google Compute Engine" "";                            dg inst analyze --role standalone; assert_has "detects GCP" "$OUT" "${want[gcp]}"
setdmi inst "Alibaba Cloud" "Alibaba Cloud ECS" "";                         dg inst analyze --role standalone; assert_has "detects Alibaba Cloud" "$OUT" "${want[alibaba]}"
setdmi inst "OpenStack Foundation" "OpenStack Nova" "";                     dg inst analyze --role standalone; assert_has "detects OpenStack" "$OUT" "${want[openstack]}"
setdmi inst "VMware, Inc." "VMware Virtual Platform" "";                    dg inst analyze --role standalone; assert_has "detects VMware" "$OUT" "${want[vmware]}"
setdmi inst "Dell Inc." "PowerEdge R640" "";                                dg inst analyze --role standalone; assert_has "bare metal is on-premises" "$OUT" "${want[bare]}"
setdmi inst "Microsoft Corporation" "Virtual Machine" "";                   dg inst analyze --role standalone
assert_lacks "on-premises Hyper-V is not mistaken for Azure" "$OUT" "running on azure"
setdmi inst "QEMU" "Standard PC" "OracleCloud.com"
dg inst analyze --role standalone --set CLOUD_PROVIDER=gcp
assert_has "an explicit CLOUD_PROVIDER wins" "$OUT" "running on gcp"
assert_has "a mismatch is flagged" "$OUT" "WARN  platform-override"
dg inst analyze --role standalone --set CLOUD_PROVIDER=nowhere
assert_rc "unknown CLOUD_PROVIDER rejected" 1
mkconf cl
setdmi cl "Google" "Google Compute Engine" ""
dg cl analyze --role primary
assert_has "dataguard analysis gives the GCP firewall hint" "$OUT" "VPC firewall rule"

section "SSH across clouds"
mkwf ssh1 create 'CLOUD_PROVIDER=oci' 'SSH_USE_IP=1' 'SSH_JUMP=opc@bastion.example.com' 'TARGET_SSH_USERS=(opc ec2-user)'
dg ssh1 remote deploy --dry-run
assert_rc "mixed-cloud remote dry-run" 0
assert_has "jump host used" "$OUT" "-J opc@bastion.example.com"
assert_has "IP address used with SSH_USE_IP" "$OUT" "opc@10.0.1.11"
assert_has "a different user per server" "$OUT" "ec2-user@10.0.1.12"
assert_has "non-root users get sudo" "$OUT" "sudo -n bash -c"
mkwf ssh2 install 'CLOUD_PROVIDER=aws'
dg ssh2 remote deploy --dry-run
assert_has "the SSH user defaults from the platform" "$OUT" "ec2-user@srv1.example.com"
mkwf ssh3 install 'SSH_USER=root' 'TARGET_SSH_ADDRS=(203.0.113.11 203.0.113.12)'
dg ssh3 remote deploy --dry-run
assert_has "explicit SSH address used" "$OUT" "root@203.0.113.11"
assert_lacks "root needs no sudo" "$OUT" "sudo -n"
mkwf ssh4 install "MEDIA_PUSH_FROM=$T/ssh4/stage/{zip}"
dg ssh4 remote deploy --dry-run
assert_has "media upload planned" "$OUT" "upload $T/ssh4/stage/db.zip"
mkwf bad1 install 'TARGET_SSH_USERS=(opc)'
dg bad1 remote deploy --dry-run
assert_rc "SSH users must match the server list" 1
assert_has "message names the setting" "$OUT" "TARGET_SSH_USERS"
mkwf bad2 install 'TARGET_HOSTS=()'
dg bad2 remote deploy --dry-run
assert_rc "an empty server list is rejected" 1
mkwf bad3 create 'DB_NAME=' 'TARGET_DB_NAMES=()'
dg bad3 remote deploy --dry-run
assert_rc "create needs a database name" 1
dg bad3 deploy --workflow bogus --role standalone
assert_rc "unknown workflow rejected" 1

section "data volumes and media download"
mkwf mnt create "MOUNT_SPECS=(\"/dev/dbctl-test-nodev:$T/mnt/u02:xfs\")" "DATA_DEST=$T/mnt/u02/oradata" "FRA_DEST=$T/mnt/u02/fra"
dg mnt deploy --role standalone --index 1 --steps os_prep --dry-run --skip-preflight
assert_rc "volume setup dry-run" 0
assert_has "an empty volume would be formatted" "$OUT" "mkfs.xfs -q /dev/dbctl-test-nodev"
assert_has "fstab entry planned" "$OUT" "adding $T/mnt/u02 to"
dg mnt analyze --role standalone
assert_rc "a missing volume device fails the check" 2
assert_has "the failure names the device" "$OUT" "device /dev/dbctl-test-nodev not found"
mkwf mnt2 create 'MOUNT_SPECS=("bad")'
dg mnt2 analyze --role standalone
assert_rc "malformed MOUNT_SPECS rejected" 1

mkwf med install 'MEDIA_URL=https://store.example.com/p/SECRETTOKEN/o/{zip}' "MEDIA_SHA256=$(printf mockzipcontent | sha256sum | cut -d' ' -f1)"
rm -f "$T/med/stage/db.zip"
dg med deploy --role standalone --index 1 --skip-preflight
assert_rc "install downloads the media when it is missing" 0
assert_file_has "the {zip} placeholder is expanded" "$T/med/mock.log" "CURL| url = \"https://store.example.com/p/SECRETTOKEN/o/db.zip\""
assert_has "checksum verified" "$OUT" "checksum verified"
[[ -f "$T/med/stage/db.zip" ]] && pass "downloaded file moved into place" || fail "downloaded file moved into place"
assert_lacks "the secret URL token is not printed" "$OUT" "SECRETTOKEN"
if grep -rqF SECRETTOKEN "$T/med/logs" 2>/dev/null; then fail "the secret URL token is not in the logs"; else pass "the secret URL token is not in the logs"; fi
if grep -F 'curl ' "$T/med/mock.log" | grep -qF SECRETTOKEN; then fail "the URL never appears in curl's arguments"; else pass "the URL never appears in curl's arguments"; fi
mkwf med2 install 'MEDIA_URL=https://store.example.com/o/{zip}' 'MEDIA_SHA256=0000000000000000000000000000000000000000000000000000000000000000'
rm -f "$T/med2/stage/db.zip"
dg med2 deploy --role standalone --index 1 --skip-preflight
assert_rc "a checksum mismatch stops the install" 1
assert_has "mismatch is reported" "$OUT" "checksum mismatch"
[[ ! -f "$T/med2/stage/db.zip" ]] && pass "a bad download is not kept" || fail "a bad download is not kept"

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
section "output: modes, noise, dry-run"
mkconf out1
dg out1 analyze --role primary
assert_has "analyze shows the ANALYZE banner" "$OUT" "MODE   ANALYZE  (read-only checks; nothing is changed)"
assert_has "analyze says nothing was changed" "$OUT" "nothing was changed"
assert_lacks "analyze console has no timestamps" "$OUT" "[INFO]"
dg out1 analyze --fixup --role primary
assert_has "fixup shows the ANALYZE + FIXUP banner" "$OUT" "ANALYZE + FIXUP"
dg out1 deploy --role primary --steps os_prep --dry-run --skip-preflight
assert_has "dry-run shows the DRY-RUN banner" "$OUT" "DRY-RUN"
assert_has "dry-run says nothing is changed" "$OUT" "NOTHING was changed"
assert_has "dry-run commands are marked 'would run'" "$OUT" "would run"
assert_lacks "dry-run does not print RUN" "$OUT" "RUN("
N="$(grep -cF 'install -d' <<<"$OUT")"
U="$(grep -F 'install -d' <<<"$OUT" | sort -u | wc -l)"
[[ "$N" == "$U" ]] && pass "dry-run does not repeat the same directory" || fail "dry-run does not repeat the same directory" "$N lines, $U unique"
mkconf out2
dg out2 deploy --role primary --steps os_prep,software --skip-preflight
assert_has "live run shows the DEPLOY banner" "$OUT" "LIVE run: changes WILL be made"
assert_lacks "live run hides command lines on screen" "$OUT" "groupadd"
assert_lacks "live run hides command lines (install)" "$OUT" "install -d"
assert_file_has "the log file still has every command" "$(ls -t "$T"/out2/logs/*deploy*.log | head -n1)" "RUN"
dg out2 deploy --role primary --steps os_prep --skip-preflight -v
assert_has "-v shows commands on screen" "$OUT" "> RUN"
dg out2 deploy --role primary --steps os_prep --skip-preflight --dry-run
assert_has "dry-run after a live run still works" "$OUT" "DRY-RUN"

# ---------------------------------------------------------------------------
section "rpm packaging layout"
PK="$ROOT/packaging"
if [[ ! -x "$PK/install-layout.sh" ]]; then
  pass "rpm layout checks skipped (packaging files are not part of this package)"
else
  RB="$T/rpmroot"
  OUT="$("$PK/install-layout.sh" "$RB" "$ROOT" 2>&1)"; RC=$?
  assert_rc "install-layout builds a buildroot" 0
  for f in opt/dbctl/dbctl.sh opt/dbctl/lib/common.sh opt/dbctl/templates/db_install.rsp.tpl opt/dbctl/conf/examples/create.conf opt/dbctl/LICENSE usr/bin/dbctl; do
    [[ -e "$RB/$f" ]] && pass "rpm contains /$f" || fail "rpm contains /$f"
  done
  for d in etc/dbctl etc/dbctl/hosts.d var/log/dbctl; do
    [[ -d "$RB/$d" && "$(stat -c %a "$RB/$d")" == "750" ]] && pass "/$d exists with mode 750" || fail "/$d exists with mode 750"
  done
  [[ -x "$RB/usr/bin/dbctl" && -x "$RB/opt/dbctl/dbctl.sh" ]] && pass "wrapper and dbctl.sh are executable" || fail "wrapper and dbctl.sh are executable"
  for x in opt/dbctl/Makefile opt/dbctl/.shellcheckrc opt/dbctl/tests opt/dbctl/tools opt/dbctl/packaging opt/dbctl/logs opt/dbctl/dist opt/dbctl/conf/dbctl.conf; do
    [[ ! -e "$RB/$x" ]] && pass "rpm does not contain /$x" || fail "rpm does not contain /$x"
  done

  # run the installed copy through its wrapper
  OUT="$(DBCTL_APP_DIR="$RB/opt/dbctl" DBCTL_CONFIG="$T/rpm-etc/dbctl.conf" HOST_CONF_DIR="$T/rpm-etc/hosts.d" LOG_DIR="$T/rpm-log" "$RB/usr/bin/dbctl" version 2>&1)"; RC=$?
  assert_rc "installed wrapper runs" 0
  assert_has "installed wrapper reports the version" "$OUT" "dbctl "
  OUT="$(DBCTL_APP_DIR="$RB/opt/dbctl" DBCTL_CONFIG="$T/rpm-etc/dbctl.conf" "$RB/usr/bin/dbctl" init --workflow create 2>&1)"; RC=$?
  assert_rc "dbctl init writes to the /etc location (here redirected)" 0
  [[ -f "$T/rpm-etc/dbctl.conf" && "$(stat -c %a "$T/rpm-etc/dbctl.conf")" == "600" ]] && pass "init config is created in the configured place with mode 600" || fail "init config is created in the configured place with mode 600"
  [[ ! -e "$RB/opt/dbctl/conf/dbctl.conf" ]] && pass "nothing is written into /opt/dbctl" || fail "nothing is written into /opt/dbctl"
  OUT="$(DBCTL_APP_DIR="$RB/opt/dbctl" "$RB/usr/bin/dbctl" workflows 2>&1)"; RC=$?
  assert_rc "installed copy lists workflows" 0

  # spec sanity (rpmbuild itself is not available in the test environment)
  SP="$PK/dbctl.spec"
  grep -qE '^/opt/dbctl$' "$SP" && pass "spec lists the directory itself (a glob would skip dotfiles)" || fail "spec lists the directory itself (a glob would skip dotfiles)"
  for k in '^Name:' '^Version:' '^Release:' '^BuildArch:      noarch' '^%prep' '^%install' '^%files' '^%changelog' 'packaging/install-layout.sh'; do
    grep -qE -- "$k" "$SP" && pass "spec has $k" || fail "spec has $k"
  done
fi

# ---------------------------------------------------------------------------
section "standby workflow: existing production primary"
export DBCTL_SKIP_TCP=1
sbconf() { mkconf "$1" 'WORKFLOW=standby' 'STANDBY_HOSTS=(dgs1.example.com dgs2.example.com)' "${@:2}"; mkdir -p "$T/$1/home/bin" "$T/$1/inv/ContentsXML"; : >"$T/$1/home/bin/oracle"; chmod +x "$T/$1/home/bin/oracle"; printf '<HOME LOC="%s"/>\n' "$T/$1/home" >"$T/$1/inv/ContentsXML/inventory.xml"; }

sbconf sbv 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location'
dg sbv config show --role standby --index 1
assert_rc "standby config without BACKUP_LOCATION is rejected" 1
assert_has "message names BACKUP_LOCATION" "$OUT" "BACKUP_LOCATION"
sbconf sbv 'RMAN_RATE=fast'
dg sbv config show --role standby --index 1
assert_rc "bad RMAN_RATE is rejected" 1
sbconf sbv
dg sbv deploy --role primary --steps primary_check --skip-preflight
assert_rc "the standby workflow refuses --role primary" 1
dg sbv deploy --role standby --index 1 --steps dg_primary --skip-preflight
assert_rc "dg_primary does not exist in the standby workflow" 1
dg sbv workflows
assert_has "workflow list shows standby" "$OUT" "standby"

dg sbv deploy --role standby --index 1 --steps primary_check --skip-preflight --dry-run
assert_rc "primary_check dry-run" 0
assert_has "dry-run says SELECT only" "$OUT" "SELECT statements only"
if grep -q 'SQL|' "$T/sbv/mock.log" 2>/dev/null; then fail "dry-run sends no SQL to the primary"; else pass "dry-run sends no SQL to the primary"; fi

# a primary that is already configured: the audit passes and the change script is empty
sbconf sbg 'PRIMARY_LISTENERS=(dgp1-vip.example.com:1522)'
echo "dgp1-scan.example.com" >"$T/sbg/listeners.txt"
echo "PRIMARY_LISTENERS_FILE=$T/sbg/listeners.txt" >>"$T/sbg/dbctl.conf"
dg sbg deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "audit of a ready primary passes" 0
assert_has "audit connected read-only" "$OUT" "read-only audit"
assert_has "force logging verified" "$OUT" "force_logging"
assert_has "primary resolves the standby hosts" "$OUT" "the primary resolves dgs1.example.com"
CH="$(ls "$T"/sbg/logs/primary_changes_ORCLP_*.sql 2>/dev/null | head -n1)"
if [[ -n "$CH" ]]; then pass "change script written"; else fail "change script written"; fi
assert_file_has "ready primary: no online change needed" "$CH" "-- none"
TN="$T/sbg/home/network/admin/tnsnames.ora"
assert_file_has "tnsnames: primary entry has an address list" "$TN" "(ADDRESS_LIST = (FAILOVER = ON)"
assert_file_has "tnsnames: default listener present" "$TN" "(HOST = dgp1.example.com)(PORT = 1521)"
assert_file_has "tnsnames: listener from the array" "$TN" "(HOST = dgp1-vip.example.com)(PORT = 1522)"
assert_file_has "tnsnames: listener from the file" "$TN" "(HOST = dgp1-scan.example.com)(PORT = 1521)"
if grep -q 'SQL| *\(alter\|create\|drop\)' "$T/sbg/mock.log"; then fail "audit ran no DDL on the primary"; else pass "audit ran no DDL on the primary"; fi
if grep -rqF -- "$PW" "$T/sbg" 2>/dev/null; then fail "audit: password absent from logs, reports and mock calls"; else pass "audit: password absent from logs, reports and mock calls"; fi

# a primary that is not ready: FAIL, script written, primary untouched
sbconf sbb
cat >"$T/sbb/audit" <<'EOAUD'
LOG_MODE=NOARCHIVELOG
FORCE_LOGGING=NO
ROLE=PRIMARY
PROT_MODE=MAXIMUM PERFORMANCE
DBNAME=ORCL
DBUNIQ=ORCLP
CDB=YES
VERSION=19.21.0.0.0
BANNER=Oracle Database 19c Enterprise Edition
P_REMOTE_LOGIN_PASSWORDFILE=NONE
P_STANDBY_FILE_MANAGEMENT=MANUAL
P_DG_BROKER_START=FALSE
ONLINE_GROUPS=3
ONLINE_BYTES=209715200
SRL=0
SRL_MIN_BYTES=0
EOAUD
export MOCK_AUDIT="$T/sbb/audit"
echo fake >"$T/orapw_src"
dg sbb deploy --role standby --index 1 --steps primary_check,standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a primary that is not ready stops the deploy" 1
assert_has "NOARCHIVELOG reported" "$OUT" "NOARCHIVELOG"
assert_has "standby is not built" "$OUT" "does not meet the requirements"
CH="$(ls "$T"/sbb/logs/primary_changes_ORCLP_*.sql | head -n1)"
assert_file_has "script: force logging" "$CH" "alter database force logging;"
assert_file_has "script: broker start" "$CH" "alter system set dg_broker_start=TRUE scope=both;"
assert_file_has "script: standby redo logs" "$CH" "add standby logfile thread 1"
assert_file_has "script: standby redo logs work without db_create_file_dest" "$CH" "v_omf is not null"
assert_file_has "script: standby redo logs get explicit file names" "$CH" "'.log'') size"
assert_file_has "script: archivelog is manual" "$CH" "alter database archivelog"
assert_file_has "script: tnsnames aliases for the primary" "$CH" "-- ORCLS1 ="
assert_has "unresolvable standby host is warned about" "$OUT" "the primary cannot resolve dgs1.example.com"
assert_file_has "script: password file is manual" "$CH" "remote_login_passwordfile=EXCLUSIVE"
if grep -q 'alter database force logging\|alter system set dg_broker_start' "$T/sbb/mock.log" 2>/dev/null; then fail "primary untouched by default"; else pass "primary untouched by default"; fi
if grep -q 'duplicate' "$T/sbb/mock.log" 2>/dev/null; then fail "no duplicate after a failed audit"; else pass "no duplicate after a failed audit"; fi

dg sbb deploy --role standby --index 1 --steps primary_check --skip-preflight --set PRIMARY_CHANGES=apply
assert_rc "apply without confirmation is refused" 1
assert_has "refusal explains the gate" "$OUT" "CONFIRM_PRIMARY_CHANGES=1"
if grep -q 'alter database force logging' "$T/sbb/mock.log" 2>/dev/null; then fail "refused apply changed nothing"; else pass "refused apply changed nothing"; fi
dg sbb deploy --role standby --index 1 --steps primary_check --skip-preflight --set PRIMARY_CHANGES=apply --set CONFIRM_PRIMARY_CHANGES=1 --set CHANGE_TICKET=CHG0001
assert_has "confirmed apply names the change" "$OUT" "CHG0001"
assert_file_has "online statements applied with a ticket" "$T/sbb/mock.log" "alter database force logging;"
assert_count "restart-only items are never applied" "$T/sbb/mock.log" "alter database archivelog" 0
unset MOCK_AUDIT

# primary unreachable
sbconf sbu
MOCK_AUDIT_FAIL=1 dg sbu deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "unreachable primary fails the audit" 1
assert_has "unreachable primary is explained" "$OUT" "cannot connect to ORCLP"
assert_has "Oracle error is shown" "$OUT" "oracle says: ORA-01017"
assert_has "hint names the likely cause" "$OUT" "wrong SYS password"

# active duplicate on a production primary needs an explicit yes
sbconf sba 'RMAN_RATE=50M'
dg sba deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "active duplicate is refused without confirmation" 1
assert_has "refusal suggests the backup method" "$OUT" "DUPLICATE_METHOD=backup"
if grep -q duplicate "$T/sba/mock.log" 2>/dev/null; then fail "no RMAN ran"; else pass "no RMAN ran"; fi
dg sba deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --set CONFIRM_ACTIVE_DUPLICATE=1 --set CHANGE_TICKET=CHG0002
assert_rc "confirmed active duplicate runs" 0
assert_has "ticket is logged" "$OUT" "CHG0002"
assert_file_has "active duplicate throttled" "$T/sba/mock.log" "allocate channel p1 type disk rate 50M;"
assert_file_has "active duplicate connects to the target" "$T/sba/mock.log" 'RMAN| connect target sys/"***"@ORCLP'
assert_file_has "active duplicate: auxiliary uses host:port/service (no alias needed on the primary)" "$T/sba/mock.log" 'connect auxiliary sys/"***"@10.0.0.12:1521/ORCLS1'
sbconf sbm 'RMAN_RATE=50M' 'STANDBY_SGA=2G' 'STANDBY_PGA=512M'
dg sbm deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --set CONFIRM_ACTIVE_DUPLICATE=1
assert_file_has "STANDBY_SGA is applied to an active duplicate" "$T/sbm/mock.log" "set sga_target='2G'"
assert_file_has "memory_target is cleared with it" "$T/sbm/mock.log" "set memory_target='0'"
assert_count "default active duplicate keeps the primary's memory settings" "$T/sba/mock.log" "set sga_target" 0
sbconf sbw 'RMAN_RATE=50M'
MOCK_RMAN_FAIL=$'RMAN-04014: startup failed: ORA-27104: system-defined limits for shared memory was misconfigured\nRMAN-04017: startup error description: ORA-32004: obsolete or deprecated parameter(s)' dg sbw deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --set CONFIRM_ACTIVE_DUPLICATE=1
assert_has "shared memory failure is explained" "$OUT" "shared memory limits or RAM are too small"
sbconf sbx 'RMAN_RATE=50M'
MOCK_RMAN_FAIL=$'ORA-17627: ORA-12154: Cannot find alias orcls1\nORA-17629: cannot connect to the remote database server' dg sbx deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --set CONFIRM_ACTIVE_DUPLICATE=1
assert_has "primary-to-standby connection failure is explained" "$OUT" "the PRIMARY could not connect to this standby"

# backup-based duplicate: the primary is never contacted by RMAN
sbconf sbk 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbk/bkp"
dg sbk deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "backup duplicate with an empty location fails" 1
mkdir -p "$T/sbk/bkp"; echo piece >"$T/sbk/bkp/o1_mf_piece"
dg sbk deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "backup duplicate runs" 0
assert_has "default: dbctl creates the spfile itself" "$OUT" "no SPFILE backup is needed"
assert_has "custom-named control file backup is warned about" "$OUT" "no control file backup named like"
assert_file_has "pfile is written before the restore" "$T/sbk/home/dbs/initORCL.ora" "db_unique_name='ORCLS1'"
assert_file_has "pfile: control files of the standby" "$T/sbk/home/dbs/initORCL.ora" "control_files='"
assert_file_has "pfile: CDB parameter" "$T/sbk/home/dbs/initORCL.ora" "enable_pluggable_database=TRUE"
assert_file_has "pfile: redo back to the primary" "$T/sbk/home/dbs/initORCL.ora" "log_archive_dest_2='SERVICE=ORCLP ASYNC"
assert_file_has "pfile: members of the configuration" "$T/sbk/home/dbs/initORCL.ora" "DG_CONFIG=(ORCLP,ORCLS1,ORCLS2)"
assert_file_has "spfile is created from the pfile" "$T/sbk/mock.log" "create spfile from pfile"
assert_count "RMAN has no spfile clause when dbctl created it" "$T/sbk/mock.log" "set db_unique_name" 0
sbconf sbq 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbq/bkp" 'STANDBY_SPFILE=backup'
mkdir -p "$T/sbq/bkp"; echo piece >"$T/sbq/bkp/o1_mf_piece"
dg sbq deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_has "STANDBY_SPFILE=backup warns when no SPFILE piece exists" "$OUT" "no SPFILE backup piece found"
assert_file_has "STANDBY_SPFILE=backup keeps the spfile clause" "$T/sbq/mock.log" "set db_unique_name='ORCLS1'"
dg sbq config show --role standby --index 1 --set STANDBY_SPFILE=maybe
assert_rc "bad STANDBY_SPFILE is rejected" 1
sbconf sbp 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbp/bkp" 'STANDBY_SPFILE=backup'
mkdir -p "$T/sbp/bkp"; printf '*.db_name=ORCL\n*.compatible=19.0.0\n' >"$T/sbp/bkp/spfile_x"; echo piece >"$T/sbp/bkp/o1_mf_piece"
dg sbp deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_has "an SPFILE piece is recognised" "$OUT" "SPFILE backup piece found: spfile_x"
assert_file_has "backup location used" "$T/sbk/mock.log" "backup location '$T/sbk/bkp'"
assert_count "no connection to the primary target" "$T/sbk/mock.log" "RMAN| connect target" 0
assert_count "no primary channels in a backup duplicate" "$T/sbk/mock.log" "allocate channel p1" 0
sbconf sbz 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbz/bkp"
dg sbz deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --dry-run
assert_has "dry-run shows the parameter file" "$OUT" "parameter file that would be written"
assert_has "dry-run parameter file has the standby name" "$OUT" "db_unique_name='ORCLS1'"
assert_has "dry-run RMAN script has no spfile clause" "$OUT" "nofilenamecheck;"

# backup-based duplicate, target mode (default): RMAN reads the primary's backup records, pieces at identical paths
sbconf sbt 'DUPLICATE_METHOD=backup'
dg sbt deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "target-mode backup duplicate runs without BACKUP_LOCATION" 0
assert_file_has "target mode connects to the primary" "$T/sbt/mock.log" 'RMAN| connect target sys/"***"@ORCLP'
assert_file_has "target mode duplicates with dorecover" "$T/sbt/mock.log" "duplicate target database for standby dorecover"
assert_count "target mode has no backup location clause" "$T/sbt/mock.log" "backup location" 0
assert_count "target mode has no primary channels" "$T/sbt/mock.log" "allocate channel p1" 0
sbconf sbt2 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=bogus'
dg sbt2 config show --role standby --index 1
assert_rc "bad BACKUP_SOURCE is rejected" 1
sbconf sbt3 'DUPLICATE_METHOD=backup'
dg sbt3 deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_has "audit: recorded backup pieces readable" "$OUT" "backup-pieces"
assert_rc "audit with readable pieces passes" 0
printf 'BKP=/nonexistent/dbctl/piece1\n' >"$T/sbt3/audit"
cat >>"$T/sbt3/audit" <<'EOAUD'
LOG_MODE=ARCHIVELOG
FORCE_LOGGING=YES
ROLE=PRIMARY
PROT_MODE=MAXIMUM PERFORMANCE
DBNAME=ORCL
DBUNIQ=ORCLP
CDB=YES
VERSION=19.21.0.0.0
BANNER=Oracle Database 19c Enterprise Edition
P_REMOTE_LOGIN_PASSWORDFILE=EXCLUSIVE
EOAUD
MOCK_AUDIT="$T/sbt3/audit" dg sbt3 deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_has "missing pieces are reported" "$OUT" "none of the 1 backup pieces"

# DBA pause, control file identification, hostname, parallel
sbconf sbh 'SET_HOSTNAME=1'
dg sbh config show --role standby --index 1
assert_rc "SET_HOSTNAME=1 is refused in the standby workflow" 1
assert_has "hostname is verified, never changed" "$OUT" "never changes"
MOCK_AUDIT="$T/sbb/audit" dg sbb deploy --role standby --index 1 --steps primary_check --skip-preflight < /dev/null
assert_has "the change file is shown to the DBA" "$OUT" "parameter-change file for the primary"
printf 'CTLBKP=BACKUP|/nonexistent/dbctl/ctl1\nBKP=%s\n' "$MOCK_BKP_FILE" >"$T/sbt3/audit2"
sed -n '2,$p' "$T/sbt3/audit" >>"$T/sbt3/audit2"
MOCK_AUDIT="$T/sbt3/audit2" dg sbt3 deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_has "no readable control file backup is a failure" "$OUT" "no readable control file backup"
dg sbt3 deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_has "restore order is stated" "$OUT" "(1) standby control file"
sbconf sbpar 'STANDBY_PARALLEL=1'
dg sbpar remote deploy --dry-run --pwfile "$T/orapw_src"
assert_has "parallel standby build" "$OUT" "at the same time"

# ---- BACKUP_STRATEGY=restore: checkpointed backup-based standby ----
sbconf rs1 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs1/bkp" 'RMAN_POLL_SECONDS=1'
dg rs1 config show --role standby --index 1
assert_rc "restore strategy config is valid" 0
sbconf rsx 'DUPLICATE_METHOD=active' 'BACKUP_STRATEGY=restore'
dg rsx config show --role standby --index 1
assert_rc "restore strategy needs the backup method" 1
sbconf rsy 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=bogus'
dg rsy config show --role standby --index 1
assert_rc "bad BACKUP_STRATEGY is rejected" 1

dg rs1 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --dry-run
assert_rc "restore dry-run" 0
assert_has "dry-run lists the control file state" "$OUT" "CONTROLFILE_RESTORE"
assert_has "dry-run shows the standby control file command" "$OUT" "restore standby controlfile from"
assert_has "dry-run shows datafile restore" "$OUT" "restore database;"
if [[ -d "$T/rs1/logs/jobs/ORCLP_ORCLS1/states" ]]; then fail "dry-run records no job state"; else pass "dry-run records no job state"; fi

# an empty backup folder stops at discovery, nothing else runs
mkdir -p "$T/rs1/bkp"
dg rs1 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "empty backup folder stops the restore" 1
assert_has "stops at discovery" "$OUT" "BACKUP_DISCOVERY: FAILED"
assert_count "no RMAN ran" "$T/rs1/mock.log" "RMAN| " 0

# a complete backup: control file candidates, restore in order
printf 'x' >"$T/rs1/bkp/db_full_01"; printf 'x' >"$T/rs1/bkp/arch_01"; printf 'x' >"$T/rs1/bkp/stby_ctl_01"
dg rs1 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
dg rs1 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "restore from backup completes" 0
assert_has "completed" "$OUT" "STANDBY_CREATION_COMPLETED"
assert_file_has "inventory report written" "$T/rs1/logs/jobs/ORCLP_ORCLS1/backup_inventory.txt" "stby_ctl_01"
assert_file_has "standby control file is restored first" "$T/rs1/mock.log" "restore standby controlfile from"
assert_file_has "catalog before restore" "$T/rs1/mock.log" "catalog start with"
assert_file_has "datafile restore" "$T/rs1/mock.log" "restore database;"
assert_file_has "switch datafile" "$T/rs1/mock.log" "switch datafile all;"
assert_file_has "recovery" "$T/rs1/mock.log" "recover database;"
assert_count "restore never logs in to the primary" "$T/rs1/mock.log" "RMAN| connect target sys" 0
assert_file_has "restore connects to the local instance by OS authentication" "$T/rs1/mock.log" "RMAN| connect target /"
assert_count "no duplicate command" "$T/rs1/mock.log" "RMAN| duplicate" 0
CF="$(grep -n 'restore standby controlfile' "$T/rs1/mock.log" | head -n1 | cut -d: -f1)"
DF="$(grep -n 'restore database;' "$T/rs1/mock.log" | head -n1 | cut -d: -f1)"
if [[ -n "$CF" && -n "$DF" ]] && (( CF < DF )); then pass "control file restore precedes datafile restore"; else fail "control file restore precedes datafile restore"; fi
assert_file_has "state records kept" "$T/rs1/logs/jobs/ORCLP_ORCLS1/states/DATAFILE_RESTORE.rec" "STATUS=COMPLETED"
assert_file_has "job summary written" "$T/rs1/logs/jobs/ORCLP_ORCLS1/summary.txt" "DBID 1234567890"
# resume: a second run skips every completed state and repeats nothing
: >"$T/rs1/mock.log"
dg rs1 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "second run succeeds" 0
assert_has "completed states are skipped" "$OUT" "already COMPLETED earlier"
assert_count "nothing is restored again" "$T/rs1/mock.log" "restore database;" 0

# a failing datafile restore stops the job; resume continues after the fix
sbconf rs2 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs2/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs2/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rs2/bkp/$f"; done
dg rs2 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_RMAN_FAIL="RMAN-03002: failure of restore command" MOCK_RMAN_FAIL_ON="restore database;" dg rs2 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "restore failure stops the job" 1
assert_has "failing state is named" "$OUT" "DATAFILE_RESTORE: FAILED"
assert_file_has "failure recorded" "$T/rs2/logs/jobs/ORCLP_ORCLS1/states/DATAFILE_RESTORE.rec" "STATUS=FAILED"
assert_file_has "dependent state not started" "$T/rs2/logs/jobs/ORCLP_ORCLS1/states/DATAFILE_RESTORE.rec" "RC=1"
if [[ -f "$T/rs2/logs/jobs/ORCLP_ORCLS1/states/DATABASE_RECOVERY.rec" ]]; then fail "recovery did not run after the failure"; else pass "recovery did not run after the failure"; fi
: >"$T/rs2/mock.log"
dg rs2 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "resume after the fix completes" 0
assert_count "control file is not restored again on resume" "$T/rs2/mock.log" "restore standby controlfile" 0
assert_file_has "resume restores the datafiles" "$T/rs2/mock.log" "restore database;"

# the expected end of recovery (unknown archived log) is not a failure; a real error is
sbconf rs3 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs3/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs3/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rs3/bkp/$f"; done
dg rs3 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_RMAN_FAIL="RMAN-06054: media recovery requesting unknown archived log" MOCK_RMAN_FAIL_ON="recover database" dg rs3 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "end-of-logs message at recovery is accepted" 0
sbconf rs4 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs4/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs4/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rs4/bkp/$f"; done
dg rs4 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_RMAN_FAIL="RMAN-06025: no backup of archived log found" MOCK_RMAN_FAIL_ON="recover database" dg rs4 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a real recovery error fails the job" 1
assert_has "recovery state named" "$OUT" "DATABASE_RECOVERY: FAILED"

# control file candidates: the first one RMAN refuses is skipped, the next is used (names are not trusted)
sbconf rs5 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs5/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs5/bkp"; for f in db_full_01 arch_01 stby_ctl_01 weird_name_zz; do printf 'x' >"$T/rs5/bkp/$f"; done
dg rs5 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_CTL_OK="weird_name_zz" dg rs5 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "an oddly named control file backup is found by trying" 0
assert_file_has "the working piece is recorded" "$T/rs5/logs/jobs/ORCLP_ORCLS1/states/_env.rec" "CTL_USED=$T/rs5/bkp/weird_name_zz"
sbconf rs6 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs6/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs6/bkp"; for f in db_full_01 arch_01; do printf 'x' >"$T/rs6/bkp/$f"; done
dg rs6 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_CTL_OK="no_such_piece" dg rs6 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "no usable control file backup stops the job" 1
assert_has "control file state named" "$OUT" "CONTROLFILE_RESTORE: FAILED"
assert_has "hint tells how to make the control file backup" "$OUT" "backup current controlfile for standby"
assert_count "datafiles are not restored without a control file" "$T/rs6/mock.log" "restore database;" 0

# a control file backup with an odd name AND a large size is still found (names only set the order)
sbconf rsa 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rsa/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rsa/bkp"; for f in db_full_01 arch_01; do printf 'x' >"$T/rsa/bkp/$f"; done
truncate -s 700M "$T/rsa/bkp/zz_odd_big_piece" 2>/dev/null || printf 'x' >"$T/rsa/bkp/zz_odd_big_piece"
dg rsa deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
MOCK_CTL_OK="zz_odd_big_piece" dg rsa deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a large, oddly named control file backup is found" 0
assert_file_has "the large piece is the one used" "$T/rsa/logs/jobs/ORCLP_ORCLS1/states/_env.rec" "CTL_USED=$T/rsa/bkp/zz_odd_big_piece"

# stale job records: states say COMPLETED but the standby's files are gone
sbconf rsq 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rsq/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rsq/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rsq/bkp/$f"; done
dg rsq deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
dg rsq deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "build for the stale-records test completes" 0
rm -f "$T"/rsq/home/dbs/init*.ora
dg rsq deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "stale records are refused" 1
assert_has "stale records say how to start over" "$OUT" "RESET_JOB=1"
dg rsq deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src" --set RESET_JOB=1
assert_rc "RESET_JOB=1 rebuilds after stale records" 0

# validation: incomplete backup and wrong DBID
sbconf rs7 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs7/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs7/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rs7/bkp/$f"; done
dg rs7 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
sed -i 's/^DF_BACKED=.*/DF_BACKED=3/' "$T/rs7/logs/jobs/ORCLP_ORCLS1/audit.env"
dg rs7 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "datafiles without a backup stop the restore" 1
assert_has "incomplete backup reported" "$OUT" "only 3 of 4 datafiles"
assert_count "no RMAN after a failed validation" "$T/rs7/mock.log" "RMAN| restore" 0
sbconf rs8 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs8/bkp" 'PRIMARY_DBID=999' 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs8/bkp"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rs8/bkp/$f"; done
dg rs8 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
dg rs8 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a DBID that differs from the primary's stops the restore" 1
assert_has "DBID mismatch explained" "$OUT" "PRIMARY_DBID=999"
sbconf rs9 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rs9/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rs9/bkp"; for f in db_full_01 arch_01 stby_ctl_01 c-1111111111-20261116-00; do printf 'x' >"$T/rs9/bkp/$f"; done
dg rs9 deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
dg rs9 deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a control file backup of another database stops the restore" 1
assert_has "other database named" "$OUT" "backup of another database"

# an instance that exists but is not a standby is never overwritten
sbconf rsb 'DUPLICATE_METHOD=backup' 'BACKUP_STRATEGY=restore' "BACKUP_LOCATION=$T/rsb/bkp" 'RMAN_POLL_SECONDS=1'
mkdir -p "$T/rsb/bkp" "$T/rsb/state"; for f in db_full_01 arch_01 stby_ctl_01; do printf 'x' >"$T/rsb/bkp/$f"; done
dg rsb deploy --role standby --index 1 --steps primary_check --skip-preflight --pwfile "$T/orapw_src"
touch "$T/rsb/state/up"
dg rsb deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "a running non-standby instance is not stopped" 1
assert_has "dbctl will not stop an unknown database" "$OUT" "will not stop a database it cannot identify"

# existing strategy: a half-built instance is no longer mistaken for a built standby
sbconf rsc 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/rsc/bkp"
mkdir -p "$T/rsc/state" "$T/rsc/home/dbs"; touch "$T/rsc/state/up" "$T/rsc/home/dbs/spfileORCL.ora"
dg rsc deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "half-built instance is reported, not accepted" 1
assert_has "half-built instance explained" "$OUT" "is not a built standby"

# broker: adding a standby changes the production primary, so it is gated
dg sbk deploy --role standby --index 1 --steps broker --skip-preflight
assert_rc "broker step without confirmation is a preview" 0
assert_has "broker commands are printed for the DBA" "$OUT" "dgmgrl> add database"
assert_count "broker did not touch the primary" "$T/sbk/mock.log" "create configuration" 0
dg sbk deploy --role standby --index 1 --steps broker --skip-preflight --set CONFIRM_PRIMARY_CHANGES=1 --set CHANGE_TICKET=CHG0003
assert_file_has "confirmed broker step configures the primary" "$T/sbk/mock.log" "create configuration"
dg sbk deploy --role standby --index 2 --steps broker --skip-preflight
assert_rc "broker runs from the first standby only" 1

# guards: never on the primary's own host, never without Oracle software
sbconf sbh "PRIMARY_HOST=$(uname -n)"
dg sbh deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "standby steps refuse to run on the primary's own server" 1
assert_has "refusal names the primary" "$OUT" "this machine is the PRIMARY"
assert_count "nothing was written on the primary host" "$T/sbh/home/network/admin/tnsnames.ora" "Managed by dbctl" 0
sbconf sbn
rm -rf "$T/sbn/home/bin"
dg sbn deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "primary_check refuses without Oracle software" 1
assert_has "message says install the software first" "$OUT" "steps os_prep,software"
if [[ -e "$T/sbn/home/network/admin/tnsnames.ora" ]]; then fail "no network files created without software"; else pass "no network files created without software"; fi

# service name with a domain, and early diagnosis
sbconf sbs 'PRIMARY_SERVICE_NAME=ORCLP.example.com'
dg sbs deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "audit passes with a PRIMARY_SERVICE_NAME" 0
assert_file_has "tnsnames uses the service name" "$T/sbs/home/network/admin/tnsnames.ora" "(SERVICE_NAME = ORCLP.example.com)"
assert_file_has "standby entries keep their own service name" "$T/sbs/home/network/admin/tnsnames.ora" "(SERVICE_NAME = ORCLS1)"
sbconf sbd 'PRIMARY_HOST=no-such-host.invalid' 'PRIMARY_IP='
DBCTL_SKIP_TCP=0 dg sbd deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "unresolvable primary host fails early" 1
assert_has "name resolution is named as the problem" "$OUT" "does not resolve on this server"
if grep -q 'SQL|' "$T/sbd/mock.log" 2>/dev/null; then fail "no SQL attempted when the host does not resolve"; else pass "no SQL attempted when the host does not resolve"; fi
sbconf sbl 'PRIMARY_HOST=localhost' 'PRIMARY_PORT=1'
DBCTL_SKIP_TCP=0 dg sbl deploy --role standby --index 1 --steps primary_check --skip-preflight
assert_rc "closed listener port fails early" 1
assert_has "listener problem is explained" "$OUT" "no primary listener answers"
sbconf sbr 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbr/bkp"
mkdir -p "$T/sbr/bkp"; echo piece >"$T/sbr/bkp/p1"
MOCK_RMAN_FAIL="RMAN-06054: media recovery requesting unknown archived log" dg sbr deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_rc "RMAN failure stops the step" 1
assert_has "RMAN error is shown" "$OUT" "RMAN-06054"
assert_has "RMAN hint explains the backup content" "$OUT" "standby controlfile backup and the archived logs"
assert_has "message says the primary was not changed" "$OUT" "Nothing on the primary was changed"
MOCK_RMAN_FAIL=$'RMAN-05569: SPFILE backup not found in /u01/backup\nRMAN-05501: aborting duplication of target database' dg sbr deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_has "missing SPFILE backup gets its own hint" "$OUT" "backup spfile format"
MOCK_RMAN_FAIL=$'RMAN-05579: CONTROLFILE backup not found in /u01/backup\nRMAN-05501: aborting duplication of target database' dg sbr deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_has "missing control file backup gets its own hint" "$OUT" "backup current controlfile for standby format"
mkdir -p "$T/sbr/bkp2"; echo x >"$T/sbr/bkp2/c-1234567890-20261108-00"
sbconf sbc 'DUPLICATE_METHOD=backup' 'BACKUP_SOURCE=location' "BACKUP_LOCATION=$T/sbc/bkp"
mkdir -p "$T/sbc/bkp"; cp "$T/sbr/bkp2/c-1234567890-20261108-00" "$T/sbc/bkp/"
dg sbc deploy --role standby --index 1 --steps standby_db --skip-preflight --pwfile "$T/orapw_src"
assert_has "autobackup-named control file backup is recognised" "$OUT" "control file backup with an autobackup name"
assert_lacks "no misleading 'files already exist' hint" "$OUT" "files already exist on the standby"

# remote orchestration
dg sbk remote deploy --dry-run --pwfile "$T/orapw_src"
assert_rc "remote standby deploy dry-run" 0
assert_has "remote: audit first, then build" "$OUT" "--steps primary_check"
assert_has "remote: build step separate" "$OUT" "--steps standby_db"
assert_has "remote: standbys are built one at a time" "$OUT" "one at a time"
unset DBCTL_SKIP_TCP

dg sbv init --workflow standby -o "$T/sbv/init.conf"
assert_rc "init writes the standby starter config" 0
chmod 600 "$T/sbv/init.conf"
cp "$T/sbv/init.conf" "$T/sbv/dbctl.conf"; echo "BACKUP_LOCATION=/x" >>"$T/sbv/dbctl.conf"
dg sbv config show --role standby --index 1
assert_rc "the standby example config loads and validates" 0

section "software: resume after a failed or partial install; package names; quiet tolerated failures"
# The gold-image zip already contains bin/oracle, so a run that died inside runInstaller must NOT be treated as installed.
mkconf sw1
export MOCK_RUNINSTALLER_RC=253
dg sw1 deploy --role primary --steps software --skip-preflight
assert_rc "a failing runInstaller fails the software step" 1
unset MOCK_RUNINSTALLER_RC
[[ -x "$T/sw1/home/bin/oracle" ]] && pass "the failed run left bin/oracle behind (as the real zip does)" || fail "the failed run left bin/oracle behind"
dg sw1 deploy --role primary --steps software --skip-preflight
assert_rc "re-run after a failed installer succeeds" 0
assert_has "the installer is run again, not skipped" "$OUT" "not a finished installation"
assert_count "runInstaller ran twice in total" "$T/sw1/mock.log" "runInstaller -silent" 2
assert_file_has "root.sh ran after the successful install" "$T/sw1/mock.log" "root.sh ran"
dg sw1 deploy --role primary --steps software --skip-preflight
assert_has "a third run finds the home complete" "$OUT" "already installed and configured"
assert_count "no further installer run" "$T/sw1/mock.log" "runInstaller -silent" 2

# a home that was installed earlier (registered in the inventory) is not reinstalled; only root scripts resume
mkconf sw2
mkdir -p "$T/sw2/home/bin" "$T/sw2/inv/ContentsXML"; : >"$T/sw2/home/bin/oracle"; chmod +x "$T/sw2/home/bin/oracle"
printf '<HOME LOC="%s"/>\n' "$T/sw2/home" >"$T/sw2/inv/ContentsXML/inventory.xml"
printf '#!/bin/sh\necho "root.sh ran" >> "$MOCK_LOG"\n' >"$T/sw2/home/root.sh"; chmod +x "$T/sw2/home/root.sh"
dg sw2 deploy --role primary --steps software --skip-preflight
assert_rc "a registered home resumes at the root scripts" 0
assert_has "it says so" "$OUT" "registered in the inventory"
assert_lacks "no unzip for a registered home" "$(cat "$T/sw2/mock.log")" "unzip "
assert_lacks "no runInstaller for a registered home" "$(cat "$T/sw2/mock.log")" "runInstaller"
assert_file_has "root.sh ran for the registered home" "$T/sw2/mock.log" "root.sh ran"

# a command that fails in the middle of a step must stop the step (the step runner switches set -e off)
mkconf sw3
printf '#!/bin/sh\nexit 1\n' >"$T/sw3/stage/dummy"; chmod +x "$T/sw3/stage/dummy"
export MOCK_RUNINSTALLER_RC=253
dg sw3 deploy --role primary --steps software --skip-preflight
unset MOCK_RUNINSTALLER_RC
assert_rc "a failed installer stops the run" 1
assert_has "the run says it stopped" "$OUT" "stopped: a command failed"
[[ ! -e "$T/sw3/home/.dbctl_root_done" ]] && pass "a failed installer is NOT marked as done" || fail "a failed installer is NOT marked as done"
[[ ! -e "$T/sw3/home/.dbctl_install_done" ]] && pass "no install marker after a failed installer" || fail "no install marker after a failed installer"

# Oracle's package for 26ai is oracle-ai-database-preinstall-26ai (the 19c one is oracle-database-preinstall-19c)
mkconf pp 'ORACLE_VERSION=26ai'; sed -i '/^PREINSTALL_PKG=/d' "$T/pp/dbctl.conf"
dg pp config get PREINSTALL_PKG --role primary --index 1
assert_has "26ai uses Oracle's current preinstall package name" "$OUT" "oracle-ai-database-preinstall-26ai"
mkconf pp2 'ORACLE_VERSION=19c'; sed -i '/^PREINSTALL_PKG=/d' "$T/pp2/dbctl.conf"
dg pp2 config get PREINSTALL_PKG --role primary --index 1
assert_has "19c keeps oracle-database-preinstall-19c" "$OUT" "oracle-database-preinstall-19c"

# a preinstall package that cannot be installed is a warning, not an ERROR, and the run goes on
mkconf nz 'PREINSTALL_PKG=oracle-database-preinstall-19c'
export MOCK_DNF_FAIL=preinstall
dg nz deploy --role primary --steps os_prep,software --skip-preflight
unset MOCK_DNF_FAIL
assert_rc "an uninstallable preinstall package does not stop os_prep" 0
assert_has "it is reported as a warning with advice" "$OUT" "could not be installed"
assert_lacks "it is not shown as an ERROR" "$OUT" "ERROR"
assert_file_has "the failure is still in the log file" "$(ls "$T"/nz/logs/*deploy_primary.log 2>/dev/null | head -n1)" "handled by the caller"

section "no leftovers from the old name"
if grep -rIlE 'dgctl|DGCTL' "$ROOT" --exclude-dir=dist --exclude-dir=logs 2>/dev/null | grep -v 'tests/run_tests.sh' | grep -q .; then
  fail "no 'dgctl' left in the tool" "$(grep -rIlE 'dgctl|DGCTL' "$ROOT" --exclude-dir=dist --exclude-dir=logs | head -3 | tr '\n' ' ')"
else
  pass "no 'dgctl' left in the tool"
fi

# ---------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
(( FAILED == 0 ))
