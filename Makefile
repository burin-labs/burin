.PHONY: setup build run check test lint fmt host-core tui-binary swift-build swift-test

# Plain commands for the Rust TUI and headless app, and for the Swift package.
# Pass focused arguments with ARGS, for example:
#
#	make test ARGS='-p burin-tui-util'
#	make swift-test ARGS='--filter AgentPipelineRunnerTests'

TUI := crates/burin-tui

# Install the pinned Harn runtime and the Node workspace.
setup:
	./scripts/fetch-harn.sh
	pnpm install --frozen-lockfile

build:
	cd $(TUI) && cargo build $(ARGS)

run:
	cd $(TUI) && cargo run -p burin-tui-app $(ARGS)

check:
	cd $(TUI) && cargo check --locked $(ARGS)

test:
	cd $(TUI) && cargo test --locked $(ARGS)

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

swift-build: host-core
	swift build $(SWIFT_LINK) $(ARGS)

tui-binary:
	cd $(TUI) && cargo build --locked -p burin-tui-app --bin burin

# Without Rust edits, `make -o host-core -o tui-binary swift-test` reuses the
# library and the binary that an earlier run built.
swift-test: host-core tui-binary
	BURIN_CLI_BINARY=$(CURDIR)/$(TUI)/target/debug/burin swift test $(SWIFT_LINK) $(ARGS)
