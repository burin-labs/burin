//! Interactive argv: help/version/update, `--continue`, and ACP attach flags.
//!
//! Kept out of `main.rs` so the binary entry stays the process orchestra
//! (env, engine, terminal) and this file owns only "what did the user ask
//! for before a session exists."

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Context, Result};
use burin_tui_engine::{StartupSessionRequest, WebSocketTransportConfig};
use burin_tui_util::localization::{translate, Locale};
use burin_tui_util::localized_format;
use burin_tui_util::session_catalog::{
    conversations_dir, describe_project_session, load_project_sessions,
};

const BURIN_TUI_ACP_URL_ENV: &str = "BURIN_TUI_ACP_URL";
pub(crate) const BURIN_TUI_ACP_API_KEY_ENV: &str = "BURIN_TUI_ACP_API_KEY";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NativeSubcommand {
    Headless,
    AcpServe,
}

impl NativeSubcommand {
    pub(crate) fn parse(argument: Option<&str>) -> Option<Self> {
        match argument {
            Some("headless") => Some(Self::Headless),
            Some("acp-serve") => Some(Self::AcpServe),
            _ => None,
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct StartupOptions {
    pub(crate) session: StartupSessionRequest,
    pub(crate) acp: Option<WebSocketTransportConfig>,
}

/// What `--continue` asked for: a specific saved session, or (with no value)
/// the most recent one for the project.
#[derive(Debug, Clone, PartialEq, Eq)]
enum ContinueSession {
    MostRecent,
    Id(String),
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct ParsedStartupArgs {
    pub(crate) assistant: bool,
    pub(crate) project_root: Option<PathBuf>,
    continue_session: Option<ContinueSession>,
    acp_url: Option<String>,
    acp_api_key: Option<String>,
}

impl ParsedStartupArgs {
    pub(crate) fn uses_local_runtime(&self) -> bool {
        self.acp_url.is_none()
            && std::env::var_os(BURIN_TUI_ACP_URL_ENV).is_none_or(|value| value.is_empty())
    }

    pub(crate) fn allows_automatic_first_run(&self) -> bool {
        !self.assistant && self.continue_session.is_none() && self.uses_local_runtime()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StartupCliAction {
    Help,
    Version,
    Update,
}

impl StartupCliAction {
    pub(crate) fn run(self) -> Result<()> {
        match self {
            Self::Help => {
                println!(
                    "{}",
                    burin_tui_util::localization::translate(interactive_usage())
                );
                Ok(())
            }
            Self::Version => {
                let linked_harn = burin_tui_util::product_info::linked_harn();
                let short_harn_revision = linked_harn
                    .revision
                    .get(..12)
                    .unwrap_or(linked_harn.revision);
                println!(
                    "burin-tui {} (harn {}@{})",
                    burin_tui_app::build_info::build_identity(),
                    linked_harn.version,
                    short_harn_revision,
                );
                Ok(())
            }
            Self::Update => run_burin_update(),
        }
    }
}

pub(crate) fn startup_options_from_parsed(
    parsed: ParsedStartupArgs,
    project_root: &str,
) -> Result<StartupOptions> {
    let acp_url = parsed
        .acp_url
        .or_else(|| std::env::var(BURIN_TUI_ACP_URL_ENV).ok())
        .filter(|url| !url.is_empty());
    let api_key = parsed
        .acp_api_key
        .or_else(|| std::env::var(BURIN_TUI_ACP_API_KEY_ENV).ok())
        .filter(|key| !key.is_empty());
    let acp = acp_url.map(|url| WebSocketTransportConfig { url, api_key });
    let session = match parsed.continue_session {
        // A remote runtime owns its own sessions; only a local id is checked.
        Some(ContinueSession::Id(session_id)) if acp.is_none() => StartupSessionRequest::Load {
            session_id: known_session_id(project_root, session_id)?,
        },
        Some(ContinueSession::Id(session_id)) => StartupSessionRequest::Load { session_id },
        Some(ContinueSession::MostRecent) => StartupSessionRequest::Load {
            session_id: most_recent_session_id(project_root)?,
        },
        None => StartupSessionRequest::New,
    };
    Ok(StartupOptions { session, acp })
}

/// `--continue <id>` for an id this project never saved is refused here. The
/// load would fail and fall back to a new, empty conversation, which reads as
/// a resume that lost everything (bc#9208).
fn known_session_id(project_root: &str, session_id: String) -> Result<String> {
    let known = describe_project_session(project_root, &session_id).with_context(|| {
        localized_format!(
            "--continue: failed to read saved sessions in '{project_root}'",
            project_root = project_root
        )
    })?;
    match known {
        Some(_) => Ok(session_id),
        None => Err(anyhow!(
            localized_format!("--continue: no saved session '{session_id}' in {project_root}. Run `burin --continue` for the most recent one, or /sessions to pick one.", session_id = session_id, project_root = project_root)
        )),
    }
}

/// `--continue` with no session id: resolve the newest saved session for the
/// project, using the same newest-first ordering the `/sessions` picker shows.
fn most_recent_session_id(project_root: &str) -> Result<String> {
    let catalog = load_project_sessions(project_root, 1).with_context(|| {
        localized_format!(
            "--continue: failed to read saved sessions in '{project_root}'",
            project_root = project_root
        )
    })?;
    match catalog.entries.first() {
        Some(entry) => Ok(entry.id.clone()),
        None => Err(anyhow!(localized_format!(
            "--continue: no saved sessions found under {path}",
            path = conversations_dir(project_root).display()
        ))),
    }
}

/// If argv invokes the merged `headless` subcommand (`burin headless ...`),
/// return the argv to forward to the shared headless CLI. The forwarded argv
/// begins with a `burin headless` display name so clap's usage/error output
/// matches the real invocation; the remaining args are the ones after
/// `headless`. Returns `None` for every interactive invocation, so the TUI
/// starts unchanged.
pub(crate) fn headless_subcommand_argv<I>(args: I) -> Option<Vec<String>>
where
    I: IntoIterator<Item = String>,
{
    let mut iter = args.into_iter();
    let _program = iter.next()?;
    if NativeSubcommand::parse(iter.next().as_deref()) != Some(NativeSubcommand::Headless) {
        return None;
    }
    let mut forwarded = vec!["burin headless".to_string()];
    forwarded.extend(iter);
    Some(forwarded)
}

/// What `burin acp-serve` was asked to serve.
///
/// The native IDE speaks ACP to a runtime process over stdio. It used to spawn
/// `harn serve acp`, which accepts no confinement input of any kind, so the
/// IDE was the one surface that selected no sandbox profile (bc#8381). This
/// subcommand serves the same protocol through Burin's engine, which resolves
/// the profile from the command line, then `tui.session.sandboxProfile`, then
/// the mode's own default row.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct AcpServeRequest {
    pub(crate) pipeline: Option<String>,
    pub(crate) sandbox_profile: Option<String>,
    pub(crate) mode: String,
    /// The version of the app that starts this program.
    pub(crate) app_version: Option<String>,
    /// Set for a person's own chat: the language to ask them about their
    /// GitHub login in. Without it, no chat gets that login.
    pub(crate) github_login: Option<Locale>,
}

impl AcpServeRequest {
    /// The two change together, so a chat across versions could break anywhere.
    pub(crate) fn require_same_version(&self, own: &str) -> Result<()> {
        match self.app_version.as_deref() {
            Some(app) if app != own => Err(anyhow!(
                "Burin is version {app}, but the program its chats run on is version {own}. \
                 In a Burin checkout, run `make swift-build`; otherwise reinstall Burin. \
                 Then restart it."
            )),
            _ => Ok(()),
        }
    }
}

/// If argv invokes `burin acp-serve ...`, parse it. Returns `None` for every
/// other invocation so the interactive surface starts unchanged.
pub(crate) fn acp_serve_request<I>(args: I) -> Result<Option<AcpServeRequest>>
where
    I: IntoIterator<Item = String>,
{
    let mut iter = args.into_iter();
    let Some(_program) = iter.next() else {
        return Ok(None);
    };
    if NativeSubcommand::parse(iter.next().as_deref()) != Some(NativeSubcommand::AcpServe) {
        return Ok(None);
    }
    let mut request = AcpServeRequest::default();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--sandbox-profile" => {
                request.sandbox_profile = Some(
                    iter.next()
                        .ok_or_else(|| anyhow!(translate("--sandbox-profile requires a value")))?,
                );
            }
            "--mode" => {
                request.mode = iter
                    .next()
                    .ok_or_else(|| anyhow!(translate("--mode requires a value")))?;
            }
            "--app-version" => {
                request.app_version = Some(
                    iter.next()
                        .ok_or_else(|| anyhow!("--app-version requires a value"))?,
                );
            }
            "--github-login" => {
                let language = iter
                    .next()
                    .ok_or_else(|| anyhow!("--github-login requires a value"))?;
                request.github_login = Some(Locale::from_identifier(&language));
            }
            other if other.starts_with('-') => {
                return Err(anyhow!(localized_format!(
                    "burin acp-serve: unknown option {other}",
                    other = other
                )));
            }
            other => {
                if request.pipeline.is_some() {
                    return Err(anyhow!(localized_format!(
                        "burin acp-serve accepts one pipeline path; received a second: {other}",
                        other = other
                    )));
                }
                request.pipeline = Some(other.to_string());
            }
        }
    }
    Ok(Some(request))
}

pub(crate) fn startup_cli_action<I>(args: I) -> Result<Option<StartupCliAction>>
where
    I: IntoIterator<Item = String>,
{
    let mut iter = args.into_iter().peekable();
    let mut project_root_seen = false;
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "-h" | "--help" | "help" => return Ok(Some(StartupCliAction::Help)),
            "-V" | "--version" | "version" => return Ok(Some(StartupCliAction::Version)),
            "update" => match iter.next() {
                None => return Ok(Some(StartupCliAction::Update)),
                Some(next) if matches!(next.as_str(), "-h" | "--help" | "help") => {
                    return Ok(Some(StartupCliAction::Help));
                }
                Some(next) => {
                    return Err(anyhow!(localized_format!(
                        "unknown argument for 'update': '{next}'",
                        next = next
                    )));
                }
            },
            // `--continue`'s value is optional: only consume the next arg when
            // it is a session id, so `burin --continue --help` still reaches
            // the `--help` branch above.
            "--continue" => {
                if iter.peek().is_some_and(|next| !next.starts_with('-')) {
                    let _ = iter.next();
                }
            }
            "--acp-url" | "--acp-api-key" => {
                let _ = iter.next();
            }
            "--assistant" => {}
            _ if arg.starts_with("--continue=")
                || arg.starts_with("--acp-url=")
                || arg.starts_with("--acp-api-key=") => {}
            _ if !arg.starts_with('-') && !project_root_seen => {
                project_root_seen = true;
            }
            _ => {
                return Err(anyhow!(localized_format!(
                    "unknown argument '{arg}'\n\n{usage}",
                    arg = arg,
                    usage = translate(interactive_usage())
                )))
            }
        }
    }
    Ok(None)
}

