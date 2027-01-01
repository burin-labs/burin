.PHONY: setup app build run check test lint fmt host-core bindings tui-binary swift-packages swift-build swift-test swift-test-all

# Plain commands for the Rust TUI and headless app, and for the Swift package.
# Pass focused arguments with ARGS, for example:
#
#	make test ARGS='-p burin-tui-util'
#	make swift-test ARGS='--filter AgentPipelineRunnerTests'

TUI := crates/burin-tui

# At most two builds or test runs at once on one machine; see the script.
SLOT := "$(CURDIR)/scripts/build-slot.sh"

# tree-sitter-dart names its tree-sitter submodule by SSH address, which fails
# without a GitHub key. This maps that one address to HTTPS, only for commands
# started from here, and writes no Git settings.
GIT_CONFIG_NEXT := $(or $(GIT_CONFIG_COUNT),0)
export GIT_CONFIG_KEY_$(GIT_CONFIG_NEXT) := url.https://github.com/tree-sitter/tree-sitter.insteadOf
export GIT_CONFIG_VALUE_$(GIT_CONFIG_NEXT) := git@github.com:tree-sitter/tree-sitter
export GIT_CONFIG_COUNT := $(shell expr $(GIT_CONFIG_NEXT) + 1)

# Install the pinned Harn runtime, and the Node workspace where pnpm exists.
# The Node tools lint the documentation; no build needs them.
setup:
	./scripts/fetch-harn.sh
	@if command -v pnpm >/dev/null; then pnpm install --frozen-lockfile; \
	else echo "pnpm not found: skipped the Node tools. Building Burin does not need them."; fi

build:
	cd $(TUI) && $(SLOT) cargo build -p burin-tui-app $(ARGS)

run:
	cd $(TUI) && cargo run -p burin-tui-app $(ARGS)

check:
	cd $(TUI) && $(SLOT) cargo check --locked $(ARGS)

test:
	cd $(TUI) && $(SLOT) $(CURDIR)/scripts/without-real-keys.sh cargo test --locked $(ARGS)

lint:
	cd $(TUI) && $(SLOT) cargo clippy --locked --all-targets $(ARGS) -- -D warnings

fmt:
	cd $(TUI) && cargo fmt --all $(ARGS)

# The Swift package links the Rust host core as a shared library, and its native
# tests drive the `burin` binary. Both build from crates/burin-tui on macOS.
PROFILE ?= debug
HOST_CORE := $(CURDIR)/.build/host-core/$(PROFILE)
# Kept apart from the TUI's own target folder: the two builds link SQLite
# differently, and in one folder each would invalidate the other's crates.
HOST_CORE_TARGET := $(CURDIR)/$(TUI)/target/host-core
SWIFT_LINK := -Xlinker -L$(HOST_CORE) -Xlinker -rpath -Xlinker $(HOST_CORE)

host-core:
	SDK="$$(xcrun --sdk macosx --show-sdk-path)" && \
	cd $(TUI) && \
	MACOSX_DEPLOYMENT_TARGET="$$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' $(CURDIR)/Sources/BurinApp/Info.plist)" \
	LIBSQLITE3_SYS_USE_PKG_CONFIG=1 SQLITE3_NO_PKG_CONFIG=1 SQLITE3_STATIC=0 \
	SQLITE3_LIB_DIR="$$SDK/usr/lib" SQLITE3_INCLUDE_DIR="$$SDK/usr/include" \
	$(SLOT) cargo build --locked --target-dir $(HOST_CORE_TARGET) -p burin-host-core-ffi $(if $(filter release,$(PROFILE)),--release)
	mkdir -p $(HOST_CORE)
	bash ./scripts/host-core/publish-library.sh $(HOST_CORE_TARGET)/$(PROFILE)/libburin_host_core_ffi.dylib $(HOST_CORE)/libburin_host_core_ffi.dylib

# "Burin Code.app", optimized, with Harn, the TUI program and all resources inside.
app:
	$(SLOT) ./build-app-bundle.sh

# Swift calls the host core through code generated from the built library. Run
# this after changing crates/burin-tui/host-core-ffi, and commit the result.
BINDINGS := $(CURDIR)/.build/host-core/bindings

bindings: host-core
	cd $(TUI) && $(SLOT) cargo build --locked --target-dir $(HOST_CORE_TARGET) -p burin-host-core-bindgen
	rm -rf $(BINDINGS)
	cd $(TUI) && $(HOST_CORE_TARGET)/debug/burin-host-core-bindgen generate $(HOST_CORE)/libburin_host_core_ffi.dylib \
		--language swift --config $(CURDIR)/scripts/host-core/uniffi.toml --out-dir $(BINDINGS) --no-format
	cp $(BINDINGS)/BurinHostCoreBindings.swift Sources/BurinHostCoreBindings/
	cp $(BINDINGS)/BurinHostCoreFFI.h Sources/BurinHostCoreFFI/
	cp $(BINDINGS)/BurinHostCoreFFI.modulemap Sources/BurinHostCoreFFI/module.modulemap

swift-packages:
	swift package resolve

# The app runs every chat on Burin's own program, and looks for it beside
# itself as `burin-cli`.
swift-build: host-core tui-binary
	$(SLOT) swift build $(SWIFT_LINK) $(ARGS)
	ln -f $(TUI)/target/debug/burin "$$(swift build --show-bin-path $(ARGS))/burin-cli"

tui-binary:
	cd $(TUI) && $(SLOT) cargo build --locked --target-dir target -p burin-tui-app --bin burin

# Without Rust edits, `make -o host-core -o tui-binary swift-test` reuses the
# library and the binary that an earlier run built. The tests start the real
# `burin`, so they run with an empty home and without the keys of the person
# running them. The build before that keeps the usual home and its caches.
swift-test: host-core tui-binary
	$(if $(findstring --skip-build,$(ARGS)),,$(SLOT) swift build --build-tests $(SWIFT_LINK))
	BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_CLI_BINARY=$(CURDIR)/$(TUI)/target/debug/burin \
		$(SLOT) ./scripts/without-real-keys.sh swift test --skip-build $(SWIFT_LINK) $(ARGS)

# Every test a Mac can run without prompting. Run it before a merge: it includes
# the tests that start a real agent, which CI's hosted Macs cannot run. The two
# tests left out by name use the login keychain. Do not set BURIN_HOME: each test
# process makes its own, and tests that share one change each other's settings.
# Last, the IDE's and the TUI's code write one metadata file at the same time.
swift-test-all:
	env -u BURIN_HOME BURIN_SKIP_KEYCHAIN=1 BURIN_RUN_HARN_SUBPROCESS_TESTS=1 $(MAKE) swift-test ARGS="--parallel --num-workers 8 --verbose \
	--skip testBundledHarnAcceptsCredentialBrokerHelperPrograms \
	--skip testFailingHelperReportsItsReasonWithoutEchoingTheCredential $(ARGS)"
	BURIN_SKIP_KEYCHAIN=1 bash ./scripts/test-cross-process-metadata.sh
