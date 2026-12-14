//! The static registry of Rust TUI slash commands.
//!
//! Each [`SlashCommand`] has a canonical `name`, zero or more `aliases`, and a
//! one-line `summary`. Aliases resolve to the canonical command via [`resolve`];
//! the dispatcher only ever switches on the canonical name. Commands that need
//! Harn/runtime contracts the Rust TUI does not have yet are intentionally
//! omitted rather than registered as inert placeholders.
//!
//! The command table itself is generated from the cross-surface catalog at
//! `spec/slash-command-catalog.json` (see `catalog.generated.rs`); this module
//! owns the types and the lookup/help behavior built on top of it.

#[path = "catalog.generated.rs"]
mod catalog_generated;

use burin_feature_flags::FeatureFlags;
use burin_tui_util::localization::translate;

/// The full command table, generated from `spec/slash-command-catalog.json`.
/// Catalog order keeps related product surfaces near each other for
/// predictable picker/help rendering.
pub const COMMANDS: &[SlashCommand] = catalog_generated::COMMANDS;

/// The product's current command list, resolved through the existing flag cache.
#[must_use]
pub fn visible_commands() -> Vec<&'static SlashCommand> {
    visible_commands_with(&FeatureFlags::new())
}

#[must_use]
pub fn visible_commands_with(flags: &FeatureFlags) -> Vec<&'static SlashCommand> {
    COMMANDS
        .iter()
        .filter(|command| flags.is_command_visible(command.name))
        .collect()
}

/// A single slash command's identity and surface metadata. This is metadata
/// only — the behavior lives in the dispatcher, keyed on the canonical
/// [`SlashCommand::name`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SlashCommand {
    /// Canonical command word, including the leading slash, e.g. `/model`.
    pub name: &'static str,
    /// Alternate spellings that resolve to `name`. Each includes the leading
    /// slash, e.g. `["/g"]` for `/good`.
    pub aliases: &'static [&'static str],
    /// One-line description shown in `/help`.
    pub summary: &'static str,
    /// Coarse help/completion grouping.
    pub category: CommandCategory,
    /// Usage hint shown in `/help`; the bare name when there is nothing more
    /// to say.
    pub usage: &'static str,
    /// How honest the Rust TUI can be about this command today.
    pub status: CommandStatus,
    /// The narrower-than-name gap, for `status == Partial` commands.
    pub status_note: Option<&'static str>,
    /// Declared turn-boundary behavior, generated from the cross-surface
    /// command catalog. The dispatcher, not individual handlers, owns it.
    pub dispatch_class: CommandDispatchClass,
}

/// When a slash command is safe to run relative to an in-flight agent turn.
///
/// This is product policy, not a transport detail: the command catalog emits
/// it for every surface so the picker can set an honest expectation before the
/// user submits a command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandDispatchClass {
    /// Read a current fact or open a read-only surface without touching the turn.
    InstantRead,
    /// Change a client/runtime preference without changing the active turn.
    InstantConfig,
    /// Change transcript/session state only at a turn boundary.
    ConversationMutating,
    /// Cancel, clear, close, or switch a session immediately through lifecycle
    /// handling.
    SessionLifecycle,
}

impl CommandDispatchClass {
    #[must_use]
    pub fn picker_hint(self) -> &'static str {
        match self {
            Self::InstantRead => burin_tui_util::localization::translate("runs now"),
            Self::InstantConfig => burin_tui_util::localization::translate("applies now"),
            Self::ConversationMutating => {
                burin_tui_util::localization::translate("runs after this turn")
            }
            Self::SessionLifecycle => {
                burin_tui_util::localization::translate("runs now; session action")
            }
        }
    }

    #[must_use]
    pub fn defers_while_turn_in_flight(self) -> bool {
        matches!(self, Self::ConversationMutating)
    }
}

/// Coarse user-facing grouping for help/completion. Keep this deliberately
/// small; per-command behavior still belongs in the dispatcher/app.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandCategory {
    Core,
    Session,
    Workspace,
    Runtime,
    Knowledge,
    Account,
    Integrations,
    Feedback,
    Diagnostics,
    Experimental,
}