fn interactive_usage() -> &'static str {
    "Burin interactive TUI\n\nUsage: burin [PROJECT] [OPTIONS]\n       burin update\n       burin headless <SUBCOMMAND> [ARGS]\n\nArguments:\n    PROJECT                    Project directory (defaults to HARN_PROJECT_ROOT or the current directory)\n\nCommands:\n    update                     Update a repo-local Burin install to latest main\n    headless                   Run a non-interactive subcommand (JSON in / JSON out)\n\nOptions:\n    --assistant                Talk to your assistant: it plans, runs parallel workers, and remembers what you tell it. Works in PROJECT or the current repository, otherwise in a private workspace\n    --continue [SESSION_ID]    Resume the most recent session, or a specific saved session\n    --acp-url <URL>            Attach to an external ACP WebSocket server\n    --acp-api-key <KEY>        Bearer token for --acp-url\n-h, --help                     Print help\n-V, --version                  Print version\n\nFor scripts and CI, use `burin headless` (e.g. `burin headless help`)."
}

pub(crate) fn parse_startup_args<I>(args: I) -> Result<ParsedStartupArgs>
where
    I: IntoIterator<Item = String>,
{
    let mut parsed = ParsedStartupArgs::default();
    let mut iter = args.into_iter().peekable();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--assistant" => {
                if parsed.assistant {
                    return Err(anyhow!(translate("--assistant may only be provided once")));
                }
                parsed.assistant = true;
            }
            "--continue" => {
                // The session id is optional: a bare `--continue` (end of args
                // or another flag next) resumes the most recent session. A
                // directory next is the PROJECT, not an id: `burin --continue
                // <project>` read the path as a session id, failed to load it,
                // and opened an empty conversation (bc#9208).
                let request = match iter.peek() {
                    Some(next) if !next.starts_with('-') && !Path::new(next).is_dir() => {
                        ContinueSession::Id(iter.next().expect("peeked value must exist"))
                    }
                    _ => ContinueSession::MostRecent,
                };
                set_once(&mut parsed.continue_session, request, "--continue")?;
            }
            "--acp-url" => {
                let value = required_flag_value(
                    &mut iter,
                    "--acp-url",
                    RequiredStartupValue::WebSocketUrl,
                )?;
                set_once(&mut parsed.acp_url, value, "--acp-url")?;
            }
            "--acp-api-key" => {
                let value =
                    required_flag_value(&mut iter, "--acp-api-key", RequiredStartupValue::ApiKey)?;
                set_once(&mut parsed.acp_api_key, value, "--acp-api-key")?;
            }
            _ => {
                if let Some(value) = arg.strip_prefix("--continue=") {
                    require_nonempty_equals(value, "--continue", RequiredStartupValue::SessionId)?;
                    set_once(
                        &mut parsed.continue_session,
                        ContinueSession::Id(value.to_string()),
                        "--continue",
                    )?;
                } else if let Some(value) = arg.strip_prefix("--acp-url=") {
                    require_nonempty_equals(
                        value,
                        "--acp-url",
                        RequiredStartupValue::WebSocketUrl,
                    )?;
                    set_once(&mut parsed.acp_url, value.to_string(), "--acp-url")?;
                } else if let Some(value) = arg.strip_prefix("--acp-api-key=") {
                    require_nonempty_equals(value, "--acp-api-key", RequiredStartupValue::ApiKey)?;
                    set_once(&mut parsed.acp_api_key, value.to_string(), "--acp-api-key")?;
                } else if !arg.starts_with('-') {
                    set_once(&mut parsed.project_root, PathBuf::from(arg), "PROJECT")?;
                } else {
                    return Err(anyhow!(localized_format!(
                        "unknown argument '{arg}'",
                        arg = arg
                    )));
                }
            }
        }
    }
    Ok(parsed)
}

