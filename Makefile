.PHONY: all elm run-tauri dev build-tauri test-tauri clean-tauri run-go build-go test-go check-parity check-invariants check-schema check-protocol e2e clean-go

ELM       := elm
CARGO     := cargo
GO        := go
ELM_SRC   := src-elm
TAURI     := src-tauri
SRC_GO := src-go
NPM       := npm

all: elm

# Compile Elm frontend
elm:
	cd $(ELM_SRC) && $(ELM) make src/Main.elm --output=elm.js

# ─── Tauri desktop app ──────────────────────────────────────────────

# Run the Tauri desktop app (auto-compiles Elm first)
run-tauri: elm
	cd $(TAURI) && $(CARGO) run

# Alias for run-tauri
dev: run-tauri

# Build release binary
build-tauri: elm
	cd $(TAURI) && $(CARGO) tauri build

# Run Tauri test suites (Rust unit tests + Elm tests)
test-tauri:
	cd $(TAURI) && $(CARGO) test
	cd $(ELM_SRC) && elm-test

# Clean Tauri build artifacts
clean-tauri:
	rm -f $(ELM_SRC)/elm.js
	cd $(TAURI) && $(CARGO) clean
	rm -rf $(ELM_SRC)/elm-stuff

# ─── Go backend (browser/HTTP; shares the Elm client) ───────────────

# Run the Go backend: serves the Elm client + RPC/WS API.
# Binds 0.0.0.0 so the dev machine can be reached over SSH port
# forwarding or the LAN (e.g. http://<host>:8765). Add --token <t> to
# require a bearer token when the port is reachable by others.
run-go: elm
	cd $(SRC_GO) && $(GO) run ./cmd/alayaface-server --addr 0.0.0.0:8765 --static ../src-elm

# Build the Go backend binary
build-go: elm
	cd $(SRC_GO) && $(GO) build -o bin/alayaface-server ./cmd/alayaface-server

# Backend command-parity check: the Elm client runs against both the
# Tauri (Rust) commands and the Go RPC registry; drift breaks one
# deployment silently. Also validates the command names bridge.js invokes.
.PHONY: check-parity
check-parity:
	./scripts/check-backend-parity.sh

# Layout invariants: windowPositions may only be READ through
# App/Windows' winRect/winRectList/hasWin (INV1), and the JS bridge stays
# free of solo behavior (SD7). The Elm client draws, drags and chains off
# geometry; a second read path means two models of what is on screen.
.PHONY: check-invariants
check-invariants:
	./scripts/check-layout-invariants.sh

# Config schema checks: AlayaFace writes model.conf and mcp.conf whole, so it
# must model every field AlayaCore reads — an unmodelled key is uneditable in
# the client (carried through extras), and a key the client invents is a line
# the core cannot parse. Compares src-elm/src/Session/ModelConfig.elm and
# src-elm/src/App/McpConfig.elm against AlayaCore (or the checked-in fixtures
# when AlayaCore, a separate repo, is not checked out).
.PHONY: check-schema
check-schema:
	./scripts/check-model-schema.sh
	./scripts/check-mcp-schema.sh

# Protocol drift check: the eight facts about AlayaCore's wire format that this
# repo duplicates, plus the one contract that is entirely ours (the CO command
# names the client renders vs the names the backends send) — message-version, the TLV tag alphabet, the session states it
# broadcasts, the command names we send, the input modality vocabulary
# model.conf's input-modalities draws from, the protocol-type vocabulary
# model.conf's protocol-type takes, the built-in tool names Session.ToolView
# renders per tool, and the argument keys each of those tools declares (v27
# renamed four of them and every other axis stayed green). Compares them against AlayaCore
# when it is checked out next door (refreshing testdata/alayacore-*.txt), and
# against those fixtures otherwise, which is what CI has.
.PHONY: check-protocol
check-protocol:
	./scripts/check-alayacore-protocol.sh

# Stylesheet parse check: a CSS rule the browser cannot read is dropped with
# no error at all. style.css carried exactly that — `//` prose above :root ate
# the whole design-token block, so 133 var(--token) declarations applied
# nothing (and two "drop orphaned CSS" commits left selector-less bodies).
# Node only, no browser: it guards the same files elm-test runs on.
.PHONY: check-css
check-css:
	node scripts/check-css-parse.mjs

# Run Go backend test suites. -race is not optional: the backends are
# concurrent by design (session readers, the hub, graceful close), CI runs it
# too, so this target must not be the one place that silently skips it.
test-go:
	cd $(SRC_GO) && $(GO) vet ./... && $(GO) test ./... -race

# Headless-browser E2E for Plan Mode (Go backend + fakecore + system
# Chrome). Requires node + puppeteer-core (npm install once in e2e/) and
# google-chrome on PATH. No real model needed.
# Which scripts to run comes from e2e/scripts.txt — the SAME file CI reads.
# Four scripts rotted for weeks because they were in neither runner's list
# (and the lists had already drifted: CI ran 2, this target ran 7).
# Every script runs even after a failure and the target fails if any did:
# `|| exit 1` stops at the first and hides the rest.
e2e: elm
	cd e2e && $(NPM) install
	cd e2e && failed=""; for t in $$(grep -v '^\s*\#' scripts.txt | grep -v '^\s*$$'); do \
		echo "== $$t-e2e.mjs"; node "$$t-e2e.mjs" || failed="$$failed $$t"; done; \
	if [ -n "$$failed" ]; then echo "FAILED e2e suites:$$failed"; exit 1; fi; \
	echo "all e2e suites passed"

# Clean Go build artifacts
clean-go:
	rm -rf $(SRC_GO)/bin