impl CommandCategory {
    const ALL: &'static [CommandCategory] = &[
        CommandCategory::Core,
        CommandCategory::Session,
        CommandCategory::Workspace,
        CommandCategory::Runtime,
        CommandCategory::Knowledge,
        CommandCategory::Account,
        CommandCategory::Integrations,
        CommandCategory::Feedback,
        CommandCategory::Diagnostics,
        CommandCategory::Experimental,
    ];

    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            CommandCategory::Core => "Core",
            CommandCategory::Session => "Session",
            CommandCategory::Workspace => "Workspace",
            CommandCategory::Runtime => "Runtime",
            CommandCategory::Knowledge => "Knowledge",
            CommandCategory::Account => "Account",
            CommandCategory::Integrations => "Integrations",
            CommandCategory::Feedback => "Feedback",
            CommandCategory::Diagnostics => "Diagnostics",
            CommandCategory::Experimental => "Experimental",
        }
    }
}

/// How much of a broad product area the Rust TUI exposes today.
///
/// This is an INTERNAL classification: its variant names must never reach
/// users. Help and picker rendering expose scope to users only through
/// [`SlashCommand::status_note`] (shown as a `scope:` suffix), never the
/// `Supported`/`Partial` words. Keep internal status vocabulary out of
/// user-facing `summary`, `usage`, and `status_note` copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandStatus {
    Supported,
    Partial,
}

impl SlashCommand {
    #[must_use]
    pub fn status(self) -> CommandStatus {
        self.status
    }

    #[must_use]
    pub fn category(self) -> CommandCategory {
        self.category
    }

    #[must_use]
    pub fn usage(self) -> String {
        self.usage.to_owned()
    }

    #[must_use]
    pub fn status_note(self) -> Option<&'static str> {
        self.status_note.map(translate)
    }

    #[must_use]
    pub fn dispatch_class(self) -> CommandDispatchClass {
        self.dispatch_class
    }

    #[must_use]
    pub fn picker_label(self) -> String {
        self.name.to_string()
    }

    #[must_use]
    pub fn picker_detail(self) -> String {
        let mut parts = vec![translate(self.summary).to_string()];
        if self.usage() != self.name {
            parts.push(burin_tui_util::localized_format!("usage: {}", self.usage()));
        }
        if !self.aliases.is_empty() {
            parts.push(burin_tui_util::localized_format!(
                "aliases: {}",
                self.aliases.join(", ")
            ));
        }
        if let Some(note) = self.status_note() {
            parts.push(burin_tui_util::localized_format!(
                "scope: {note}",
                note = note
            ));
        }
        parts.push(burin_tui_util::localized_format!(
            "timing: {}",
            self.dispatch_class().picker_hint()
        ));
        burin_host_core::metadata_line::join_metadata(&parts)
    }
}

/// Look up a command (canonical or alias) by its exact name, including the
/// leading slash. Returns the canonical [`SlashCommand`] entry.
#[must_use]
pub fn lookup(name: &str) -> Option<&'static SlashCommand> {
    lookup_with(name, &FeatureFlags::new())
}

#[must_use]
pub fn lookup_with(name: &str, flags: &FeatureFlags) -> Option<&'static SlashCommand> {
    COMMANDS
        .iter()
        .find(|command| command.name == name || command.aliases.contains(&name))
        .filter(|command| flags.is_command_visible(command.name))
}

/// Resolve a command word (canonical or alias) to its canonical name. Returns
/// `None` when the word is not a known command.
#[must_use]
pub fn resolve(name: &str) -> Option<&'static str> {
    lookup(name).map(|command| command.name)
}

/// Whether the leading slash token the user has typed names a known command —
/// either exactly, or as a prefix they are still completing. This is the single
/// source of truth for "is this a real command?", so the composer's input
/// highlight can reflect the match state instead of painting every `/token`
/// with the valid-command color (bc#4838).
///
/// `token` is the leading slash token as typed, *including* the leading `/`.
/// Matching is ASCII-case-insensitive and prefix-based against every built-in
/// command name, its aliases, and every loaded custom command: a bare `/`
/// (every command begins with it) and any in-progress prefix like `/comp` count
/// as known, while `/nope` does not.
#[must_use]
pub fn is_known_slash_input(token: &str, custom: &[crate::custom::CustomSlashCommand]) -> bool {
    if !token.starts_with('/') {
        return false;
    }
    let needle = token.to_ascii_lowercase();
    let is_prefix = |candidate: &str| candidate.to_ascii_lowercase().starts_with(&needle);
    let known_builtin = visible_commands().iter().any(|command| {
        is_prefix(command.name) || command.aliases.iter().any(|alias| is_prefix(alias))
    });
    known_builtin || custom.iter().any(|command| is_prefix(&command.name))
}

/// Render status-aware slash help from the same registry the picker and
/// dispatcher use.
#[must_use]
pub fn format_help() -> String {
    format_help_for("")
}

