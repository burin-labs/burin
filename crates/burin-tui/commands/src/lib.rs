//! Slash-command framework for the Burin Rust/ratatui TUI.
//!
//! Three pieces:
//!
//! - [`parse`] — turn a raw input line into a [`parse::ParsedCommand`]
//!   (`/name arg1 "quoted arg"`).
//! - [`registry`] — the static table of backed Rust TUI commands
//!   ([`SlashCommand`]), with status metadata and alias resolution.
//! - [`dispatch`] — route a parsed command to the right
//!   [`CommandContext`] method.
//!
//! The crate is engine-free by design: it depends only on
//! `burin-tui-protocol` (for the ACP `method::*` constants) and `serde_json`.
//! The app implements [`CommandContext`] against its real stores/bridge; the
//! handlers never touch harn directly. See the crate README for the
//! fully-wired vs context-delegated split.

pub mod context;
pub mod custom;
pub mod dispatch;
pub mod extensions;
mod frontmatter;
mod opencode_config;
pub mod parse;
pub mod registry;

pub use context::{CommandContext, CommandResult, Overlay};
pub use custom::{
    command_metadata_labels, load_custom_commands, render_custom_command, CustomCommandLoad,
    CustomCommandScope, CustomCommandSource, CustomSlashCommand,
};
pub use dispatch::dispatch;
pub use parse::{parse, ParsedCommand};
pub use registry::{
    is_known_slash_input, lookup, resolve, visible_commands, SlashCommand, COMMANDS,
};
