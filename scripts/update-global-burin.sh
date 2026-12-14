#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: burin update"
    echo "       pnpm run update:burin"
    echo
    echo "Fast-forward main, rebuild the Rust burin binary,"
    echo "and install a repo-local wrapper into ~/.local/bin."
    echo
    echo "Overrides:"
    echo "  BURIN_INSTALL_BIN_DIR   wrapper destination"
    echo "  BURIN_INSTALL_ARTIFACT_DIR   durable executable destination"
    echo "  CARGO_TARGET_DIR        cargo target dir (defaults to target/local-install)"
    exit 0
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [[ "$(git branch --show-current)" != "main" ]]; then
        echo "error: update-global-burin must run from the main branch" >&2
        exit 1
    fi
    if [[ -n "$(git status --porcelain)" ]]; then
        echo "error: working tree has uncommitted changes; commit or stash before updating" >&2
        exit 1
    fi
    git pull --ff-only origin main
fi

# Reuse the canonical repo-local installer so `burin` (interactive TUI and the
# `burin headless` subcommand) receives the wrapper diagnostics and resource
# environment.
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target/local-install}"
exec "$ROOT/scripts/install-tui.sh"
