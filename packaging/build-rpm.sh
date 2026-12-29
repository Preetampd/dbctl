#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# Build the dbctl RPM. Run this on Oracle Linux / RHEL 8 or 9 (one noarch RPM installs on both,
# the .el8 / .el9 tag only records where it was built).
#   one-time setup:   sudo dnf install -y rpm-build
#   build:            packaging/build-rpm.sh
# Options: --tree DIR   build from this prepared tree (default: a clean copy of this repository)
#          --out DIR    where the .rpm is copied (default: ./dist)
set -Eeuo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(dirname "$HERE")"
TREE="" OUT="${ROOT}/dist"
while (( $# )); do
  case "$1" in
    --tree) TREE="${2:?}"; shift 2 ;;
    --out) OUT="${2:?}"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 1 ;;
  esac
done
command -v rpmbuild >/dev/null 2>&1 || { echo "rpmbuild not found. Install it with: sudo dnf install -y rpm-build" >&2; exit 1; }

VERSION="$(sed -n 's/^DBCTL_VERSION="\(.*\)"/\1/p' "${ROOT}/lib/common.sh")"
[[ -n "$VERSION" ]] || { echo "cannot read the version from lib/common.sh" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}"/{SOURCES,BUILD,RPMS,SRPMS,SPECS,stage}

# the source tree: the given tree, or a clean copy of this repository (never your own config or logs)
if [[ -n "$TREE" ]]; then
  [[ -f "${TREE}/dbctl.sh" ]] || { echo "not a dbctl tree: ${TREE}" >&2; exit 1; }
  cp -a "$TREE" "${WORK}/stage/dbctl-${VERSION}"
else
  mkdir -p "${WORK}/stage/dbctl-${VERSION}"
  tar -C "$ROOT" --exclude=./dist --exclude=./logs --exclude=./.git --exclude=./conf/dbctl.conf \
 -cf - . | tar -C "${WORK}/stage/dbctl-${VERSION}" -xf -
fi
# the install script and the spec travel inside the tree
mkdir -p "${WORK}/stage/dbctl-${VERSION}/packaging"
cp "${ROOT}/packaging/install-layout.sh" "${WORK}/stage/dbctl-${VERSION}/packaging/"
tar -C "${WORK}/stage" -czf "${WORK}/SOURCES/dbctl-${VERSION}.tar.gz" "dbctl-${VERSION}"
cp "${ROOT}/packaging/dbctl.spec" "${WORK}/SPECS/"

rpmbuild -bb "${WORK}/SPECS/dbctl.spec" \
  --define "_topdir ${WORK}" \
  --define "dbctl_version ${VERSION}"

mkdir -p "$OUT"
find "${WORK}/RPMS" -name '*.rpm' -exec cp {} "$OUT"/ \;
echo "built:"
find "${WORK}/RPMS" -name '*.rpm' -printf '  %f\n'
echo "copied to ${OUT}"
