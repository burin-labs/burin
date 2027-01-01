.PHONY: setup build run check test lint fmt host-core bindings tui-binary swift-packages swift-build swift-test

# Plain commands for the Rust TUI and headless app, and for the Swift package.
# Pass focused arguments with ARGS, for example:
#
#	make test ARGS='-p burin-tui-util'
#	make swift-test ARGS='--filter AgentPipelineRunnerTests'

TUI := crates/burin-tui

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
	cd $(TUI) && cargo build $(ARGS)

run:
	cd $(TUI) && cargo run -p burin-tui-app $(ARGS)

check:
	cd $(TUI) && cargo check --locked $(ARGS)

test:
	cd $(TUI) && $(CURDIR)/scripts/without-real-keys.sh cargo test --locked $(ARGS)

lint:
	cd $(TUI) && cargo clippy --locked --all-targets $(ARGS) -- -D warnings

fmt:
	cd $(TUI) && cargo fmt --all $(ARGS)

# The Swift package links the Rust host core as a shared library, and its native
# tests drive the `burin` binary. Both build from crates/burin-tui on macOS.
HOST_CORE := $(CURDIR)/.build/host-core/debug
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
	cargo build --locked --target-dir $(HOST_CORE_TARGET) -p burin-host-core-ffi
	mkdir -p $(HOST_CORE)
	bash ./scripts/host-core/publish-library.sh $(HOST_CORE_TARGET)/debug/libburin_host_core_ffi.dylib $(HOST_CORE)/libburin_host_core_ffi.dylib

# Swift calls the host core through code generated from the built library. Run
# this after changing crates/burin-tui/host-core-ffi, and commit the result.
BINDINGS := $(CURDIR)/.build/host-core/bindings

bindings: host-core
	cd $(TUI) && cargo build --locked --target-dir $(HOST_CORE_TARGET) -p burin-host-core-bindgen
	rm -rf $(BINDINGS)
	cd $(TUI) && $(HOST_CORE_TARGET)/debug/burin-host-core-bindgen generate $(HOST_CORE)/libburin_host_core_ffi.dylib \
		--language swift --config $(CURDIR)/scripts/host-core/uniffi.toml --out-dir $(BINDINGS) --no-format
	cp $(BINDINGS)/BurinHostCoreBindings.swift Sources/BurinHostCoreBindings/
	cp $(BINDINGS)/BurinHostCoreFFI.h Sources/BurinHostCoreFFI/
	cp $(BINDINGS)/BurinHostCoreFFI.modulemap Sources/BurinHostCoreFFI/module.modulemap

swift-packages:
	swift package resolve

swift-build: host-core
	swift build $(SWIFT_LINK) $(ARGS)

tui-binary:
	cd $(TUI) && cargo build --locked -p burin-tui-app --bin burin

# Without Rust edits, `make -o host-core -o tui-binary swift-test` reuses the
# library and the binary that an earlier run built. The tests start the real
# `burin`, so they run with an empty home and without the keys of the person
# running them. The build before that keeps the usual home and its caches.
swift-test: host-core tui-binary
	$(if $(findstring --skip-build,$(ARGS)),,swift build --build-tests $(SWIFT_LINK))
	BURIN_SKIP_KEYCHAIN=1 BURIN_TEST_KEYS_ONLY=1 BURIN_CLI_BINARY=$(CURDIR)/$(TUI)/target/debug/burin \
		./scripts/without-real-keys.sh swift test --skip-build $(SWIFT_LINK) $(ARGS)
