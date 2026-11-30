# Developer entry points. CI runs the same steps; see .github/workflows/ci.yml.
GO ?= go
BIN := bin/sev
VERSION ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)

SHELLCHECK_IMAGE := koalaman/shellcheck@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
HADOLINT_IMAGE   := hadolint/hadolint@sha256:27086352fd5e1907ea2b934eb1023f217c5ae087992eb59fde121dce9c9ff21e
GOVULNCHECK      := golang.org/x/vuln/cmd/govulncheck@v1.8.0
CHECK_JSONSCHEMA := check-jsonschema==0.38.2

SCRIPTS     := $(shell grep -rlE '^\#!(/usr/bin/env bash|/bin/bash)' scenarios .github/scripts | sort)
DOCKERFILES := $(shell find scenarios -name Dockerfile | sort)
SPECS       := $(wildcard scenarios/*/*/*/scenario.yaml)

.PHONY: all build test test-docker fmt vet lint shellcheck pipes hadolint schema vuln validate changed clean

all: build

build:
	$(GO) build -ldflags "-X main.version=$(VERSION)" -o $(BIN) ./cmd/sev

test:
	$(GO) test -race -count=1 ./...

## test-docker: the container hardening proof; fails instead of skipping when Docker is down
test-docker:
	SEV_REQUIRE_DOCKER=1 $(GO) test -race -count=1 -v -run 'TestContainerIsHardened|TestStartRefusesRootImage' ./internal/runtime/docker/

fmt:
	@test -z "$$(gofmt -l . | tee /dev/stderr)" || (echo "gofmt: files above need formatting" && exit 1)

vet:
	$(GO) vet ./...

lint: fmt vet shellcheck pipes hadolint schema

## shellcheck: uses a local shellcheck when installed, otherwise the pinned image
shellcheck:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -S style $(SCRIPTS); \
	else \
		docker run --rm -v "$(CURDIR):/mnt:ro" $(SHELLCHECK_IMAGE) -S style $(SCRIPTS); \
	fi
	@echo "shellcheck: ok"

## pipes: under pipefail, grep -q can leave before the writer has finished;
## the writer dies of SIGPIPE and a pipeline that matched fails
pipes:
	@if grep -rnE '\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*q' scenarios .claude/skills --include='*.sh'; then \
		echo "pipes: write 'cmd | grep PATTERN >/dev/null' in the lines above; under pipefail 'cmd | grep -q' fails when grep exits before cmd has finished writing"; \
		exit 1; \
	fi
	@echo "pipes: ok"

hadolint:
	@for f in $(DOCKERFILES); do \
		if command -v hadolint >/dev/null 2>&1; then hadolint "$$f"; \
		else docker run --rm -i $(HADOLINT_IMAGE) hadolint - < "$$f"; fi || exit 1; \
	done
	@echo "hadolint: ok"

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

vuln:
	$(GO) run $(GOVULNCHECK) ./...

## validate: the loop every scenario must pass (needs Docker, kind, kubectl)
validate: build
	$(BIN) validate --all

## changed: the same loop for what the difference from BASE can affect (what CI runs for a pull request)
BASE ?= origin/main
changed: build
	$(BIN) validate --since $(BASE)

clean:
	rm -rf bin