/// Render slash help, optionally focused by command, alias, category, or search
/// text.
#[must_use]
pub fn format_help_for(query: &str) -> String {
    let query = query.trim();
    if query.is_empty() {
        return format_all_help();
    }

    if let Some(command) = lookup_command_query(query) {
        return format_command_help(*command);
    }
    if let Some(category) = lookup_category_query(query) {
        return format_category_help(category);
    }

    let matches: Vec<_> = visible_commands()
        .into_iter()
        .copied()
        .filter(|command| command_matches_query(*command, query))
        .collect();
    if matches.is_empty() {
        return burin_tui_util::localized_format!("No built-in slash commands match \"{query}\".\nType / to search inline, or use /help for the full list.", query = query);
    }

    format_command_list(
        burin_tui_util::localized_format!(
            "Slash commands matching \"{query}\" ({}):",
            matches.len(),
            query = query
        ),
        &matches,
    )
}

fn format_all_help() -> String {
    let mut lines = Vec::new();
    lines.push(burin_tui_util::localized_format!(
        "Slash commands: {} commands. Type / to filter by name, category, summary, or alias.",
        visible_commands().len()
    ));
    lines.push(
        burin_tui_util::localization::translate("Use /help <command|category|search> for focused help, /settings for configuration, or /doctor for diagnostics.")
            .to_string(),
    );
    for category in CommandCategory::ALL {
        let commands: Vec<_> = visible_commands()
            .into_iter()
            .copied()
            .filter(|command| command.category() == *category)
            .collect();
        if commands.is_empty() {
            continue;
        }
        lines.push(String::new());
        lines.push(format!("{}:", translate(category.label())));
        for command in commands {
            append_command_row(&mut lines, command);
        }
    }
    lines.join("\n")
}

fn format_category_help(category: CommandCategory) -> String {
    let commands: Vec<_> = visible_commands()
        .into_iter()
        .copied()
        .filter(|command| command.category() == category)
        .collect();
    format_command_list(
        burin_tui_util::localized_format!(
            "{} commands ({}):",
            translate(category.label()),
            commands.len()
        ),
        &commands,
    )
}

fn format_command_list(heading: String, commands: &[SlashCommand]) -> String {
    let mut lines = vec![heading];
    for command in commands {
        append_command_row(&mut lines, *command);
    }
    lines.push(String::new());
    lines.push(
        burin_tui_util::localization::translate(
            "Use /help <command> for usage, aliases, and scope.",
        )
        .to_string(),
    );
    lines.join("\n")
}

fn format_command_help(command: SlashCommand) -> String {
    let mut lines = vec![
        command.name.to_string(),
        translate(command.summary).to_string(),
    ];
    lines.push(burin_tui_util::localized_format!(
        "Usage: {}",
        command.usage()
    ));
    if !command.aliases.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Aliases: {}",
            command.aliases.join(", ")
        ));
    }
    if let Some(note) = command.status_note() {
        lines.push(burin_tui_util::localized_format!(
            "Scope: {note}",
            note = note
        ));
    }
    lines.join("\n")
}

fn append_command_row(lines: &mut Vec<String>, command: SlashCommand) {
    lines.push(format!(
        "  {:<28} {}",
        command.usage(),
        translate(command.summary)
    ));
    if let Some(note) = command.status_note() {
        lines.push(burin_tui_util::localized_format!(
            "    scope: {note}",
            note = note
        ));
    }
}

fn lookup_command_query(query: &str) -> Option<&'static SlashCommand> {
    if query.starts_with('/') {
        lookup(query)
    } else {
        let prefixed = format!("/{query}");
        lookup(&prefixed)
    }
}

fn lookup_category_query(query: &str) -> Option<CommandCategory> {
    let normalized = normalize_query_token(query);
    CommandCategory::ALL
        .iter()
        .copied()
        .find(|category| category_matches_normalized_query(*category, &normalized))
}

fn category_matches_normalized_query(category: CommandCategory, normalized: &str) -> bool {
    let label = normalize_query_token(category.label());
    label == normalized
        || label.strip_suffix('s') == Some(normalized)
        || normalized.strip_suffix('s') == Some(label.as_str())
}

