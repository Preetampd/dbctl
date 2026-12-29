#!/usr/bin/env bash
# Copyright 2026 Preetam H Dalabanjan
# SPDX-License-Identifier: Apache-2.0
# dbctl platform layer: cloud-agnostic by design.
# dbctl never calls a cloud API. It only needs SSH access to Linux servers, plus a few
# platform-aware checks, hints and defaults so the same workflows run on OCI, AWS, Azure, GCP,
# Alibaba Cloud, OpenStack, VMware or bare metal.
# shellcheck shell=bash disable=SC2034

CLOUD_PROVIDERS="auto oci aws azure gcp alibaba openstack vmware onprem other"

_dmi() {
  local f="${DMI_DIR:-/sys/class/dmi/id}/$1"
  if [[ -r "$f" ]]; then cat "$f" 2>/dev/null || true; fi
}

# Looks only at local hardware identifiers (no network calls). Sets CLOUD_DETECTED.
detect_platform() {
  local blob
  blob=" $(_dmi sys_vendor) | $(_dmi product_name) | $(_dmi chassis_asset_tag) | $(_dmi bios_vendor) | $(_dmi product_version) "
  CLOUD_DETECTED="none"
  case "$blob" in
    *OracleCloud*) CLOUD_DETECTED="oci" ;;
    *7783-7084-3265-9085-8269-3286-77*) CLOUD_DETECTED="azure" ;;
    *"Alibaba Cloud"*) CLOUD_DETECTED="alibaba" ;;
    *"Google Compute Engine"*|*" Google "*) CLOUD_DETECTED="gcp" ;;
    *Amazon*|*amazon*) CLOUD_DETECTED="aws" ;;
    *OpenStack*) CLOUD_DETECTED="openstack" ;;
    *VMware*) CLOUD_DETECTED="vmware" ;;
  esac
}

# Effective platform: CLOUD_PROVIDER from the config wins over detection.
detect_cloud() {
  detect_platform
  if [[ "${CLOUD_PROVIDER:-auto}" == "auto" ]]; then
    CLOUD_NAME="$CLOUD_DETECTED"
  else
    CLOUD_NAME="$CLOUD_PROVIDER"
  fi
}

# Default SSH login user per platform (an explicit SSH_USER always wins).
platform_ssh_user() {
  case "${1:-auto}" in
    oci) echo "opc" ;;
    aws) echo "ec2-user" ;;
    azure) echo "azureuser" ;;
    *) echo "root" ;;
  esac
}

cloud_network_hint() {
  local p="${LISTENER_PORT:-1521}"
  case "$1" in
    oci) echo "allow TCP ${p} between the servers in the VCN security list or network security group (NSG)" ;;
    aws) echo "allow TCP ${p} between the servers in the EC2 security group" ;;
    azure) echo "allow TCP ${p} between the servers in the network security group (NSG)" ;;
    gcp) echo "add a VPC firewall rule allowing tcp:${p} between the servers (use network tags)" ;;
    alibaba) echo "allow TCP ${p} between the servers in the ECS security group" ;;
    openstack) echo "allow tcp ${p} between the servers in the security group (Neutron)" ;;
  esac
}

cloud_storage_hint() {
  case "$1" in
    oci) echo "attach block volumes and list them in MOUNT_SPECS (stable names: /dev/oracleoci/oraclevd*)" ;;
    aws) echo "attach EBS volumes and list them in MOUNT_SPECS; instance-store disks lose data when the instance stops" ;;
    azure) echo "use managed data disks; the temporary disk (/mnt or /mnt/resource) is wiped on redeploy" ;;
    gcp) echo "attach persistent disks and list them in MOUNT_SPECS (stable names: /dev/disk/by-id/google-*); local SSD is ephemeral" ;;
    alibaba) echo "attach cloud disks (ESSD) and list them in MOUNT_SPECS" ;;
    openstack) echo "attach Cinder volumes and list them in MOUNT_SPECS" ;;
  esac
}

cloud_time_hint() {
  case "$1" in
    aws) echo "for AWS add 'server 169.254.169.123 prefer iburst' (Amazon Time Sync Service) to chrony.conf" ;;
    gcp) echo "for GCP add 'server metadata.google.internal iburst' to chrony.conf" ;;
    azure) echo "for Azure use the host clock: 'refclock PHC /dev/ptp_hyperv poll 3 dpoll -2 offset 0' in chrony.conf" ;;
    oci) echo "for OCI add 'server 169.254.169.254 iburst' to chrony.conf" ;;
  esac
}

# Filesystem type and mount point holding PATH (nearest existing parent).
# Test overrides: DBCTL_FAKE_FSTYPE, DBCTL_FAKE_MOUNT.
path_fs_info() {
  local p="$1" fs mp
  if [[ -n "${DBCTL_FAKE_FSTYPE:-}" ]]; then
    echo "${DBCTL_FAKE_FSTYPE} ${DBCTL_FAKE_MOUNT:-/u02}"
    return 0
  fi
  while [[ ! -d "$p" && "$p" != "/" ]]; do p="$(dirname "$p")"; done
  if command -v findmnt >/dev/null 2>&1; then
    fs="$(findmnt -no FSTYPE -T "$p" 2>/dev/null || true)"
    mp="$(findmnt -no TARGET -T "$p" 2>/dev/null || true)"
  fi
  if [[ -z "${fs:-}" ]]; then
    fs="$(df -PT "$p" 2>/dev/null | awk 'NR==2 {print $2}')"
    mp="$(df -P "$p" 2>/dev/null | awk 'NR==2 {print $6}')"
  fi
  echo "${fs:-unknown} ${mp:-/}"
}
