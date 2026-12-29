#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# Installs the dbctl tree into a buildroot with the layout used by the RPM:
#   /opt/dbctl            the tool (dbctl.sh, lib/, templates/, conf/examples/ ...)
#   /usr/bin/dbctl        wrapper: config and logs under /etc/dbctl and /var/log/dbctl
#   /etc/dbctl/           dbctl.conf (created by 'dbctl init'), hosts.d/
#   /var/log/dbctl/       logs
# Usage: install-layout.sh BUILDROOT SOURCE_TREE
# Used by dbctl.spec (%install) and by the test suite.
set -Eeuo pipefail

DEST="${1:?usage: install-layout.sh BUILDROOT SOURCE_TREE}"
SRC="${2:?usage: install-layout.sh BUILDROOT SOURCE_TREE}"
APP=/opt/dbctl

[[ -f "${SRC}/dbctl.sh" && -d "${SRC}/lib" ]] || { echo "not a dbctl source tree: ${SRC}" >&2; exit 1; }

install -d -m 755 "${DEST}${APP}" "${DEST}/usr/bin"
install -d -m 750 "${DEST}/etc/dbctl" "${DEST}/etc/dbctl/hosts.d" "${DEST}/var/log/dbctl"

# the tool itself (no tests, packaging files, logs, per-site config)
tar -C "$SRC" \
  --exclude=./tests --exclude=./tools --exclude=./packaging --exclude=./dist --exclude=./logs \
  --exclude=./.git --exclude=./Makefile --exclude=./.shellcheckrc --exclude=./conf/dbctl.conf --exclude='./conf/hosts.d/*.conf' \
  -cf - . | tar -C "${DEST}${APP}" -xf -
chmod 755 "${DEST}${APP}/dbctl.sh"
find "${DEST}${APP}" -type d -exec chmod 755 {} +
find "${DEST}${APP}" -type f ! -name dbctl.sh -exec chmod 644 {} +

cat >"${DEST}/usr/bin/dbctl" <<'WRAP'
#!/usr/bin/env bash
# dbctl wrapper: keeps configuration and logs in the usual system places.
APP="${DBCTL_APP_DIR:-/opt/dbctl}"
export DBCTL_CONFIG="${DBCTL_CONFIG:-/etc/dbctl/dbctl.conf}"
export HOST_CONF_DIR="${HOST_CONF_DIR:-/etc/dbctl/hosts.d}"
if [[ -z "${LOG_DIR:-}" ]]; then
  if [[ -w /var/log/dbctl ]]; then LOG_DIR=/var/log/dbctl; else LOG_DIR="${HOME:-/tmp}/.dbctl/logs"; fi
  export LOG_DIR
fi
exec "${APP}/dbctl.sh" "$@"
WRAP
chmod 755 "${DEST}/usr/bin/dbctl"
echo "installed dbctl layout into ${DEST}"
