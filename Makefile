# Developer entry points. CI runs the same steps; see .github/workflows/ci.yml.
GO ?= go
BIN := bin/sev
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)

SHELLCHECK_IMAGE := koalaman/shellcheck@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
HADOLINT_IMAGE   := hadolint/hadolint@sha256:27086352fd5e1907ea2b934eb1023f217c5ae087992eb59fde121dce9c9ff21e
ACTIONLINT_IMAGE := rhysd/actionlint@sha256:887a259a5a534f3c4f36cb02dca341673c6089431057242cdc931e9f133147e9
GOVULNCHECK      := golang.org/x/vuln/cmd/govulncheck@v1.8.0
CHECK_JSONSCHEMA := check-jsonschema==0.38.2

SCRIPTS     := $(shell grep -rlE '^\#!(/usr/bin/env bash|/bin/bash)' scenarios .github/scripts hack/offline-checks hack/smoke | sort)
DOCKERFILES := $(shell find scenarios -name Dockerfile | sort)
SPECS       := $(wildcard scenarios/*/*/*/scenario.yaml)

.PHONY: all build install test test-docker fmt vet lint shellcheck pipes hadolint actionlint schema vuln validate changed demo clean help

all: build

## build: compile ./bin/sev
build:
	$(GO) build -ldflags "-X main.version=$(VERSION)" -o $(BIN) ./cmd/sev

## install: install sev to GOPATH/bin
install:
	$(GO) install -ldflags "-X main.version=$(VERSION)" ./cmd/sev

## test: run unit tests with -race
test:
	$(GO) test -race -count=1 ./...

## test-docker: the container hardening proof; fails instead of skipping when Docker is down
test-docker:
	SEV_REQUIRE_DOCKER=1 $(GO) test -race -count=1 -v -run 'TestContainerIsHardened|TestStartRefusesRootImage' ./internal/runtime/docker/

## fmt: verify Go files are gofmt-clean
fmt:
	@test -z "$$(gofmt -l . | tee /dev/stderr)" || (echo "gofmt: files above need formatting" && exit 1)

## vet: run go vet across all packages
vet:
	$(GO) vet ./...

## lint: run fmt, vet, shellcheck, pipes, hadolint, actionlint, and schema checks
lint: fmt vet shellcheck pipes hadolint actionlint schema

## shellcheck: uses a local shellcheck when installed, otherwise the pinned image
shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -S style $(SCRIPTS); \
	else \
		docker run --rm -v "$(CURDIR):/mnt:ro" $(SHELLCHECK_IMAGE) -S style $(SCRIPTS); \
	fi
	@echo "shellcheck: ok"

## pipes: reject pipelines ending in grep -q (fails under pipefail via SIGPIPE)
pipes:
	@if grep -rnE '\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*q' scenarios .claude/skills hack/smoke --include='*.sh'; then \
		echo "pipes: write 'cmd | grep PATTERN >/dev/null' in the lines above; under pipefail 'cmd | grep -q' fails when grep exits before cmd has finished writing"; \
		exit 1; \
	fi
	@echo "pipes: ok"

## hadolint: lint scenario Dockerfiles
hadolint:
	@for f in $(DOCKERFILES); do \
		if command -v hadolint >/dev/null 2>&1; then hadolint "$$f"; \
		else docker run --rm -i $(HADOLINT_IMAGE) hadolint - < "$$f"; fi || exit 1; \
	done
	@echo "hadolint: ok"

## actionlint: lint GitHub Actions workflows
actionlint:
	@if command -v actionlint >/dev/null 2>&1; then \
		actionlint; \
	else \
		docker run --rm -v "$(CURDIR):/repo:ro" --workdir /repo $(ACTIONLINT_IMAGE); \
	fi
	@echo "actionlint: ok"

## schema: every scenario.yaml against spec/scenario.schema.json
schema:
	@if command -v check-jsonschema >/dev/null 2>&1; then \
		check-jsonschema --schemafile spec/scenario.schema.json $(SPECS); \
	elif command -v pipx >/dev/null 2>&1; then \
		pipx run --spec $(CHECK_JSONSCHEMA) check-jsonschema --schemafile spec/scenario.schema.json $(SPECS); \
	else \
		docker run --rm -v "$(CURDIR):/w:ro" -w /w python:3.13-slim sh -c \
			"pip install -q $(CHECK_JSONSCHEMA) >/dev/null 2>&1 && check-jsonschema --schemafile spec/scenario.schema.json $(SPECS)"; \
	fi

## vuln: run govulncheck against the module
vuln:
	$(GO) run $(GOVULNCHECK) ./...

## validate: the loop every scenario must pass (needs Docker, kind, kubectl)
validate: build
	$(BIN) validate --all

## changed: the same loop for what the difference from BASE can affect (what CI runs for a pull request)
BASE ?= origin/main
changed: build
	$(BIN) validate --since $(BASE)

## demo: record docs/assets/demo.gif from a real runaway-logger session via VHS
demo: build
	@command -v vhs >/dev/null 2>&1 || (echo "demo: vhs not found; install with 'brew install vhs'" >&2 && exit 1)
	@rm -rf /tmp/sev-demo-home
	@mkdir -p docs/assets
	@vhs hack/demo/runaway-logger.tape; status=$$?; SEV_HOME=/tmp/sev-demo-home $(BIN) stop --all >/dev/null 2>&1 || true; rm -rf /tmp/sev-demo-home; exit $$status
	@test -s docs/assets/demo.gif || (echo "demo: docs/assets/demo.gif was not created" >&2 && exit 1)
	@size=$$(wc -c < docs/assets/demo.gif | tr -d ' '); \
	echo "demo: docs/assets/demo.gif is $$size bytes"; \
	test "$$size" -lt 2097152 || (echo "demo: docs/assets/demo.gif exceeds 2097152 bytes ($$size)" >&2 && exit 1)

## clean: remove build artifacts in bin/
clean:
	rm -rf bin

## help: print available targets and descriptions
help:
	@awk '/^## [a-zA-Z0-9_-]+: / {sub(/^## /, ""); idx = index($$0, ": "); printf "  %-14s %s\n", substr($$0, 1, idx - 1), substr($$0, idx + 2)}' $(MAKEFILE_LIST)
