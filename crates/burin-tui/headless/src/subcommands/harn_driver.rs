//! Re-export the shared Harn-delegating subprocess runner.
//!
//! The implementation lives in `burin-tui-util` so interactive slash commands
//! and headless subcommands invoke Harn pipelines through one code path.

pub use burin_tui_util::harn_driver::*;
