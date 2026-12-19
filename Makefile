PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin
DISTDIR ?= dist
VERSION := $(shell cat VERSION)
NAME := deploykit-$(VERSION)
TARBALL := $(DISTDIR)/$(NAME).tar.gz

.PHONY: all help dist install uninstall lint test check clean

all: help

help:
	@printf '%s\n' \
	  'make dist                     build $(TARBALL) and its .sha256' \
	  'make install [PREFIX=DIR]     install into DIR/lib/deploykit and DIR/bin/kit' \
	  'make uninstall [PREFIX=DIR]   remove that installation' \
	  'make lint                     run shellcheck' \
	  'make test                     run the bats suite' \
	  'make check                    run lint and test' \
	  'make clean                    remove dist/'

$(TARBALL): install.sh deploykit.sh VERSION bin/kit LICENSE README.md scripts/install-deps.sh remote/remote.sh remote/traefik/docker-compose.yml $(wildcard lib/*.sh)
	rm -rf "$(DISTDIR)/stage"
	mkdir -p "$(DISTDIR)/stage/$(NAME)"
	cp -pR bin lib remote scripts deploykit.sh VERSION README.md LICENSE install.sh "$(DISTDIR)/stage/$(NAME)/"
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

check: lint test

clean:
	rm -rf "$(DISTDIR)"
