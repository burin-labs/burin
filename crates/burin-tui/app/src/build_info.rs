//! Compatibility re-export for app code; the source of truth lives in
//! `burin_tui_util::product_info` so interactive and headless Rust surfaces
//! cannot drift.

pub use burin_tui_util::product_info::{build_identity, git_sha, is_dirty, version};
