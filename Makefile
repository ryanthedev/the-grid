.PHONY: integration-test run run-clean install-dev help build server cli viewer test clean server-test server-clean run-server install dist dev reset-accessibility setup-signing server-universal cli-universal viewer-universal dist-universal generate-version generate-skill generate-cli

# Version from VERSION file
VERSION := $(shell cat VERSION)
COMMIT  := $(shell git rev-parse HEAD 2>/dev/null || echo "unknown")

# Code signing identity for development builds
# Create this certificate once in Keychain Access:
#   1. Open Keychain Access
#   2. Menu: Keychain Access → Certificate Assistant → Create a Certificate
#   3. Name: thegrid-dev
#   4. Identity Type: Self-Signed Root
#   5. Certificate Type: Code Signing
#   6. Click Create
# This gives stable signatures so TCC remembers accessibility permissions.
CODESIGN_IDENTITY ?= thegrid-dev
# Use $(CURDIR) so it works from worktrees and CI
ENTITLEMENTS := $(CURDIR)/grid-server/thegrid.entitlements

# Default target - build everything
all: build

# Build server and CLI
build: server cli
	@echo "✓ Built all components"

# Generate Version.swift with build-time version info
generate-version:
	@echo "// Auto-generated - do not edit" > grid-server/Sources/GridServer/Version.swift
	@echo "let GridServerVersion = \"$(VERSION)\"" >> grid-server/Sources/GridServer/Version.swift
	@echo "let GridServerCommit = \"$(COMMIT)\"" >> grid-server/Sources/GridServer/Version.swift
	@echo "// Auto-generated - do not edit" > grid-server/Sources/GridCLI/Version.swift
	@echo "let GridCLIVersion = \"$(VERSION)\"" >> grid-server/Sources/GridCLI/Version.swift

# Embed skills/thegrid/SKILL.md into the CLI (see scripts/generate-skill.sh)
generate-skill:
	@./scripts/generate-skill.sh

# Everything the CLI target needs before `swift build` can see it
generate-cli: generate-version generate-skill

# Server targets
server: generate-cli
	@echo "Building grid-server..."
	@cd grid-server && swift build

# Viewer target (standalone image/media viewer)
viewer:
	@echo "Building grid-viewer..."
	@cd grid-server && swift build --product grid-viewer

server-release: generate-cli
	@echo "Building grid-server (release)..."
	@cd grid-server && swift build -c release

server-test: generate-cli
	@echo "Running grid-server tests..."
	@cd grid-server && swift test

server-clean:
	@echo "Cleaning grid-server..."
	@cd grid-server && swift package clean

# CLI target (Swift)
cli: generate-cli
	@echo "Building grid-cli (Swift)..."
	@cd grid-server && swift build --product grid-cli

# Combined targets
test: server-test
	@echo "✓ All tests passed"

# Live end-to-end tests against the RUNNING server, the real MCP binary and real
# apps. Takes over the mouse and keyboard for about a minute, opens Calculator
# and TextEdit, then quits them and restores the saved grid state and focus.
integration-test:
	@./scripts/integration-test.py

clean: server-clean
	@echo "✓ Cleaned all components"

# Quick verification
verify: build test
	@echo "✓ Build and test verification complete"

# Distribution tarball (single architecture - for local use)
dist: server-release cli
	@echo "Creating distribution tarball v$(VERSION)..."
	@rm -rf dist
	@mkdir -p dist/thegrid-$(VERSION)/bin
	@cp grid-server/.build/release/grid-server dist/thegrid-$(VERSION)/bin/
	@cp grid-server/.build/release/grid-cli dist/thegrid-$(VERSION)/bin/thegrid
	@cp VERSION dist/thegrid-$(VERSION)/
	@cp LICENSE dist/thegrid-$(VERSION)/ 2>/dev/null || echo "No LICENSE file"
	@cp README.md dist/thegrid-$(VERSION)/ 2>/dev/null || true
	@cd dist && tar -czf thegrid-$(VERSION).tar.gz thegrid-$(VERSION)
	@echo ""
	@echo "Distribution tarball created:"
	@ls -lh dist/thegrid-$(VERSION).tar.gz
	@echo ""
	@echo "SHA256:"
	@shasum -a 256 dist/thegrid-$(VERSION).tar.gz

