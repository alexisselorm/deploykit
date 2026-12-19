PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
DISTDIR ?= dist
VERSION := $(shell cat VERSION)
NAME := deploykit-$(VERSION)
TARBALL := $(DISTDIR)/$(NAME).tar.gz
TUI_PYTHON ?= python3
TUI_FILES := tui/pyproject.toml tui/requirements.txt tui/uv.lock $(wildcard tui/src/deploykit_tui/*.py)

.PHONY: all help dist install uninstall lint test tui-test check clean

all: help

help:
	@printf '%s\n' \
	  'make dist                     build $(TARBALL) and its .sha256' \
	  'make install [PREFIX=DIR]     install into DIR/lib/deploykit and DIR/bin/kit' \
	  'make uninstall [PREFIX=DIR]   remove that installation' \
	  'make lint                     run shellcheck' \
	  'make test                     run the bats suite' \
	  'make tui-test                 run the TUI tests' \
	  'make check                    run lint and test' \
	  'make clean                    remove dist/'

$(TARBALL): install.sh deploykit.sh VERSION bin/kit LICENSE README.md scripts/install-deps.sh remote/remote.sh remote/traefik/docker-compose.yml $(wildcard lib/*.sh) $(TUI_FILES)
	rm -rf "$(DISTDIR)/stage"
	mkdir -p "$(DISTDIR)/stage/$(NAME)"
	cp -pR bin lib remote scripts deploykit.sh VERSION README.md LICENSE install.sh "$(DISTDIR)/stage/$(NAME)/"
	mkdir -p "$(DISTDIR)/stage/$(NAME)/tui/src/deploykit_tui"
	cp -p tui/pyproject.toml tui/requirements.txt tui/uv.lock "$(DISTDIR)/stage/$(NAME)/tui/"
	cp -p tui/src/deploykit_tui/*.py "$(DISTDIR)/stage/$(NAME)/tui/src/deploykit_tui/"
	tar -C "$(DISTDIR)/stage" -czf "$(abspath $(TARBALL))" "$(NAME)"
	rm -rf "$(DISTDIR)/stage"
	cd "$(DISTDIR)" && { sha256sum "$(NAME).tar.gz" 2>/dev/null || shasum -a 256 "$(NAME).tar.gz"; } >"$(NAME).tar.gz.sha256"

dist: $(TARBALL)

install:
	./install.sh --from . --prefix "$(PREFIX)" --bin-dir "$(BINDIR)"

uninstall:
	./install.sh --uninstall --prefix "$(PREFIX)" --bin-dir "$(BINDIR)"

lint:
	shellcheck -x bin/kit deploykit.sh install.sh remote/remote.sh scripts/install-deps.sh tests/helpers.bash

test:
	bats --jobs "$$(( $$(nproc) * 2 ))" tests/

tui-test:
	PYTHONPATH=tui/src:tui $(TUI_PYTHON) -m pytest tui/tests

check: lint test

clean:
	rm -rf "$(DISTDIR)"
