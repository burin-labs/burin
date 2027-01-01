//! Shared leaf helpers for the Burin Rust TUI (#1421).
//!
//! This crate exists to hold the tiny, widely-copied helpers that used to be
//! pasted into several TUI crates. It depends on no other `burin-tui-*` crate,
//! so it remains a leaf in the workspace dependency graph and never drags a
//! consumer onto the heavy harn build path.
//!
//! Modules:
//! - [`paths`]: home directory + `~/.burin` resolution, and the agent pipeline
//!   path the TS TUI launches.
//! - [`product_info`]: shared product version, git SHA, and build identity.
//! - [`input_history`]: project-local prompt input-history store powering the
//!   composer's Up/Down recall and Ctrl+R reverse search.
//! - [`json`]: safe typed getters over [`serde_json::Value`] used at JSON-RPC
//!   boundaries (default to empty/false instead of panicking).
//! - [`format`]: human-readable byte-size formatting shared by every TUI
//!   surface that displays sizes.
//! - [`channel_catalog`]: local conversation channel receipt folding shared by
//!   interactive overlays and headless commands.
//! - [`completion_control`]: reading Harn-classified assistant-visible deltas from
//!   visible assistant text.
//! - [`config_file`]: locked, typed mutation boundary for shared JSON config.
//! - [`conversation_store`]: thin canonical Harn session metadata adapter
//!   shared by headless surfaces that need to appear in session catalogs.
//! - [`env_profile_commands`]: setup/test/service command inventory rendering
//!   for saved or detected environment profiles.
//! - `environment_profile_artifacts`: one typed projection of artifact policies
//!   shared by worktree sync and prune safety logic.
//! - [`feedback_analysis`]: read-only feedback-analysis target discovery shared
//!   by local command surfaces.
//! - [`gui_handoff`]: typed `burin://handoff` link construction shared by
//!   interactive `/gui open` and the headless `gui open` verification surface.
//! - [`github_pr_context`]: local `gh`-backed PR context materialization for
//!   self-hostable headless agent triggers.
//! - [`git_checkpoint`]: hidden Git snapshot commits for default-on pre-run
//!   checkpoint/revert safety across headless and TUI sessions.
//! - [`harn_skills`]: read-only canonical Harn skill browser helper.
//! - [`model_catalog`]: provider catalog loading, model alias resolution, API
//!   key preflight, and picker rows shared by interactive and headless surfaces.
//! - [`provider_env`]: catalog-filtered provider credential/base-url `.env`
//!   loading and diagnostics helpers.
//! - [`setup_guide`]: first-run provider/model setup guidance projected from
//!   the Harn provider catalog, plus the TUI dismissal bit.
//! - [`session_bundle_redaction`]: classify session documents so redaction
//!   preview is a sanitizer dry-run, not a second policy.
//! - [`session_catalog`]: persisted conversation discovery under
//!   Harn's project-scoped SQLite store for local session pickers and summaries.
//! - [`session_commands`]: saved-session list/inspect payloads shared by
//!   headless and interactive command surfaces.
//! - [`session_load_error`]: product wording for a failed session reload.
//! - [`secret_redaction`]: conservative text redaction for transcript/context
//!   surfaces that may carry provider tokens or credentials.
//! - [`mcp_config`]: Harn MCP catalog wire structs plus `mcp.json` allowlist
//!   read/write helpers for thin clients.
//! - [`harn_driver`]: harn-free subprocess runner for delegated Harn pipelines
//!   shared by interactive and headless commands.
//! - [`harn_json`]: harn-free JSON envelope parsing shared by delegated
//!   pipeline and native command runners.
//! - [`harn_view`]: harn-free public `harn.run_view.v1` projection parsing for
//!   saved-session inspection.
//! - [`harnpack_import`]: shared `.harnpack` preview/trust/run helper used by
//!   interactive `/import-pack` and headless import-pack flows.
//! - [`local_agent_attach`] (feature `local-agent-attach`): shared local
//!   Agents API attach/inspect/task client used by interactive `/attach` and
//!   `burin headless attach`.
//! - [`local_endpoint`]: shared local-runtime endpoint parsing and TCP probing.
//! - [`local_llama_server`]: shared llama.cpp server status, launcher, and
//!   headless preflight helpers.
//! - [`local_ollama`]: shared Ollama CLI status/list/unload command helper.
//! - [`session_config`]: shared TUI/headless session runtime settings
//!   persisted under `~/.burin/config.json`.
//! - [`notification_config`]: machine-global turn-end / needs-input notification
//!   preferences persisted under a top-level `notifications` key in
//!   `~/.burin/config.json`.
//! - [`session_title`]: generates and stores a session's name, once it settles.
//! - [`session_title_config`]: machine-global session-naming preference
//!   persisted under a top-level `sessionTitles` key in `~/.burin/config.json`.
//! - [`signals_config`]: machine-global settings for which ambient signals this
//!   machine's sessions take, under a top-level `signals` key.
//! - [`secret_redaction`]: lightweight credential redaction for persisted local text.
//! - [`skill_catalog`]: shared SKILL.md discovery and frontmatter parsing for
//!   interactive catalog views and Harn host callbacks.
//! - [`skill_activation`]: activation provenance and dogfood reports for `/skills`.
//! - [`workspace_anchor`]: shared workspace-anchor command parsing and ACP response rendering.
//! - [`workflow_supervisor`]: local Harn orchestrator workflow-center runner
//!   shared by `/workflows` and the headless `workflow` subcommand.
//! - [`worktree_lifecycle`]: shared setup/teardown plan helpers for linked
//!   worktrees.
//! - [`worktree_sync_manifest`]: shared project-state sync manifest helpers for
//!   linked worktrees.
//! - [`text`]: small string helpers (e.g. single-line previews) shared by
//!   overlay rendering and headless summaries.
//! - [`test_backend`] (feature `test-backend`): a ratatui [`TestBackend`] helper
//!   for snapshot tests.
//!
//! [`TestBackend`]: ratatui::backend::TestBackend

