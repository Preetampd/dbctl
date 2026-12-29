# Contributing to dbctl

Thanks for helping. dbctl is a Bash tool that touches real servers and databases, so the bar for changes is
"tested and explained", not "clever".

## Reporting a bug

Open an issue and fill in the template. The most useful thing you can give is the log file the run named at its
top, with passwords and URLs removed. If dbctl failed on a real Oracle system, say the Oracle version, the
operating system and the exact command: the automated tests use mock Oracle tools, so real-system reports are
the most valuable thing this project can get.

## Making a change

1. Fork the repository and create a branch.
2. Make the change. Keep it small and focused.
3. Run `make check`. It runs ShellCheck (`-S warning`) and the whole test suite, which needs no root and no Oracle.
4. Add a test in `tests/run_tests.sh` for what you changed. Mock Oracle and OS tools are in `tests/mock/bin/`.
5. Open a pull request and say how you tested it.

## Rules the code follows

- Plain Bash 4.4 or newer, `set -Eeuo pipefail`, no tools that are not on a stock Oracle Linux or RHEL server.
- Every step is safe to run twice.
- The SYS password is never written to a file, a log or a command line. It travels on standard input.
- dbctl never changes a production primary on its own. Changes go into a reviewable file and are applied only on
  explicit confirmation.
- No Oracle software, media or patches are ever added to this repository.
- Commands, SQL and RMAN scripts shown to the user must be exactly what is run.

## Licensing of contributions

By contributing you agree that your contribution is licensed under the Apache License 2.0, the same as the project.