const INSTALLED_UPDATE_GUIDANCE: &str = "No update was installed. For a downloaded install, get the latest release from https://github.com/burin-labs/burin-releases/releases, extract the archive for your platform, and replace the complete installed package. If a package manager installed burin, update it with that same package manager.";

fn run_burin_update() -> Result<()> {
    let repo_root = infer_update_repo_root()?;
    let script = repo_root.join("scripts/update-global-burin.sh");
    if !script.is_file() {
        return Err(anyhow!(localized_format!(
            "burin update could not find {script}\n{guidance}",
            script = script.display(),
            guidance = translate(INSTALLED_UPDATE_GUIDANCE)
        )));
    }
    let status = burin_tui_util::repo_command::repo_command(&script)
        .status()
        .map_err(|error| {
            anyhow!(localized_format!(
                "failed to run {script}: {error}",
                script = script.display(),
                error = error
            ))
        })?;
    if status.success() {
        Ok(())
    } else {
        Err(anyhow!(localized_format!(
            "burin update failed with status {status}",
            status = status
        )))
    }
}

fn infer_update_repo_root() -> Result<PathBuf> {
    if let Ok(root) = std::env::var("BURIN_INSTALL_REPO_ROOT") {
        let root = PathBuf::from(root);
        if root.join("scripts/update-global-burin.sh").is_file() {
            return Ok(root);
        }
    }
    let exe = burin_tui_util::paths::current_exe_path()
        .context(translate("could not determine current executable path"))?;
    find_update_repo_root_from_exe(&exe).ok_or_else(|| {
        anyhow!(localized_format!(
            "burin update could not find a source checkout for {path}\n{guidance}",
            path = exe.display(),
            guidance = translate(INSTALLED_UPDATE_GUIDANCE)
        ))
    })
}