# Universal binary builds (arm64 + x86_64)
server-universal: generate-cli
	@echo "Building grid-server (universal binary)..."
	@cd grid-server && swift build -c release --arch arm64 --arch x86_64
	@echo "Verifying universal binary..."
	@if ! file grid-server/.build/apple/Products/Release/grid-server | grep -q "universal binary"; then \
		echo "Error: Failed to create universal binary for grid-server"; \
		exit 1; \
	fi

cli-universal: generate-cli
	@echo "Building grid-cli universal binary..."
	@cd grid-server && swift build -c release --product grid-cli --arch arm64 --arch x86_64
	@echo "Verifying universal binary..."
	@if ! file grid-server/.build/apple/Products/Release/grid-cli | grep -q "universal binary"; then \
		echo "Error: Failed to create universal binary for grid-cli"; \
		exit 1; \
	fi
	@echo "Created universal binary: grid-server/.build/apple/Products/Release/grid-cli"
	@file grid-server/.build/apple/Products/Release/grid-cli

viewer-universal:
	@echo "Building grid-viewer (universal binary)..."
	@cd grid-server && swift build -c release --product grid-viewer --arch arm64 --arch x86_64
	@echo "Verifying universal binary..."
	@if ! file grid-server/.build/apple/Products/Release/grid-viewer | grep -q "universal binary"; then \
		echo "Error: Failed to create universal binary for grid-viewer"; \
		exit 1; \
	fi
	@echo "Created universal binary: grid-server/.build/apple/Products/Release/grid-viewer"
	@file grid-server/.build/apple/Products/Release/grid-viewer

# Create GridServer.app bundle
app-bundle: server-universal
	@echo "Creating GridServer.app bundle..."
	@rm -rf dist/GridServer.app
	@mkdir -p dist/GridServer.app/Contents/MacOS
	@mkdir -p dist/GridServer.app/Contents/Resources
	@cp grid-server/.build/apple/Products/Release/grid-server dist/GridServer.app/Contents/MacOS/
	@cp grid-server/Info.plist dist/GridServer.app/Contents/
	@sed -i '' "s/VERSION_PLACEHOLDER/$(VERSION)/g" dist/GridServer.app/Contents/Info.plist
	@grep -q "$(VERSION)" dist/GridServer.app/Contents/Info.plist || (echo "ERROR: Version substitution failed" && exit 1)
	@echo "Signing app bundle with identity '$(CODESIGN_IDENTITY)'..."
	@codesign -fs "$(CODESIGN_IDENTITY)" --entitlements $(ENTITLEMENTS) dist/GridServer.app/Contents/MacOS/grid-server
	@codesign -fs "$(CODESIGN_IDENTITY)" --entitlements $(ENTITLEMENTS) dist/GridServer.app
	@echo "Verifying app bundle..."
	@codesign --verify --verbose dist/GridServer.app
	@codesign -dv dist/GridServer.app 2>&1 | head -5
	@echo "✓ GridServer.app created"

# Distribution tarball with universal binaries (for Homebrew)
dist-universal: app-bundle cli-universal viewer-universal
	@echo "Creating universal distribution tarball v$(VERSION)..."
	@rm -rf dist/thegrid-$(VERSION)
	@mkdir -p dist/thegrid-$(VERSION)/bin
	@cp -R dist/GridServer.app dist/thegrid-$(VERSION)/
	@cp grid-server/.build/apple/Products/Release/grid-cli dist/thegrid-$(VERSION)/bin/thegrid
	@cp grid-server/.build/apple/Products/Release/grid-viewer dist/thegrid-$(VERSION)/bin/
	@cp VERSION dist/thegrid-$(VERSION)/
	@cp LICENSE dist/thegrid-$(VERSION)/ 2>/dev/null || echo "No LICENSE file"
	@cp README.md dist/thegrid-$(VERSION)/ 2>/dev/null || true
	@printf '    prefix.install "GridServer.app"\n    bin.install "bin/thegrid"\n    bin.install "bin/grid-viewer"\n    bin.install_symlink prefix/"GridServer.app/Contents/MacOS/grid-server"\n' > dist/thegrid-$(VERSION)/FORMULA_INSTALL
	@cd dist && tar -czf thegrid-$(VERSION)-darwin-universal.tar.gz thegrid-$(VERSION)
	@echo ""
	@echo "Universal distribution tarball created:"
	@ls -lh dist/thegrid-$(VERSION)-darwin-universal.tar.gz
	@echo ""
	@echo "SHA256:"
	@shasum -a 256 dist/thegrid-$(VERSION)-darwin-universal.tar.gz
	@echo ""
	@echo "Verify contents:"
	@file dist/thegrid-$(VERSION)/GridServer.app/Contents/MacOS/grid-server
	@file dist/thegrid-$(VERSION)/bin/thegrid
	@file dist/thegrid-$(VERSION)/bin/grid-viewer