// Internal modules use the generated formatter through its lexical macro scope.
#[macro_use]
pub mod localization;

pub mod agent_config;
pub use burin_host_core::metadata_line;
pub mod burin_dir;
pub mod channel_catalog;
pub mod completion_control;
pub mod config_file;
pub mod config_schema;
pub mod connected_services;
pub mod connectors;
pub mod conversation_store;
pub mod env_profile_commands;
mod environment_profile_artifacts;
pub mod feature_flags;
pub mod feedback_analysis;
pub mod format;
pub mod git_checkpoint;
pub mod github_cli_login;
mod github_context;
pub mod github_issue_context;
pub mod github_pr_context;
pub mod gui_handoff;
pub mod harn_driver;
pub mod harn_json;
pub mod harn_skills;
pub mod harn_view;
pub mod harnpack_import;
pub mod history_retention;
pub mod input_history;
pub mod json;
pub mod lane_config;
pub mod legacy_env;
pub mod lifecycle_hooks;
#[cfg(feature = "local-agent-attach")]
pub mod local_agent_attach;
pub mod local_diff_context;
pub mod local_endpoint;
pub mod local_llama_server;
pub mod local_ollama;
pub mod mcp_config;
pub mod model_catalog;
pub mod model_selection_config;
pub mod mutation_receipt;
pub mod notification_config;
#[cfg(feature = "notifications")]
pub mod notification_delivery;
pub mod open_chats;
pub mod path_segment;
pub mod paths;
pub mod permissions_config;
pub mod plan_review;
pub mod privacy_profile;
pub mod private_state;
pub mod process_identity;
pub mod product_info;
pub mod protected_paths;
pub mod provider_env;
pub mod repo_command;
pub mod review_artifact_path;
pub mod review_diff_projection;
pub mod review_diff_render;
pub mod review_repo_context;
pub mod runtime_package;
pub mod sandbox_roots;
mod saved_text;
pub mod secret_redaction;
pub mod session_bundle_redaction;
pub mod session_catalog;
pub mod session_commands;
pub mod session_config;
pub mod session_identity;
pub mod session_load_error;
pub mod session_title;
pub mod session_title_config;
pub mod setup_guide;
pub mod signals_config;
pub mod skill_activation;
mod skill_activation_dogfood;
pub mod skill_catalog;
pub mod skill_state;
pub mod started_programs;
#[cfg(feature = "support-report")]
pub mod support_report;
#[rustfmt::skip]
pub mod support_report_contract_generated;
pub mod project_git;
pub mod sha256;
pub mod test_only_override;
pub mod test_skip;
pub mod text;
pub mod theme_packs_generated;
pub mod timestamp;
pub mod tui_preference;
pub mod usage_store;
pub mod user_settings;
pub mod workflow_supervisor;
pub mod workspace_anchor;
pub mod workspace_authority;
pub mod workspace_mode;
pub mod workspace_trust;
pub mod worktree_lifecycle;
pub mod worktree_prune;
pub mod worktree_sync_manifest;

/// Shared environment guard for tests across the workspace. Behind a feature so
/// a production build of a consumer never carries it; `cfg(test)` keeps it
/// available to this crate's own tests without enabling the feature.
#[cfg(any(test, feature = "test-support"))]
pub mod test_env;

/// Test-owned scratch directories removed on drop, behind the same feature as
/// [`test_env`]: a helper that kept its temp directory leaked one per test
/// into every CI runner's TMPDIR.
#[cfg(any(test, feature = "test-support"))]
pub mod test_dir;

/// Shared publisher for the `#!/bin/sh` stubs tests spawn. Behind the same
/// feature as [`test_env`], and for the same reason: the invariant it holds —
/// that no test process ever opens the exec target for writing — is a property
/// of the whole test binary, so a per-crate copy cannot hold it.
#[cfg(any(test, feature = "test-support"))]
pub mod test_exec;

/// Shared ordering proof for bounded-wait tests, behind the same feature as
/// [`test_env`]. The invariant it holds — that no test decides on wall-clock
/// margin, because a busy machine and a real regression look identical through
/// one — spans every crate that bounds a wait, so it has one owner here rather
/// than a copy per crate.
#[cfg(any(test, feature = "test-support"))]
pub mod test_gate;

#[cfg(feature = "test-backend")]
pub mod test_backend;
