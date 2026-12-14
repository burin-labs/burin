//! `burin-tui-app` library surface (`#1368`).
//!
//! The runnable `burin-tui` binary (`main.rs`) is a thin shell over this
//! library: terminal lifecycle + the crossterm input thread + engine startup.
//! The testable core — the [`core::App`] state aggregate, the
//! `RenderEvent → state` mapper, the key → [`core::Action`] resolver, and the
//! channel-driven [`core::run_core`] loop — plus the [`view`] layout draw live
//! here so a headless integration test can drive the exact same loop against a
//! real in-process engine session and a `TestBackend` (see `tests/`).

#[cfg(test)]
burin_tui_engine::process_guardian_test_fixture!();

pub mod build_info;
pub mod commands;
pub mod config_watch;
pub mod context_headroom;
pub mod core;
pub mod first_run;
pub mod first_use_warm;
mod http_endpoint;
pub mod mcp_presets;
pub mod notify;
mod portal;
mod process_supervisor;
pub mod runtime_stderr;
pub mod view;
