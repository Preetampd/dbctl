# Security

dbctl runs as root and as the Oracle OS user, and it handles database passwords, so security problems matter.

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's private vulnerability reporting for this repository
(the "Report a vulnerability" button under the Security tab). Describe what you found and how to reproduce it.
You will get an answer as soon as the maintainer can read it; this is a small, volunteer-run project, so please
allow some days.

## What counts

- A password, key or secret reaching a log, a report, a generated script or a process list.
- A way to make dbctl run commands from untrusted input (config values, host names, file names).
- A change to a production primary that was not confirmed by the operator.

## Supported versions

Only the latest release receives fixes.