fn find_update_repo_root_from_exe(exe: &Path) -> Option<PathBuf> {
    exe.ancestors()
        .find(|path| path.join("scripts/update-global-burin.sh").is_file())
        .map(Path::to_path_buf)
}

#[derive(Clone, Copy)]
enum RequiredStartupValue {
    WebSocketUrl,
    ApiKey,
    SessionId,
}

impl RequiredStartupValue {
    fn error(self, flag: &str) -> anyhow::Error {
        anyhow!(match self {
            Self::WebSocketUrl => localized_format!("{flag} requires a WebSocket URL", flag = flag),
            Self::ApiKey => localized_format!("{flag} requires an API key", flag = flag),
            Self::SessionId => localized_format!("{flag} requires a session ID", flag = flag),
        })
    }
}

fn require_nonempty_equals(value: &str, flag: &str, label: RequiredStartupValue) -> Result<()> {
    if value.is_empty() {
        return Err(label.error(flag));
    }
    Ok(())
}

fn required_flag_value<I>(iter: &mut I, flag: &str, label: RequiredStartupValue) -> Result<String>
where
    I: Iterator<Item = String>,
{
    let Some(value) = iter.next() else {
        return Err(label.error(flag));
    };
    if value.starts_with('-') {
        return Err(label.error(flag));
    }
    Ok(value)
}

