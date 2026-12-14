//! Compatibility module for the headless local llama.cpp preflight.
//!
//! The implementation lives in `burin-tui-util` so interactive slash commands
//! and headless agent runs share the same endpoint, launcher, and guidance.

pub use burin_tui_util::local_llama_server::*;
