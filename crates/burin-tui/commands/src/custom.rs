//! Project/user custom slash commands from portable command definitions.
//!
//! Mirrors common coding-agent command conventions: each markdown file under a
//! discovered commands root is one command, and OpenCode's `command` config map
//! contributes the same normalized command object. The filename stem or config
//! key is the command word, the body/template is the prompt template, and common
//! command metadata (`description`, `argument-hint`, `allowed-tools`, `agent`,
//! `subtask`, `model`, and `disable-model-invocation`) is preserved.
//!
//! Discovered roots (format-agnostic — every root yields the same
//! [`CustomSlashCommand`], no per-tool branch):
//!   - `<projectRoot>/.burin/commands/*.md` and `~/.burin/commands/*.md`
//!   - `<projectRoot>/.opencode/commands/*.md` and
//!     `~/.config/opencode/commands/*.md`
//!   - `<projectRoot>/opencode.json{,c}` and
//!     `~/.config/opencode/opencode.json{,c}` (`command` entries)
//!   - `<projectRoot>/.claude/commands/*.md` and `~/.claude/commands/*.md`
//!     (the Claude Code convention, ingested unchanged).
//!
//! Like [`crate::extensions`], loading + parsing is self-contained and
//! unit-tested here; the TUI app crate owns wiring (completion items, `/help`
//! listing, and dispatch as a `session/prompt` turn).
//!
//! Precedence: built-in registry commands (including aliases) always win —
//! colliding files are skipped with a notice the app surfaces at startup.
//! Project commands shadow user commands of the same name.

use std::path::Path;

use crate::frontmatter::parse_frontmatter;
use crate::registry;

/// Where a custom command was discovered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CustomCommandScope {
    /// Project-local command source.
    Project,
    /// User-global command source.
    User,
}

impl CustomCommandScope {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            CustomCommandScope::Project => burin_tui_util::localization::translate("project"),
            CustomCommandScope::User => burin_tui_util::localization::translate("user"),
        }
    }
}

/// Which portable command format produced a custom command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CustomCommandSource {
    /// Markdown prompt file with optional YAML frontmatter.
    MarkdownFile,
    /// OpenCode `command` entry in `opencode.json` / `opencode.jsonc`.
    OpenCodeConfig,
}

impl CustomCommandSource {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            CustomCommandSource::MarkdownFile => {
                burin_tui_util::localization::translate("markdown")
            }
            CustomCommandSource::OpenCodeConfig => {
                burin_tui_util::localization::translate("opencode config")
            }
        }
    }
}

/// A slash command loaded from a portable prompt file or config entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CustomSlashCommand {
    /// Canonical command word including the leading slash, e.g. `/fix-lint`.
    pub name: String,
    /// One-line description for `/help` and the slash picker: the frontmatter
    /// `description` when present, else the first non-empty body line.
    pub summary: String,
    /// Optional argument hint shown in help/completion, e.g. `[file] [mode]`.
    pub argument_hint: Option<String>,
    /// The prompt template (file body without frontmatter). See
    /// [`render_custom_command`].
    pub template: String,
    /// Project or user scope (project shadows user).
    pub scope: CustomCommandScope,
    /// Source path, optionally with a config-entry fragment.
    pub path: String,
    /// Portable source format that produced this command.
    pub source: CustomCommandSource,
    /// Advisory tools declared by command frontmatter. This is displayed today
    /// and retained for future command-scoped tool gating.
    pub allowed_tools: Vec<String>,
    /// Advisory model override from command frontmatter.
    pub model: Option<String>,
    /// Advisory agent override from command frontmatter.
    pub agent: Option<String>,
    /// Whether upstream metadata says this command should run as a subtask.
    pub subtask: Option<bool>,
    /// Whether upstream metadata marks this command as manual-only for model
    /// invocation surfaces.
    pub disable_model_invocation: bool,
}

/// The result of a discovery pass: usable commands plus user-facing notices
/// for files that were skipped (built-in collisions).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CustomCommandLoad {
    pub commands: Vec<CustomSlashCommand>,
    pub notices: Vec<String>,
}

const PROJECT_COMMAND_ROOTS: &[&str] =
    &[".burin/commands", ".opencode/commands", ".claude/commands"];