fn set_once<T>(slot: &mut Option<T>, value: T, flag: &str) -> Result<()> {
    if slot.is_some() {
        return Err(anyhow!(localized_format!(
            "{flag} may only be supplied once",
            flag = flag
        )));
    }
    *slot = Some(value);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_util::conversation_store::{
        persist_interactive_session_open, InteractiveConversationSeed,
    };

    fn owned(args: &[&str]) -> Vec<String> {
        args.iter().map(|arg| (*arg).to_string()).collect()
    }

    #[test]
    fn parse_startup_args_accepts_continue_space_and_equals_forms() {
        assert_eq!(
            parse_startup_args(owned(&["--continue", "sess-1"]))
                .unwrap()
                .continue_session,
            Some(ContinueSession::Id("sess-1".to_string()))
        );
        assert_eq!(
            parse_startup_args(owned(&["--continue=sess-2"]))
                .unwrap()
                .continue_session,
            Some(ContinueSession::Id("sess-2".to_string()))
        );
    }

    #[test]
    fn parse_startup_args_continue_before_a_project_directory_resumes_that_project() {
        // bc#9208: `burin --continue <project>` must not read the project path
        // as a session id.
        let project = tempfile::tempdir().expect("tempdir");
        let project_path = project.path().to_string_lossy().into_owned();
        let parsed = parse_startup_args(owned(&["--continue", &project_path])).unwrap();
        assert_eq!(parsed.continue_session, Some(ContinueSession::MostRecent));
        assert_eq!(parsed.project_root, Some(PathBuf::from(&project_path)));
    }

    #[test]
    fn parse_startup_args_bare_continue_means_most_recent() {
        assert_eq!(
            parse_startup_args(owned(&["--continue"]))
                .unwrap()
                .continue_session,
            Some(ContinueSession::MostRecent)
        );
        let parsed = parse_startup_args(owned(&["--continue", "--acp-url", "ws://x"])).unwrap();
        assert_eq!(parsed.continue_session, Some(ContinueSession::MostRecent));
        assert_eq!(parsed.acp_url, Some("ws://x".to_string()));
    }

    #[test]
    fn most_recent_session_id_picks_newest_or_errors_when_empty() {
        let root = tempfile::tempdir().expect("tempdir");
        let root_str = root.path().to_string_lossy().into_owned();
        let error =
            most_recent_session_id(&root_str).expect_err("no sessions should be a clean error");
        assert!(error.to_string().contains("no saved sessions"));

        for id in ["older", "newest"] {
            persist_interactive_session_open(
                &root_str,
                &InteractiveConversationSeed {
                    session_id: id,
                    parent_session_id: None,
                    title: None,
                    provider: "fixture",
                    model: "fixture-fast",
                    source: "test",
                },
            )
            .expect("create canonical session");
        }
        assert_eq!(most_recent_session_id(&root_str).unwrap(), "newest");
    }

    #[test]
    fn continue_with_an_unknown_session_id_is_refused_and_a_known_one_loads() {
        // bc#9208: an unknown id used to fall back to a new, empty conversation.
        let root = tempfile::tempdir().expect("tempdir");
        let root_str = root.path().to_string_lossy().into_owned();
        persist_interactive_session_open(
            &root_str,
            &InteractiveConversationSeed {
                session_id: "saved",
                parent_session_id: None,
                title: None,
                provider: "fixture",
                model: "fixture-fast",
                source: "test",
            },
        )
        .expect("create canonical session");
        let with_id = |id: &str| ParsedStartupArgs {
            continue_session: Some(ContinueSession::Id(id.to_string())),
            ..ParsedStartupArgs::default()
        };

        let error = startup_options_from_parsed(with_id("typo"), &root_str)
            .expect_err("an unknown id is refused");
        let message = error.to_string();
        assert!(
            message.contains("'typo'"),
            "names the id it tried: {message}"
        );
        assert!(message.contains("/sessions"), "says how to list: {message}");

        let known = startup_options_from_parsed(with_id("saved"), &root_str).expect("known id");
        assert!(matches!(
            known.session,
            StartupSessionRequest::Load { session_id } if session_id == "saved"
        ));
    }

    #[test]
    fn parse_startup_args_accepts_acp_url_and_key() {
        let parsed = parse_startup_args(owned(&[
            "--acp-url",
            "ws://127.0.0.1:8789/acp",
            "--acp-api-key=secret",
        ]))
        .unwrap();
        assert_eq!(parsed.acp_url, Some("ws://127.0.0.1:8789/acp".to_string()));
        assert_eq!(parsed.acp_api_key, Some("secret".to_string()));
    }

    /// One changed line leaves the whole text without a translation. The
    /// headless help has the same check in `localized_help.rs`.
    #[test]
    fn the_main_help_is_translated_as_a_whole() {
        for locale in [
            Locale::Es,
            Locale::Fr,
            Locale::De,
            Locale::PtBr,
            Locale::It,
            Locale::Ja,
            Locale::Ko,
            Locale::ZhHans,
            Locale::Ru,
        ] {
            let help = interactive_usage();
            assert_ne!(locale.translate(help), help, "{locale:?}");
        }
    }

    #[test]
    fn parse_startup_args_accepts_assistant_once() {
        let parsed = parse_startup_args(owned(&["--assistant", "--continue"])).unwrap();
        assert!(parsed.assistant);
        assert_eq!(parsed.continue_session, Some(ContinueSession::MostRecent));
        assert!(parse_startup_args(owned(&["--assistant", "--assistant"])).is_err());
        assert!(interactive_usage().contains("otherwise in a private workspace"));
    }

    #[test]
    fn parse_startup_args_accepts_one_project_directory() {
        let parsed = parse_startup_args(owned(&[".", "--continue"])).unwrap();
        assert_eq!(parsed.project_root, Some(PathBuf::from(".")));
        assert_eq!(parsed.continue_session, Some(ContinueSession::MostRecent));
        assert!(interactive_usage().contains("burin [PROJECT] [OPTIONS]"));

        assert!(parse_startup_args(owned(&["one", "two"])).is_err());
        let assistant = parse_startup_args(owned(&[".", "--assistant"])).unwrap();
        assert!(assistant.assistant);
        assert_eq!(assistant.project_root, Some(PathBuf::from(".")));
    }

    #[test]
    fn parse_startup_args_rejects_unknown_args() {
        let error = parse_startup_args(owned(&["--theme", "dark"]))
            .expect_err("unknown args should not launch the TUI");
        assert!(error.to_string().contains("unknown argument '--theme'"));
    }

    #[test]
    fn startup_cli_action_handles_help_and_version_before_startup() {
        assert_eq!(
            startup_cli_action(owned(&["--help"])).unwrap(),
            Some(StartupCliAction::Help)
        );
        assert_eq!(
            startup_cli_action(owned(&["--version"])).unwrap(),
            Some(StartupCliAction::Version)
        );
        assert_eq!(
            startup_cli_action(owned(&["update"])).unwrap(),
            Some(StartupCliAction::Update)
        );
        assert_eq!(
            startup_cli_action(owned(&["update", "--help"])).unwrap(),
            Some(StartupCliAction::Help)
        );
        assert_eq!(
            startup_cli_action(owned(&["--continue", "sess-1"])).unwrap(),
            None
        );
        assert_eq!(
            startup_cli_action(owned(&["--continue", "help"])).unwrap(),
            None
        );
        assert_eq!(
            startup_cli_action(owned(&["--continue=sess-1", "--help"])).unwrap(),
            Some(StartupCliAction::Help)
        );
        assert_eq!(
            startup_cli_action(owned(&["--acp-url", "version"])).unwrap(),
            None
        );
        assert_eq!(startup_cli_action(owned(&["."])).unwrap(), None);
        assert_eq!(
            startup_cli_action(owned(&[".", "--help"])).unwrap(),
            Some(StartupCliAction::Help)
        );
    }

    #[test]
    fn startup_cli_action_rejects_unknown_commands() {
        let error = startup_cli_action(owned(&["one", "two"]))
            .expect_err("a second positional argument should not launch the TUI");
        assert!(error.to_string().contains("unknown argument 'two'"));
        let error = startup_cli_action(owned(&["update", "--now"]))
            .expect_err("unknown update arg should not run update");
        assert!(error
            .to_string()
            .contains("unknown argument for 'update': '--now'"));
    }

    #[test]
    fn parse_startup_args_rejects_missing_or_duplicate_values() {
        assert!(parse_startup_args(owned(&["--continue", "--theme"])).is_err());
        assert!(parse_startup_args(owned(&["--continue="])).is_err());
        assert!(parse_startup_args(owned(&["--acp-url="])).is_err());
        assert!(parse_startup_args(owned(&["--continue", "sess-1", "--continue=sess-2"])).is_err());
        assert!(parse_startup_args(owned(&["--acp-url", "ws://x", "--acp-url=ws://y"])).is_err());
    }

    #[test]
    fn acp_serve_request_parses_the_ide_invocation() {
        let request = acp_serve_request(owned(&[
            "burin",
            "acp-serve",
            "--mode",
            "review",
            "--github-login",
            "de",
            "/pipelines/mode/auto.harn",
        ]))
        .expect("parse")
        .expect("acp-serve should be recognized");
        assert_eq!(
            request.pipeline.as_deref(),
            Some("/pipelines/mode/auto.harn")
        );
        assert_eq!(request.mode, "review");
        assert_eq!(request.github_login, Some(Locale::De));
        assert_eq!(request.sandbox_profile, None);
    }

    #[test]
    fn acp_serve_refuses_an_app_of_another_version() {
        let started_by = |version: &str| {
            acp_serve_request(owned(&["burin", "acp-serve", "--app-version", version]))
                .expect("parse")
                .expect("acp-serve should be recognized")
                .require_same_version("1.2.3")
        };
        assert!(started_by("1.2.3").is_ok());
        let refusal = started_by("1.2.4").unwrap_err().to_string();
        for part in ["1.2.4", "1.2.3", "make swift-build"] {
            assert!(refusal.contains(part), "{refusal}");
        }
    }

    #[test]
    fn acp_serve_request_carries_an_explicit_profile() {
        let request = acp_serve_request(owned(&[
            "burin",
            "acp-serve",
            "--sandbox-profile",
            "unrestricted",
            "auto.harn",
        ]))
        .expect("parse")
        .expect("acp-serve should be recognized");
        assert_eq!(request.sandbox_profile.as_deref(), Some("unrestricted"));
    }

    #[test]
    fn acp_serve_request_ignores_every_other_invocation() {
        assert!(acp_serve_request(owned(&["burin"]))
            .expect("parse")
            .is_none());
        assert!(acp_serve_request(owned(&["burin", "headless", "agent"]))
            .expect("parse")
            .is_none());
        assert!(acp_serve_request(owned(&["burin", "--continue"]))
            .expect("parse")
            .is_none());
    }

    /// A flag whose value is missing must not be swallowed as the pipeline
    /// path. Resolving the wrong profile silently is the failure this whole
    /// subcommand exists to stop, so it refuses instead.
    #[test]
    fn acp_serve_request_refuses_a_flag_without_a_value() {
        assert!(acp_serve_request(owned(&["burin", "acp-serve", "--sandbox-profile"])).is_err());
        assert!(acp_serve_request(owned(&["burin", "acp-serve", "--mode"])).is_err());
        assert!(acp_serve_request(owned(&["burin", "acp-serve", "one.harn", "two.harn"])).is_err());
        assert!(acp_serve_request(owned(&["burin", "acp-serve", "--nope"])).is_err());
    }

    #[test]
    fn headless_subcommand_argv_forwards_after_headless() {
        let forwarded =
            headless_subcommand_argv(owned(&["burin", "headless", "agent", "--model", "x"]))
                .expect("headless invocation should forward");
        assert_eq!(
            forwarded,
            owned(&["burin headless", "agent", "--model", "x"])
        );
    }

    #[test]
    fn headless_subcommand_argv_forwards_bare_headless() {
        let forwarded = headless_subcommand_argv(owned(&["burin", "headless"]))
            .expect("bare headless should forward");
        assert_eq!(forwarded, owned(&["burin headless"]));
    }

    #[test]
    fn headless_subcommand_argv_ignores_interactive_invocations() {
        assert_eq!(headless_subcommand_argv(owned(&["burin"])), None);
        assert_eq!(
            headless_subcommand_argv(owned(&["burin", "--continue", "sess-1"])),
            None
        );
        assert_eq!(
            headless_subcommand_argv(owned(&["burin", "--acp-url", "headless"])),
            None
        );
    }
}
