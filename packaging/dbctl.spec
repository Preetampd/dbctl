# dbctl RPM spec - one noarch package for Oracle Linux / RHEL 8 and 9.
# Build with packaging/build-rpm.sh (it fills in the version and the source tarball).
%{!?dbctl_version:%global dbctl_version 0.0.0}
%{!?dbctl_release:%global dbctl_release 1}

# the scripts use '#!/usr/bin/env bash'; do not let the build rewrite shebangs or strip anything
%global __brp_mangle_shebangs %{nil}
%global debug_package %{nil}

Name:           dbctl
Version:        %{dbctl_version}
Release:        %{dbctl_release}%{?dist}
Summary:        Oracle Database install, create and Data Guard automation
License:        Apache-2.0
Vendor:         Preetam H Dalabanjan
Packager:       Preetam H Dalabanjan
BuildArch:      noarch
Source0:        %{name}-%{version}.tar.gz
Requires:       bash >= 4.4
Requires:       openssh-clients
Requires:       tar
Requires:       curl
Requires:       unzip

%description
dbctl automates Oracle Database 19c and 26ai on Oracle Linux and RHEL 8 and 9:
operating-system preparation and software installation, database creation, and
Data Guard (a new primary and standby, or a standby for an existing primary), on one or
many servers, on-premises or in OCI, AWS, Azure, GCP and other clouds.
It is plain Bash and needs only SSH access to the servers.

Configuration: /etc/dbctl/dbctl.conf (create it with: dbctl init --workflow create)
Logs:          /var/log/dbctl

%prep
%setup -q

%install
rm -rf %{buildroot}
bash packaging/install-layout.sh %{buildroot} "$PWD"

%files
/opt/dbctl
%attr(0755,root,root) /usr/bin/dbctl
%dir %attr(0750,root,root) /etc/dbctl
%dir %attr(0750,root,root) /etc/dbctl/hosts.d
%dir %attr(0750,root,root) /var/log/dbctl

%post
if [ "$1" -eq 1 ]; then
  echo "dbctl installed. Next: dbctl init --workflow create    (then edit /etc/dbctl/dbctl.conf)"
fi
exit 0

%changelog
* Mon Nov 02 2026 Preetam H Dalabanjan - %{dbctl_version}-%{dbctl_release}
- RPM package for Oracle Linux and RHEL 8 and 9