const USER_COMMAND_ROOTS: &[&str] = &[
    ".burin/commands",
    ".config/opencode/commands",
    ".claude/commands",
];
const PROJECT_OPENCODE_CONFIGS: &[&str] = &["opencode.json", "opencode.jsonc"];
const USER_OPENCODE_CONFIGS: &[&str] = &[
    ".config/opencode/opencode.json",
    ".config/opencode/opencode.jsonc",
];

/// Load custom slash commands from supported markdown roots and OpenCode
/// config files. Missing directories, unreadable files, empty templates, and
/// malformed config entries are skipped silently; built-in collisions are
/// skipped with a notice; project commands shadow user commands, and within a
/// scope the first-scanned source wins a same-name collision. Native Burin
/// roots are scanned before imported OpenCode/Claude roots. All sources
/// normalize to the same [`CustomSlashCommand`] — there is no per-tool branch.
#[must_use]
pub fn load_custom_commands(project_root: &Path, home: Option<&Path>) -> CustomCommandLoad {
    let mut load = CustomCommandLoad::default();
    // Project scope first so it shadows user scope.
    load_markdown_command_roots(
        project_root,
        PROJECT_COMMAND_ROOTS,
        CustomCommandScope::Project,
        &mut load,
    );
    load_opencode_config_files(
        project_root,
        PROJECT_OPENCODE_CONFIGS,
        CustomCommandScope::Project,
        &mut load,
    );
    if let Some(home) = home {
        load_markdown_command_roots(
            home,
            USER_COMMAND_ROOTS,
            CustomCommandScope::User,
            &mut load,
        );
        load_opencode_config_files(
            home,
            USER_OPENCODE_CONFIGS,
            CustomCommandScope::User,
            &mut load,
        );
    }
    load
}

fn load_markdown_command_roots(
    base: &Path,
    roots: &[&str],
    scope: CustomCommandScope,
    load: &mut CustomCommandLoad,
) {
    for root in roots {
        load_markdown_scope(&join_relative(base, root), scope, load);
    }
}

fn load_opencode_config_files(
    base: &Path,
    relatives: &[&str],
    scope: CustomCommandScope,
    load: &mut CustomCommandLoad,
) {
    for relative in relatives {
        for command in
            crate::opencode_config::commands_from_config(&join_relative(base, relative), scope)
        {
            push_custom_command(load, command);
        }
    }
}

fn join_relative(root: &Path, relative: &str) -> std::path::PathBuf {
    relative
        .split('/')
        .fold(root.to_path_buf(), |path, part| path.join(part))
}