fn command_matches_query(command: SlashCommand, query: &str) -> bool {
    let terms = query_terms(query);
    if terms.is_empty() {
        return true;
    }
    let mut haystack = format!(
        "{} {} {} {} {}",
        command.name,
        command.name.trim_start_matches('/'),
        command.summary,
        command.category().label(),
        command.usage()
    )
    .to_ascii_lowercase();
    for alias in command.aliases {
        haystack.push(' ');
        haystack.push_str(&alias.to_ascii_lowercase());
        haystack.push(' ');
        haystack.push_str(alias.trim_start_matches('/'));
    }
    if let Some(note) = command.status_note() {
        haystack.push(' ');
        haystack.push_str(&note.to_ascii_lowercase());
    }
    terms.iter().all(|term| haystack.contains(term))
}

fn query_terms(query: &str) -> Vec<String> {
    query
        .split_whitespace()
        .map(|term| term.trim_start_matches('/').to_ascii_lowercase())
        .filter(|term| !term.is_empty())
        .collect()
}

fn normalize_query_token(query: &str) -> String {
    query
        .trim()
        .trim_start_matches('/')
        .chars()
        .filter(|ch| ch.is_ascii_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scoped_commands_have_nonempty_status_notes() {
        assert!(!COMMANDS.is_empty(), "command catalog must be populated");
        for command in COMMANDS
            .iter()
            .filter(|command| command.status() == CommandStatus::Partial)
        {
            assert!(
                command
                    .status_note()
                    .is_some_and(|note| !note.trim().is_empty()),
                "{} is scoped but has no status note",
                command.name
            );
        }
    }

    #[test]
    fn persona_usage_projects_harn_lifecycle_commands_without_retired_run() {
        let persona = lookup("/persona").expect("persona command is registered");
        assert_eq!(persona.status(), CommandStatus::Partial);
        for command in ["disable", "tick", "trigger", "spend"] {
            assert!(
                persona
                    .usage()
                    .split('|')
                    .any(|candidate| candidate == command),
                "persona usage must advertise Harn's {command} subcommand: {}",
                persona.usage()
            );
        }
        assert!(
            !persona
                .usage()
                .split('|')
                .any(|candidate| candidate == "run"),
            "persona usage must not advertise the retired run subcommand: {}",
            persona.usage()
        );
    }

    #[test]
    fn removed_runtime_contract_commands_are_unknown() {
        for name in ["/detach", "/prompt-interpreter", "/redo", "/undo"] {
            assert!(lookup(name).is_none(), "{name} should not be registered");
        }
    }

    #[test]
    fn help_focus_routes_command_alias_category_and_search_queries() {
        // `format_help_for` renders prose, so assert the typed routing
        // primitives that decide *which* commands it focuses on rather than the
        // help wording. Exact-command and slashless queries resolve to the same
        // canonical entry; aliases resolve to their canonical; category queries
        // resolve to a category (trailing plural tolerated); search matches on
        // command metadata; an unknown query resolves to neither, which is what
        // drives the "no match" fallback.
        assert_eq!(
            lookup_command_query("/model").map(|c| c.name),
            Some("/model")
        );
        assert_eq!(
            lookup_command_query("model").map(|c| c.name),
            Some("/model")
        );
        assert_eq!(
            lookup_category_query("runtime"),
            Some(CommandCategory::Runtime)
        );
        assert_eq!(
            lookup_category_query("knowledge"),
            Some(CommandCategory::Knowledge)
        );

        let settings = *lookup("/settings").expect("/settings command");
        assert!(command_matches_query(settings, "settings"));
        assert!(!command_matches_query(
            settings,
            "definitely-missing-command"
        ));

        assert!(lookup_command_query("definitely-missing-command").is_none());
        assert!(lookup_category_query("definitely-missing-command").is_none());
    }

    /// The palette scores candidates against `picker_detail`, which embeds
    /// `usage`. A subcommand missing from the usage string is therefore not
    /// merely undocumented — it is unreachable by search. `/mcp` shipped with
    /// `add`, `add-stdio`, and `presets` dispatched but unlisted, so all three
    /// were invisible in the palette.
    #[test]
    fn mcp_usage_lists_every_dispatched_subcommand() {
        // Canonical (non-alias) subcommand names accepted by `mcp_action` in
        // `burin-tui-app`. Update both together when adding a subcommand.
        const DISPATCHED: &[&str] = &[
            "list",
            "status",
            "presets",
            "add",
            "add-http",
            "add-stdio",
            "remove",
            "enable",
            "disable",
            "auth",
            "callback",
        ];
        let usage = lookup("/mcp").expect("mcp command").usage();
        for subcommand in DISPATCHED {
            assert!(
                usage.contains(subcommand),
                "/mcp dispatches `{subcommand}` but its usage string does not \
                 list it, so the palette cannot match it: {usage}"
            );
        }
    }

    #[test]
    fn picker_detail_surfaces_scope_from_status_note() {
        // A scoped command's user-facing detail is derived from its
        // `status_note` (rendered as a trailing `scope:` suffix); the internal
        // `CommandStatus` variant is never surfaced. Assert the derivation from
        // the source field rather than pinning rendered wording.
        let command = *lookup("/workflow").expect("workflow command");
        assert_eq!(command.picker_label(), command.name);
        assert_eq!(command.category(), CommandCategory::Runtime);
        let note = command
            .status_note()
            .expect("a scoped command carries a status note");
        assert!(
            command.picker_detail().contains(&format!("scope: {note}")),
            "{}",
            command.picker_detail()
        );
        assert!(
            command
                .picker_detail()
                .ends_with("timing: runs after this turn"),
            "{}",
            command.picker_detail()
        );
    }

    #[test]
    fn every_command_declares_a_dispatch_class_and_picker_timing() {
        for command in COMMANDS {
            assert!(
                command.picker_detail().contains("timing: "),
                "{} has no timing hint",
                command.name
            );
        }
        assert_eq!(
            lookup("/model").map(|command| command.dispatch_class()),
            Some(CommandDispatchClass::ConversationMutating)
        );
        assert_eq!(
            lookup("/help").map(|command| command.dispatch_class()),
            Some(CommandDispatchClass::InstantRead)
        );
        assert_eq!(
            lookup("/quit").map(|command| command.dispatch_class()),
            Some(CommandDispatchClass::SessionLifecycle)
        );
        assert_eq!(
            lookup("/fork").map(|command| command.dispatch_class()),
            Some(CommandDispatchClass::SessionLifecycle)
        );
    }

    #[test]
    fn every_name_has_leading_slash() {
        for command in COMMANDS {
            assert!(
                command.name.starts_with('/'),
                "{} lacks slash",
                command.name
            );
            assert!(
                !command.summary.is_empty(),
                "{} has empty summary",
                command.name
            );
            for alias in command.aliases {
                assert!(alias.starts_with('/'), "alias {alias} lacks slash");
            }
        }
    }

    #[test]
    fn aliases_resolve_to_canonical() {
        assert_eq!(resolve("/g"), Some("/good"));
        assert_eq!(resolve("/b"), Some("/bad"));
        assert_eq!(resolve("/llama"), Some("/llama-server"));
        assert_eq!(resolve("/exit"), Some("/quit"));
        assert_eq!(resolve("/chats"), Some("/sessions"));
        assert_eq!(resolve("/history"), Some("/sessions"));
        assert_eq!(resolve("/v"), Some("/verbose"));
        assert_eq!(resolve("/x"), Some("/expand"));
        assert_eq!(resolve("/disk-doctor"), Some("/worktree-prune"));
    }

    #[test]
    fn unknown_command_does_not_resolve() {
        assert_eq!(resolve("/nope"), None);
        assert!(lookup("/nope").is_none());
    }

    #[test]
    fn known_slash_input_tracks_prefix_and_alias_matches() {
        // A bare slash is the prefix of every command, so it is "known".
        assert!(is_known_slash_input("/", &[]));
        // An in-progress prefix of a real command stays known while typing.
        assert!(is_known_slash_input("/comp", &[]));
        assert!(is_known_slash_input("/compact", &[]));
        // Aliases count, case-insensitively.
        assert!(is_known_slash_input("/g", &[]));
        assert!(is_known_slash_input("/COMP", &[]));
        // A token matching no command is not known (the bc#4838 case).
        assert!(!is_known_slash_input("/nope", &[]));
        assert!(!is_known_slash_input("/compactx", &[]));
        // Without a leading slash it is never a slash command.
        assert!(!is_known_slash_input("comp", &[]));
    }

    #[test]
    fn known_slash_input_matches_custom_commands() {
        let custom = vec![crate::custom::CustomSlashCommand {
            name: "/fix-lint".to_string(),
            summary: String::new(),
            argument_hint: None,
            template: String::new(),
            scope: crate::custom::CustomCommandScope::Project,
            path: String::new(),
            source: crate::custom::CustomCommandSource::MarkdownFile,
            allowed_tools: Vec::new(),
            model: None,
            agent: None,
            subtask: None,
            disable_model_invocation: false,
        }];
        assert!(is_known_slash_input("/fix", &custom));
        assert!(is_known_slash_input("/fix-lint", &custom));
        assert!(!is_known_slash_input("/fix", &[]));
        assert!(!is_known_slash_input("/nope", &custom));
    }
}
