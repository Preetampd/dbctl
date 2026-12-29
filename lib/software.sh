#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl step: software - silent installation of the Oracle Database home.
# shellcheck shell=bash

# Download the gold-image zip from MEDIA_URL when it is not already in MEDIA_DIR.
# Works with any HTTPS source: S3 pre-signed URL, OCI pre-authenticated request, Azure SAS URL,
# GCS signed URL, an internal web server... The URL (which may carry a secret) goes to curl on
# stdin, never on a command line, and is shown redacted in logs.
software_fetch_media() {
  local zip="${MEDIA_DIR}/${DB_ZIP}" tmp="${MEDIA_DIR}/${DB_ZIP}.part" got want
  local url="${MEDIA_URL//\{zip\}/${DB_ZIP}}"   # {zip} in MEDIA_URL stands for the file name
  if [[ -r "$zip" ]]; then return 0; fi
  if [[ -z "$MEDIA_URL" ]]; then
    if (( DRY_RUN )); then log_warn "installation media not found: ${zip}"; return 0; fi
    die "installation media not readable: ${zip} (copy it there, or set MEDIA_URL)"
  fi
  ensure_tree "$MEDIA_DIR" 755
  log_info "downloading ${DB_ZIP} from $(redact_url "$url")"
  if (( DRY_RUN )); then
    log_cmd "RUN(${OS_USER}): curl -fsSLg --retry 3 -K - -o ${tmp}  (URL on stdin)"
    return 0
  fi
  if ! printf 'url = "%s"\n' "${url//\"/%22}" \
      | as_oracle curl -fsSLg --retry 3 --retry-delay 5 -K - -o "$tmp"; then
    RUN_TOLERATE=1 as_oracle rm -f "$tmp" || true
    die "download of ${DB_ZIP} failed (see ${CUR_LOG})"
  fi
  if [[ -n "$MEDIA_SHA256" ]]; then
    got="$(oracle_capture sha256sum "$tmp" | awk '{print tolower($1)}')"
    want="${MEDIA_SHA256,,}"
    if [[ "$got" != "$want" ]]; then
      RUN_TOLERATE=1 as_oracle rm -f "$tmp" || true
      die "checksum mismatch for ${DB_ZIP}: expected ${want}, got ${got}"
    fi
    log_info "checksum verified (sha256)"
  else
    log_warn "MEDIA_SHA256 not set: the download was not verified"
  fi
  as_oracle mv "$tmp" "$zip"
}

# True when ORACLE_HOME is registered in an Oracle central inventory (so runInstaller really finished).
# The gold-image zip already contains bin/oracle, so that file alone does not prove an installation.
home_registered() {
  local inv f loc
  loc="$(sed -n 's/^inventory_loc=//p' "${ORAINST_FILE:-/etc/oraInst.loc}" 2>/dev/null | head -n1)"
  for inv in "$INVENTORY_DIR" "$loc"; do
    f="${inv}/ContentsXML/inventory.xml"
    if [[ -n "$inv" && -r "$f" ]] && grep -qF "LOC=\"${ORACLE_HOME}\"" "$f"; then return 0; fi
  done
  return 1
}

step_software() {
  log_section "software on ${THIS_HOST} (${THIS_ROLE}), ${ORACLE_VERSION}"
  local marker="${ORACLE_HOME}/.dbctl_root_done" inst="${ORACLE_HOME}/.dbctl_install_done" zip="${MEDIA_DIR}/${DB_ZIP}" rsp
  local -a ri
  local installed=0

  if [[ -x "${ORACLE_HOME}/bin/oracle" && -f "$marker" ]]; then
    log_info "Oracle home already installed and configured: ${ORACLE_HOME}"
    return 0
  fi

  if [[ -x "${ORACLE_HOME}/bin/oracle" ]] && { [[ -f "$inst" ]] || home_registered; }; then installed=1; fi

  if (( ! installed )); then
    if [[ -x "${ORACLE_HOME}/bin/oracle" ]]; then
      log_warn "${ORACLE_HOME} holds Oracle files but is not a finished installation (an earlier run stopped before runInstaller completed); running the installer again"
    fi
    software_fetch_media
    as_oracle unzip -q -o "$zip" -d "$ORACLE_HOME"

    RSP_EXTRA=""
    if [[ -n "$INSTALL_RSP_EXTRA_FILE" ]]; then
      [[ -r "$INSTALL_RSP_EXTRA_FILE" ]] || die "INSTALL_RSP_EXTRA_FILE not readable: ${INSTALL_RSP_EXTRA_FILE}"
      RSP_EXTRA="$(<"$INSTALL_RSP_EXTRA_FILE")"
    fi
    rsp="${ORACLE_HOME}/dbctl_db_install.rsp"
    install_file "${DBCTL_HOME}/templates/db_install.rsp.tpl" "$rsp" 600 "$OS_USER" "$OINSTALL_GROUP"

    ri=("${ORACLE_HOME}/runInstaller" -silent -ignorePrereqFailure -waitforcompletion -responseFile "$rsp")
    if [[ -n "$APPLY_RU_DIR" ]]; then ri+=(-applyRU "$APPLY_RU_DIR"); fi
    # exit code 6 = completed, root scripts still to run
    RUN_OK_RCS="6" as_oracle "${ri[@]}"
    as_root rm -f "$rsp"
    as_oracle touch "$inst"
  else
    log_info "binaries present and registered in the inventory; resuming at root scripts"
  fi

  if (( DRY_RUN )) || [[ -x "${INVENTORY_DIR}/orainstRoot.sh" ]]; then
    as_root "${INVENTORY_DIR}/orainstRoot.sh"
  fi
  as_root "${ORACLE_HOME}/root.sh"
  as_oracle touch "$marker"
}