fn load_markdown_scope(dir: &Path, scope: CustomCommandScope, load: &mut CustomCommandLoad) {
    let Ok(read_dir) = std::fs::read_dir(dir) else {
        return;
    };
    let mut paths: Vec<_> = read_dir
        .filter_map(|entry| entry.ok().map(|entry| entry.path()))
        .filter(|path| {
            path.is_file() && path.extension().and_then(|ext| ext.to_str()) == Some("md")
        })
        .collect();
    paths.sort();

    for path in paths {
        let Some(stem) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        if !is_valid_command_word(stem) {
            continue;
        }
        let name = format!("/{stem}");
        let Ok(text) = std::fs::read_to_string(&path) else {
            continue;
        };
        let (frontmatter, body) = burin_tui_frontmatter::split(&text).unwrap_or(("", &text));
        let template = body.trim().to_string();
        if template.is_empty() {
            continue;
        }
        let metadata = match parse_frontmatter(frontmatter) {
            Ok(metadata) => metadata,
            Err(error) => {
                load.notices.push(burin_tui_util::localized_format!(
                    "Skipped {}: invalid frontmatter: {error}",
                    path.display(),
                    error = error
                ));
                continue;
            }
        };
        let summary = metadata
            .description
            .clone()
            .filter(|description| !description.is_empty())
            .or_else(|| {
                template
                    .lines()
                    .map(str::trim)
                    .find(|line| !line.is_empty())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| {
                burin_tui_util::localized_format!("Custom command from {}", path.display())
            });
        push_custom_command(
            load,
            CustomSlashCommand {
                name,
                summary,
                argument_hint: metadata.argument_hint,
                template,
                scope,
                path: path.to_string_lossy().into_owned(),
                source: CustomCommandSource::MarkdownFile,
                allowed_tools: metadata.allowed_tools,
                model: metadata.model,
                agent: metadata.agent,
                subtask: metadata.subtask,
                disable_model_invocation: metadata.disable_model_invocation,
            },
        );
    }
}

fn push_custom_command(load: &mut CustomCommandLoad, command: CustomSlashCommand) {
    if registry::lookup(&command.name).is_some() {
        load.notices.push(burin_tui_util::localized_format!("Custom command {} ({}) is shadowed by the built-in {}; rename the source to expose it.",
            command.name, command.path, command.name));
        return;
    }
    // Project scope loads first; a same-name user command is shadowed.
    if load
        .commands
        .iter()
        .any(|existing| existing.name == command.name)
    {
        return;
    }
    load.commands.push(command);
}

/// A command word is the filename stem: ASCII alphanumeric plus `-`/`_`,
/// starting with an alphanumeric. Anything else (dotfiles, spaces, unicode
/// punctuation) is skipped rather than registered under a surprising name.
pub(crate) fn is_valid_command_word(stem: &str) -> bool {
    let mut chars = stem.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
}

/// Compact metadata labels for slash picker/help. These are descriptive only;
/// executing a custom command still submits the rendered template as a normal
/// prompt turn.
#[must_use]
pub fn command_metadata_labels(command: &CustomSlashCommand) -> Vec<String> {
    let mut labels = Vec::new();
    if command.source == CustomCommandSource::OpenCodeConfig {
        labels.push(command.source.label().to_string());
    }
    if let Some(agent) = command.agent.as_ref().filter(|value| !value.is_empty()) {
        labels.push(burin_tui_util::localized_format!(
            "agent: {agent}",
            agent = agent
        ));
    }
    if matches!(command.subtask, Some(true)) {
        labels.push("subtask".to_string());
    }
    if let Some(model) = command.model.as_ref().filter(|value| !value.is_empty()) {
        labels.push(burin_tui_util::localized_format!(
            "model: {model}",
            model = model
        ));
    }
    if !command.allowed_tools.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "tools: {}",
            command.allowed_tools.len()
        ));
    }
    if command.disable_model_invocation {
        labels.push("manual-only".to_string());
    }
    labels
}

