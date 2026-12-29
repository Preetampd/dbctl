VERSION := $(shell sed -n 's/^DBCTL_VERSION="\(.*\)"/\1/p' lib/common.sh)
SCRIPTS := dbctl.sh $(wildcard lib/*.sh) packaging/install-layout.sh packaging/build-rpm.sh tests/run_tests.sh $(wildcard tests/mock/bin/*)

.PHONY: test lint check dist rpm clean

test:            ## run the automated suite (no root, no Oracle needed)
	bash tests/run_tests.sh

lint:            ## ShellCheck (skipped with a notice if not installed)
	@if command -v shellcheck >/dev/null 2>&1; then shellcheck -x -S warning $(SCRIPTS) && echo "shellcheck: clean"; \
	else echo "shellcheck not installed - skipping lint"; fi

check: lint test ## lint + tests

dist: check      ## build dist/dbctl-<version>.tar.gz
	mkdir -p dist
	tar --exclude=./dist --exclude=./logs --exclude=./conf/dbctl.conf --exclude='./.git' \
	    --transform 's,^\.,dbctl-$(VERSION),' -czf dist/dbctl-$(VERSION).tar.gz .
	@echo "built dist/dbctl-$(VERSION).tar.gz"

rpm:             ## build the RPM (run on Oracle Linux / RHEL 8 or 9 with rpm-build installed)
	packaging/build-rpm.sh

clean:
	rm -rf dist logs