# Show help
help:
	@echo "TheGrid Monorepo Build System"
	@echo ""
	@echo "Main targets:"
	@echo "  all/build        - Build server and CLI (default)"
	@echo "  test             - Run all tests"
	@echo "  clean            - Clean all build artifacts"
	@echo "  verify           - Build and test everything"
	@echo "  dist             - Create distribution tarball (current arch)"
	@echo "  dist-universal   - Create universal binary tarball (arm64+x86_64)"
	@echo ""
	@echo "Development targets:"
	@echo "  dev              - Build debug GridServer.app bundle"
	@echo "  run              - Build and restart thegrid-dev service"
	@echo "  install-dev      - Install dev CLI to ~/.local/bin"
	@echo "  setup-signing    - Create code signing certificate (one-time)"
	@echo "  reset-accessibility - Reset TCC accessibility permissions"
	@echo ""
	@echo "Server targets:"
	@echo "  server           - Build grid-server (debug)"
	@echo "  server-release   - Build grid-server (release)"
	@echo "  server-test      - Run grid-server tests"
	@echo "  server-clean     - Clean grid-server build"
	@echo ""
	@echo "CLI targets:"
	@echo "  cli              - Build Swift CLI"
	@echo ""
	@echo "Usage examples:"
	@echo "  make dev          # Build debug app bundle"
	@echo "  make run          # Build and restart thegrid service"
	@echo "  make test         # Run all tests"
	@echo "  make dist         # Create distribution tarball"

# Debug app bundle (for development - required for Accessibility permissions)
APP_BUNDLE := grid-server/.build/debug/GridServer.app

# Where launchd expects the app (central location for all worktrees)
DEPLOY_LOCATION := $(HOME)/.local/state/thegrid/GridServer.app

# Build debug app bundle
dev: server viewer
	@echo "Creating debug GridServer.app bundle..."
	@mkdir -p $(APP_BUNDLE)/Contents/MacOS
	@mkdir -p $(APP_BUNDLE)/Contents/Resources
	@cp grid-server/.build/debug/grid-server $(APP_BUNDLE)/Contents/MacOS/
	@cp grid-server/Info.plist $(APP_BUNDLE)/Contents/
	@echo "Signing with identity '$(CODESIGN_IDENTITY)'..."
	@codesign -fs "$(CODESIGN_IDENTITY)" --entitlements $(ENTITLEMENTS) $(APP_BUNDLE)/Contents/MacOS/grid-server
	@codesign -fs "$(CODESIGN_IDENTITY)" --entitlements $(ENTITLEMENTS) $(APP_BUNDLE)
	@echo "✓ Debug GridServer.app built"
	@echo "Deploying to $(DEPLOY_LOCATION)..."
	@mkdir -p $$(dirname $(DEPLOY_LOCATION))
	@rm -rf $(DEPLOY_LOCATION)
	@cp -R $(APP_BUNDLE) $(DEPLOY_LOCATION)
	@echo "✓ Server deployed to $(DEPLOY_LOCATION)"