/// Render a custom command template against the invocation tail.
///
/// `$ARGUMENTS` expands to the whole tail joined with single spaces; `$1` ..
/// `$n` expand to positional tokens (empty when absent). `$$` escapes a
/// literal `$`.
#[must_use]
pub fn render_custom_command(template: &str, args: &[String]) -> String {
    let mut out = String::with_capacity(template.len());
    let mut chars = template.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch != '$' {
            out.push(ch);
            continue;
        }
        match chars.peek() {
            Some('$') => {
                chars.next();
                out.push('$');
            }
            Some('A') => {
                let mut lookahead = chars.clone();
                let word: String = std::iter::from_fn(|| {
                    lookahead.next_if(|next| next.is_ascii_alphanumeric() || *next == '_')
                })
                .collect();
                if word == "ARGUMENTS" {
                    chars = lookahead;
                    out.push_str(&args.join(" "));
                } else {
                    out.push('$');
                }
            }
            Some(digit) if digit.is_ascii_digit() => {
                let mut index = Some(0usize);
                while let Some(digit) = chars.next_if(char::is_ascii_digit) {
                    index = index.and_then(|index| {
                        index
                            .checked_mul(10)?
                            .checked_add(digit as usize - '0' as usize)
                    });
                }
                if let Some(index) = index.filter(|index| *index >= 1) {
                    if let Some(arg) = args.get(index - 1) {
                        out.push_str(arg);
                    }
                } else if index == Some(0) {
                    out.push_str("$0");
                }
            }
            _ => out.push('$'),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn bug_regression_large_numeric_placeholders_do_not_crash_or_wrap_to_an_argument() {
        assert_eq!(
            render_custom_command("$18446744073709551617 $1", &["kept".into()]),
            " kept"
        );
    }

    #[test]
    fn yaml_command_fields_use_the_same_rules_as_skills() {
        let tmp = TempRoot::new("yaml-command-fields");
        tmp.write(
            "project/.burin/commands/audit.md",
            "---\ndescription: |-\n  Review the developer's changes:\n  ---\n  Then report.\nallowed-tools:\n- 'Bash(echo one,two)'\n\n- Read\nmodel: route # local choice\ndisable-model-invocation: true # manual\n---\nAudit $ARGUMENTS.",
        );
        let load = load_custom_commands(&tmp.project(), None);
        assert!(load.notices.is_empty(), "{:?}", load.notices);
        assert_eq!(load.commands.len(), 1);
        let command = &load.commands[0];
        assert_eq!(
            command.summary,
            "Review the developer's changes:\n---\nThen report."
        );
        assert_eq!(command.allowed_tools, ["Bash(echo one,two)", "Read"]);
        assert_eq!(command.model.as_deref(), Some("route"));
        assert!(command.disable_model_invocation);
        assert_eq!(command.template, "Audit $ARGUMENTS.");
    }

    #[test]
    fn invalid_yaml_commands_are_skipped_with_a_notice() {
        let tmp = TempRoot::new("invalid-yaml-command");
        tmp.write(
            "project/.burin/commands/audit.md",
            "---\ndisable-model-invocation: true\nallowed-tools: [\n---\nAudit.",
        );
        let load = load_custom_commands(&tmp.project(), None);
        assert!(load.commands.is_empty());
        assert_eq!(load.notices.len(), 1);
        assert!(load.notices[0].contains("audit.md"));
    }

    /// A fresh, isolated temp root per test (no external tempfile dep),
    /// mirroring the [`crate::extensions`] test fixture.
    struct TempRoot {
        path: PathBuf,
    }
    impl TempRoot {
        fn new(label: &str) -> Self {
            let path = std::env::temp_dir().join(format!("burin-tui-custom-{label}"));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Self { path }
        }
        fn project(&self) -> PathBuf {
            self.path.join("project")
        }
        fn home(&self) -> PathBuf {
            self.path.join("home")
        }
        fn write(&self, relative: &str, contents: &str) {
            let path = self.path.join(relative);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, contents).unwrap();
        }
    }
    impl Drop for TempRoot {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    #[test]
    fn loads_project_command_with_frontmatter_description() {
        let tmp = TempRoot::new("frontmatter");
        tmp.write(
            "project/.burin/commands/fix-lint.md",
            "---\ndescription: Fix lint errors\n---\nRun the linter and fix $ARGUMENTS.\n",
        );
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        assert_eq!(load.commands.len(), 1);
        assert!(load.notices.is_empty());
        let command = &load.commands[0];
        assert_eq!(command.name, "/fix-lint");
        assert_eq!(command.summary, "Fix lint errors");
        assert_eq!(command.template, "Run the linter and fix $ARGUMENTS.");
        assert_eq!(command.scope, CustomCommandScope::Project);
        assert_eq!(command.source, CustomCommandSource::MarkdownFile);
    }

    #[test]
    fn summary_falls_back_to_first_body_line() {
        let tmp = TempRoot::new("summary");
        tmp.write(
            "project/.burin/commands/triage.md",
            "\nTriage the open bug reports.\nThen rank them.\n",
        );
        let load = load_custom_commands(&tmp.project(), None);
        assert_eq!(load.commands[0].summary, "Triage the open bug reports.");
    }

    #[test]
    fn builtin_collision_is_skipped_with_notice() {
        let tmp = TempRoot::new("collision");
        tmp.write("project/.burin/commands/help.md", "Show me help.\n");
        // Aliases collide too.
        tmp.write("project/.burin/commands/exit.md", "Quit.\n");
        tmp.write("project/.burin/commands/review.md", "Shadow review mode.\n");
        let load = load_custom_commands(&tmp.project(), None);
        assert!(load.commands.is_empty());
        assert_eq!(load.notices.len(), 3);
        assert!(load.notices.iter().any(|notice| notice.contains("/help")));
        assert!(load.notices.iter().any(|notice| notice.contains("/exit")));
        assert!(load.notices.iter().any(|notice| notice.contains("/review")));
    }

    #[test]
    fn project_shadows_user_and_user_fills_gaps() {
        let tmp = TempRoot::new("precedence");
        tmp.write("project/.burin/commands/deploy.md", "Project deploy.\n");
        tmp.write("home/.burin/commands/deploy.md", "User deploy.\n");
        // Not `review.md`: /review became a builtin in burin#2218, and
        // builtins always win over custom command files.
        tmp.write("home/.burin/commands/summarize.md", "User summarize.\n");
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        assert_eq!(load.commands.len(), 2);
        let deploy = load
            .commands
            .iter()
            .find(|command| command.name == "/deploy")
            .unwrap();
        assert_eq!(deploy.scope, CustomCommandScope::Project);
        assert_eq!(deploy.template, "Project deploy.");
        let summarize = load
            .commands
            .iter()
            .find(|command| command.name == "/summarize")
            .unwrap();
        assert_eq!(summarize.scope, CustomCommandScope::User);
    }

    #[test]
    fn ingests_claude_commands_root_normalized_to_same_object() {
        let tmp = TempRoot::new("claude-commands");
        tmp.write(
            "project/.claude/commands/triage.md",
            "---\ndescription: Triage bugs\nargument-hint: [issue]\nallowed-tools:\n  - Read\n  - Bash(git:*)\nmodel: sonnet\ndisable-model-invocation: true\n---\nTriage $ARGUMENTS.\n",
        );
        tmp.write(
            "home/.claude/commands/standup.md",
            "Write a standup note.\n",
        );
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        let triage = load
            .commands
            .iter()
            .find(|command| command.name == "/triage")
            .expect("project .claude command discovered");
        assert_eq!(triage.summary, "Triage bugs");
        assert_eq!(triage.scope, CustomCommandScope::Project);
        assert_eq!(triage.template, "Triage $ARGUMENTS.");
        assert_eq!(triage.argument_hint.as_deref(), Some("[issue]"));
        assert_eq!(triage.allowed_tools, vec!["Read", "Bash(git:*)"]);
        assert_eq!(triage.model.as_deref(), Some("sonnet"));
        assert!(triage.disable_model_invocation);
        let standup = load
            .commands
            .iter()
            .find(|command| command.name == "/standup")
            .expect("user .claude command discovered");
        assert_eq!(standup.scope, CustomCommandScope::User);
    }

    #[test]
    fn ingests_opencode_commands_roots_normalized_to_same_object() {
        let tmp = TempRoot::new("opencode-commands");
        tmp.write(
            "project/.opencode/commands/test.md",
            "---\ndescription: Run tests with coverage\nagent: build\nmodel: anthropic/claude-3-5-sonnet-20241022\nsubtask: true\nallowed-tools: Read, Bash(npm:*)\n---\nRun $ARGUMENTS.\n",
        );
        tmp.write(
            "home/.config/opencode/commands/standup.md",
            "Write a standup note for $1.\n",
        );
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        let test = load
            .commands
            .iter()
            .find(|command| command.name == "/test")
            .expect("project .opencode command discovered");
        assert_eq!(test.summary, "Run tests with coverage");
        assert_eq!(test.scope, CustomCommandScope::Project);
        assert_eq!(test.source, CustomCommandSource::MarkdownFile);
        assert_eq!(test.template, "Run $ARGUMENTS.");
        assert_eq!(test.agent.as_deref(), Some("build"));
        assert_eq!(
            test.model.as_deref(),
            Some("anthropic/claude-3-5-sonnet-20241022")
        );
        assert_eq!(test.subtask, Some(true));
        assert_eq!(test.allowed_tools, vec!["Read", "Bash(npm:*)"]);
        let standup = load
            .commands
            .iter()
            .find(|command| command.name == "/standup")
            .expect("user opencode command discovered");
        assert_eq!(standup.scope, CustomCommandScope::User);
        assert_eq!(standup.template, "Write a standup note for $1.");
    }

    #[test]
    fn ingests_opencode_jsonc_command_config_normalized_to_same_object() {
        let tmp = TempRoot::new("opencode-config");
        tmp.write(
            "project/opencode.jsonc",
            r#"{
              "$schema": "https://opencode.ai/config.json",
              "command": {
                // Config command names become slash commands.
                "audit": {
                  "template": "Audit $ARGUMENTS and keep https://example.com/a//b intact.",
                  "description": "Audit current diff",
                  "agent": "build",
                  "model": "anthropic/claude-3-5-sonnet-20241022",
                  "subtask": true,
                  "allowed_tools": ["Read", "Bash(git:*)"],
                },
                "empty": {
                  "description": "Missing template is skipped",
                },
                "has space": {
                  "template": "Invalid command key is skipped."
                },
              },
            }"#,
        );
        tmp.write(
            "home/.config/opencode/opencode.json",
            r#"{
              "command": {
                "standup": {
                  "template": "Write a standup note for $1.",
                  "description": "Standup note",
                  "subtask": "false"
                }
              }
            }"#,
        );

        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        let audit = load
            .commands
            .iter()
            .find(|command| command.name == "/audit")
            .expect("project opencode config command discovered");
        assert_eq!(audit.summary, "Audit current diff");
        assert_eq!(audit.scope, CustomCommandScope::Project);
        assert_eq!(audit.source, CustomCommandSource::OpenCodeConfig);
        assert_eq!(
            audit.template,
            "Audit $ARGUMENTS and keep https://example.com/a//b intact."
        );
        assert_eq!(audit.agent.as_deref(), Some("build"));
        assert_eq!(
            audit.model.as_deref(),
            Some("anthropic/claude-3-5-sonnet-20241022")
        );
        assert_eq!(audit.subtask, Some(true));
        assert_eq!(audit.allowed_tools, vec!["Read", "Bash(git:*)"]);
        assert!(audit.path.contains("opencode.jsonc#command.audit"));
        assert!(!load.commands.iter().any(|command| command.name == "/empty"));
        assert!(!load
            .commands
            .iter()
            .any(|command| command.name == "/has space"));

        let standup = load
            .commands
            .iter()
            .find(|command| command.name == "/standup")
            .expect("user opencode config command discovered");
        assert_eq!(standup.scope, CustomCommandScope::User);
        assert_eq!(standup.source, CustomCommandSource::OpenCodeConfig);
        assert_eq!(standup.subtask, Some(false));
    }

    #[test]
    fn opencode_command_file_shadows_opencode_config_entry() {
        let tmp = TempRoot::new("opencode-config-precedence");
        tmp.write(
            "project/.opencode/commands/deliver.md",
            "Deliver from file.\n",
        );
        tmp.write(
            "project/opencode.json",
            r#"{"command":{"deliver":{"template":"Deliver from config."}}}"#,
        );

        let load = load_custom_commands(&tmp.project(), None);
        let deliver = load
            .commands
            .iter()
            .find(|command| command.name == "/deliver")
            .expect("deliver command loaded");
        assert_eq!(deliver.template, "Deliver from file.");
        assert_eq!(deliver.source, CustomCommandSource::MarkdownFile);
    }

    #[test]
    fn project_opencode_config_shadows_user_config_and_user_fills_gaps() {
        let tmp = TempRoot::new("opencode-config-scope");
        tmp.write(
            "project/opencode.json",
            r#"{"command":{"audit":{"template":"Project audit."}}}"#,
        );
        tmp.write(
            "home/.config/opencode/opencode.json",
            r#"{"command":{"audit":{"template":"User audit."},"standup":{"template":"User standup."}}}"#,
        );

        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        let audit = load
            .commands
            .iter()
            .find(|command| command.name == "/audit")
            .expect("audit command loaded");
        assert_eq!(audit.template, "Project audit.");
        assert_eq!(audit.scope, CustomCommandScope::Project);
        let standup = load
            .commands
            .iter()
            .find(|command| command.name == "/standup")
            .expect("standup command loaded");
        assert_eq!(standup.template, "User standup.");
        assert_eq!(standup.scope, CustomCommandScope::User);
    }

    #[test]
    fn opencode_config_builtin_collision_is_skipped_with_notice() {
        let tmp = TempRoot::new("opencode-config-collision");
        tmp.write(
            "project/opencode.json",
            r#"{"command":{"help":{"template":"Shadow help."}}}"#,
        );

        let load = load_custom_commands(&tmp.project(), None);
        assert!(load.commands.is_empty());
        assert_eq!(load.notices.len(), 1);
        assert!(load.notices[0].contains("/help"));
        assert!(load.notices[0].contains("opencode.json#command.help"));
    }

    #[test]
    fn parses_space_separated_allowed_tools_for_agent_skills_style_metadata() {
        let tmp = TempRoot::new("space-tools");
        tmp.write(
            "project/.burin/commands/release.md",
            "---\ndescription: Cut a release\nallowed-tools: Bash(git:*) Bash(gh:*) Read\n---\nRelease $ARGUMENTS.\n",
        );
        let load = load_custom_commands(&tmp.project(), None);
        let release = load
            .commands
            .iter()
            .find(|command| command.name == "/release")
            .expect("release command discovered");

        assert_eq!(
            release.allowed_tools,
            vec!["Bash(git:*)", "Bash(gh:*)", "Read"]
        );
    }

    #[test]
    fn burin_command_shadows_imported_command_roots_of_same_name() {
        let tmp = TempRoot::new("burin-vs-imported");
        // Same command word authored in all project roots: `.burin` is scanned
        // first within the scope, so it wins.
        tmp.write("project/.burin/commands/deliver.md", "Burin deliver.\n");
        tmp.write(
            "project/.opencode/commands/deliver.md",
            "OpenCode deliver.\n",
        );
        tmp.write("project/.claude/commands/deliver.md", "Claude deliver.\n");
        // Any project root shadows a user root of the same name too.
        tmp.write("home/.burin/commands/deliver.md", "User deliver.\n");
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        let commands: Vec<_> = load
            .commands
            .iter()
            .filter(|command| command.name == "/deliver")
            .collect();
        assert_eq!(commands.len(), 1, "one command per name");
        assert_eq!(commands[0].template, "Burin deliver.");
        assert_eq!(commands[0].scope, CustomCommandScope::Project);
    }

    #[test]
    fn skips_empty_invalid_and_non_markdown_files() {
        let tmp = TempRoot::new("skips");
        tmp.write("project/.burin/commands/empty.md", "   \n");
        tmp.write("project/.burin/commands/.hidden.md", "Hidden.\n");
        tmp.write("project/.burin/commands/has space.md", "Spaced.\n");
        tmp.write("project/.burin/commands/notes.txt", "Not markdown.\n");
        let load = load_custom_commands(&tmp.project(), None);
        assert!(load.commands.is_empty());
        assert!(load.notices.is_empty());
    }

    #[test]
    fn missing_directories_load_nothing() {
        let tmp = TempRoot::new("missing");
        let load = load_custom_commands(&tmp.project(), Some(&tmp.home()));
        assert_eq!(load, CustomCommandLoad::default());
    }

    #[test]
    fn unterminated_frontmatter_is_body() {
        let tmp = TempRoot::new("unterminated");
        tmp.write(
            "project/.burin/commands/odd.md",
            "---\ndescription: never closed\nstill the body\n",
        );
        let load = load_custom_commands(&tmp.project(), None);
        assert_eq!(load.commands.len(), 1);
        assert!(load.commands[0].template.starts_with("---"));
    }

    #[test]
    fn renders_arguments_placeholder() {
        let args = vec!["src/main.rs".to_string(), "quickly".to_string()];
        assert_eq!(
            render_custom_command("Fix $ARGUMENTS now.", &args),
            "Fix src/main.rs quickly now."
        );
        assert_eq!(render_custom_command("Fix $ARGUMENTS.", &[]), "Fix .");
    }

    #[test]
    fn renders_positional_placeholders() {
        let args = vec!["alpha".to_string(), "beta".to_string()];
        assert_eq!(
            render_custom_command("first=$1 second=$2 missing=$3", &args),
            "first=alpha second=beta missing="
        );
    }

    #[test]
    fn leaves_non_placeholder_dollars_alone() {
        let args = vec!["x".to_string()];
        assert_eq!(
            render_custom_command("cost $ARGS and $$1 end $", &args),
            "cost $ARGS and $1 end $"
        );
    }
}