# Kill a running server and verify it is actually gone.
#
# The server runs under launchd (com.r.thegrid-dev) with KeepAlive, so a bare
# `pkill` is answered by an immediate respawn -- which the old survivor check
# then misread as "grid-server survived pkill -9" and aborted the run. Boot the
# service out first so launchd stops supervising it, then kill any stray
# instance that was started outside launchd. A real survivor after both steps
# still holds /tmp/grid-server.sock and would leave the next instance bound to
# an orphaned inode (server alive, `thegrid ping` refused), so that case must
# stop the run rather than hand us a split-brain pair.
define kill-grid
	@echo "Stopping thegrid-dev service..."
	@launchctl bootout gui/$$(id -u)/com.r.thegrid-dev 2>/dev/null; true
	@echo "Killing any stray grid-server processes..."
	@pkill -9 -f grid-server 2>/dev/null; true
	@sleep 0.5
	@if pgrep -f grid-server >/dev/null 2>&1; then \
		echo "✗ grid-server survived bootout + pkill -9 (pid $$(pgrep -f grid-server | tr '\n' ' '))"; \
		echo "  It still owns /tmp/grid-server.sock; starting a second instance would"; \
		echo "  unlink that socket and leave the CLI unable to connect. Kill it first."; \
		exit 1; \
	fi
endef

# launchd returns before the server is listening, so a command issued right
# after `make run` fails with "Cannot connect to /tmp/grid-server.sock".
# Poll ping for ~5s so the target only returns once the socket answers.
define wait-for-server
	@for i in $$(seq 1 25); do \
		if ~/.local/bin/thegrid ping >/dev/null 2>&1; then exit 0; fi; \
		sleep 0.2; \
	done; \
	echo "✗ server did not answer ping within 5s"; exit 1
endef

# Build and restart thegrid service.
#
# This target does NOT delete ~/.local/state/thegrid/*.json. state.json is the
# saved grid layout (every window-to-cell assignment) and thegrid-server.json is
# the diagnostic log -- wiping both on every rebuild destroyed the user's layout
# and the evidence needed to debug why. Use `make run-clean` for a deliberate
# reset. Only the derived config cache is cleared here.
run: dev install-dev
	$(call kill-grid)
	@echo "Clearing config cache..."
	@rm -f ~/.cache/thegrid/config.merged.yaml
	@echo "Restarting thegrid-dev service..."
	@services restart thegrid-dev
	$(call wait-for-server)
	@echo "✓ Service restarted (state and logs preserved)"

# Rebuild and restart from a clean slate. Discards the saved grid layout and
# every log in the state dir -- opt in explicitly when that is what you want.
run-clean: dev install-dev
	$(call kill-grid)
	@echo "Clearing state, logs, and config cache..."
	@rm -f ~/.local/state/thegrid/*.json
	@rm -f ~/.cache/thegrid/config.merged.yaml
	@echo "Restarting thegrid-dev service..."
	@services restart thegrid-dev
	$(call wait-for-server)
	@echo "✓ Service restarted (state and logs cleared)"

# Install dev build to ~/.local/bin
# `install` unlinks the target first. `cp` overwrote the running binary in
# place, which left the kernel holding a stale code signature for that inode
# and every later exec of ~/.local/bin/thegrid died with SIGKILL while a
# long-lived `thegrid mcp serve` was still running from it.
install-dev: cli viewer
	@mkdir -p ~/.local/bin
	@install -m 755 grid-server/.build/debug/grid-cli ~/.local/bin/thegrid
	@install -m 755 grid-server/.build/debug/grid-viewer ~/.local/bin/grid-viewer
	@echo "✓ Installed dev CLI to ~/.local/bin/thegrid"
	@echo "✓ Installed grid-viewer to ~/.local/bin/grid-viewer"
	@# Keep an installed skill in step with the tools this CLI now serves; an agent
	@# reading a stale skill never learns about new tools. Skill only: the MCP
	@# registration is left alone, and nothing is installed for a dev who never ran it.
	@if [ -f ~/.claude/skills/thegrid/SKILL.md ]; then ~/.local/bin/thegrid mcp install --skill-only >/dev/null && echo "✓ Refreshed ~/.claude/skills/thegrid"; fi

# Tail server logs (real-time streaming)
tail-server:
	@tail -f ~/.local/state/thegrid/thegrid-server.json | jq --unbuffered -c '{ev: .ev, data: .data}'

# Tail both logs
tail:
	@tail -f ~/.local/state/thegrid/*.json | jq --unbuffered -c '{ev: .ev, data: .data}'

# Reset accessibility permissions (use when TCC gets confused)
reset-accessibility:
	@./scripts/reset-accessibility.sh

# Setup code signing certificate (one-time)
setup-signing:
	@./scripts/create-dev-certificate.sh
