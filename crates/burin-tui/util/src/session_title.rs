//! The TUI's half of session naming.
//!
//! A session gets a deterministic name the moment it is created, so the picker
//! is never blank. Once the first turn settles, this module asks the shared
//! `oneshot/title-gen` pipeline for a better one and writes it as a DERIVED
//! title: the write carries no pin intent, so the Harn session store keeps a
//! name the user set instead. That conflict rule has one owner
//! (`resolve_title_update` in `harn-session-store`); nothing here re-implements
//! it.
//!
//! Two inputs make the generated name distinguishing rather than decorative,
//! and the old truncating titler had neither (bc#6905):
//!
//! * what the session has done so far, which is the only thing separating five
//!   sessions opened with near-identical prompts, and
//! * the names already taken by sibling sessions in the same project, passed as
//!   an explicit constraint.
//!
//! Naming runs the `harn` subprocess, so callers must invoke it OFF the render
//! loop. Every failure is silent by design: the session keeps the deterministic
//! name it already has.

use serde_json::{json, Map, Value};

use crate::harn_driver::PipelineHarnMismatch;
use crate::secret_redaction::redact_secrets_in_text;
use crate::session_catalog;
use crate::session_title_config::SessionTitleConfig;

/// The one name a session carries before anything has named it.
///
/// Five spellings used to mean this (`New chat`, `New conversation`, `Chat`,
/// `untitled`, `Untitled`), so "is this session named yet?" had five different
/// answers depending on which surface asked. Every surface now writes this one,
/// and [`is_unnamed`] still recognizes the retired spellings so sessions saved
/// by an older build are not mistaken for named ones.
pub const UNNAMED_SESSION: &str = "New conversation";

/// Why a title run kept the seed name. Each pipeline reason is one member of
/// title-gen's `TitleFailureReason` type, mapped by name; the test
/// `every_pipeline_failure_reason_has_a_host_mapping` fails when the pipeline
/// adds one this does not map. Everything written to the runtime notes log is
/// a fixed sentence or a stable code, never provider text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TitleGenerationFailure {
    MissingOpeningMessage,
    NoModelRoute,
    ModelCallFailed,
    InvalidTitleResponse,
    PipelineFailed,
    TitlePersistenceFailed,
    /// The resolved `harn` is not the version this build links; carries the
    /// refusal, which names both versions and the binary's path.
    HarnVersionMismatch(String),
    /// A reason outside the known set, kept verbatim when it has the shape of
    /// a stable code (`[a-z0-9_.:-]`, at most 64 characters) and withheld
    /// otherwise.
    Unrecognized(Option<String>),
}

impl TitleGenerationFailure {
    fn from_pipeline_reason(reason: &str) -> Self {
        match reason {
            "missing_opening_message" => Self::MissingOpeningMessage,
            "no_model_route" => Self::NoModelRoute,
            "model_call_failed" => Self::ModelCallFailed,
            "invalid_title_response" => Self::InvalidTitleResponse,
            "pipeline_failed" => Self::PipelineFailed,
            other => Self::Unrecognized(stable_code(other)),
        }
    }

    /// Classify a non-`ok` pipeline value: title-gen's own `reason`, or the
    /// code of a Harn error event when the pipeline never ran (a compile
    /// error reads `compile_error`).
    fn from_pipeline_value(value: &Value) -> Self {
        let reason = value
            .get("reason")
            .and_then(Value::as_str)
            .or_else(|| value.pointer("/error/code").and_then(Value::as_str))
            .unwrap_or("");
        Self::from_pipeline_reason(reason)
    }

    /// A concise, secret-safe explanation suitable for the TUI diagnostics log.
    pub fn diagnostic(&self) -> String {
        match self {
            Self::MissingOpeningMessage => {
                "The session title pipeline received no opening message.".to_string()
            }
            Self::NoModelRoute => "No model route was available for the session title.".to_string(),
            Self::ModelCallFailed => "The session title model call failed.".to_string(),
            Self::InvalidTitleResponse => {
                "The session title model returned no usable title.".to_string()
            }
            Self::PipelineFailed => "The session title pipeline could not run.".to_string(),
            Self::TitlePersistenceFailed => {
                "The generated session title could not be saved.".to_string()
            }
            Self::HarnVersionMismatch(refusal) => {
                format!("The session title pipeline was not run: {refusal}")
            }
            Self::Unrecognized(Some(code)) => {
                format!("The session title pipeline failed with an unmapped reason: {code}")
            }
            Self::Unrecognized(None) => {
                "The session title pipeline failed with an unmapped reason that was not a stable code."
                    .to_string()
            }
        }
    }
}

/// `raw` when it looks like a stable reason code, so it can be logged verbatim.
fn stable_code(raw: &str) -> Option<String> {
    let shaped = !raw.is_empty()
        && raw.len() <= 64
        && raw
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "_.:-".contains(c));
    shaped.then(|| raw.to_string())
}

/// The spellings that used to mean "not named yet", kept only for reading old
/// rows. Never write one of these; write [`UNNAMED_SESSION`].
const RETIRED_UNNAMED_SPELLINGS: &[&str] = &["new chat", "new conversation", "chat", "untitled"];

/// Longest name we store. Matches `session_commands::normalize_session_title`,
/// so a generated name and a typed one are subject to the same limit.
const MAX_TITLE_CHARS: usize = 80;

/// How many sibling names to show the namer.
const MAX_SIBLINGS: usize = 10;

/// How many sessions to scan for siblings. Larger than `MAX_SIBLINGS` because
/// unnamed and duplicate rows are filtered out of the scan.
const SIBLING_SCAN_LIMIT: usize = 40;

/// Whether `title` is a placeholder rather than a name that means something.
///
/// Case-insensitive, and blank counts as unnamed.
pub fn is_unnamed(title: &str) -> bool {
    let trimmed = title.trim();
    if trimmed.is_empty() {
        return true;
    }
    RETIRED_UNNAMED_SPELLINGS
        .iter()
        .any(|spelling| trimmed.eq_ignore_ascii_case(spelling))
}

/// Normalize a name for storage: collapse whitespace, redact, and cap length.
///
/// Redaction is not optional. Session names are stored as session METADATA, so
/// the store's event-redaction hook never sees them, and both the opening
/// message and a model's echo of it routinely carry an inline credential.
pub fn normalize_generated_title(raw: &str) -> Option<String> {
    let redacted = redact_secrets_in_text(raw);
    let collapsed = redacted.split_whitespace().collect::<Vec<_>>().join(" ");
    let capped: String = collapsed.chars().take(MAX_TITLE_CHARS).collect();
    let trimmed = capped.trim();
    if trimmed.is_empty() || is_unnamed(trimmed) {
        return None;
    }
    Some(trimmed.to_string())
}

/// Names already taken by other sessions in this project.
///
/// Excludes `session_id` itself, placeholder names, and duplicates, so the
/// namer sees a list of real, distinct names or no list at all.
pub fn sibling_titles(project_root: &str, session_id: &str) -> Vec<String> {
    let Ok(catalog) = session_catalog::load_project_sessions(project_root, SIBLING_SCAN_LIMIT)
    else {
        return Vec::new();
    };
    let mut names: Vec<String> = Vec::new();
    for entry in catalog.entries {
        if names.len() >= MAX_SIBLINGS {
            break;
        }
        if entry.id == session_id {
            continue;
        }
        let Some(title) = entry.title else { continue };
        let trimmed = title.trim();
        if is_unnamed(trimmed) {
            continue;
        }
        if names.iter().any(|seen| seen.eq_ignore_ascii_case(trimmed)) {
            continue;
        }
        names.push(trimmed.to_string());
    }
    names
}

/// Tell a pipeline what the chat runs on. Without it, and without a local
/// model, the pipeline asks nobody; see `auto-model-ladder.harn`.
pub(crate) fn insert_session_route(extra: &mut Map<String, Value>, route: Option<(&str, &str)>) {
    if let Some((provider, model)) = route {
        extra.insert("session_provider".to_string(), json!(provider));
        extra.insert("session_model".to_string(), json!(model));
    }
}

/// Ask the shared pipeline for a name. Returns `None` on any failure, on an
/// `ok:false` envelope, or when the configured mode does not generate names.
///
/// `recon` is what the session has done so far. Pass `None` when there is
/// nothing yet; the pipeline degrades to naming from the opening message alone.
pub fn generate_title(
    project_root: &str,
    session_id: &str,
    first_prompt: &str,
    recon: Option<&str>,
    config: &SessionTitleConfig,
    session_route: Option<(&str, &str)>,
    runner: Option<&dyn crate::harn_driver::ModelPipelineRunner>,
) -> Result<Option<String>, TitleGenerationFailure> {
    if !config.generates_via_pipeline() {
        return Ok(None);
    }
    if first_prompt.trim().is_empty() {
        return Ok(None);
    }
    let runner = runner.ok_or(TitleGenerationFailure::PipelineFailed)?;
    let mut extra: Map<String, Value> = Map::new();
    extra.insert("first_prompt".to_string(), json!(first_prompt));
    extra.insert(
        "sibling_titles".to_string(),
        json!(sibling_titles(project_root, session_id)),
    );
    extra.insert("project".to_string(), json!(project_root));
    extra.insert("model".to_string(), json!(config.model));
    if let Some(recon) = recon.map(str::trim).filter(|value| !value.is_empty()) {
        extra.insert("recon".to_string(), json!(recon));
    }
    insert_session_route(&mut extra, session_route);

    let args = ["--json".to_string()];
    let value = crate::harn_driver::run_model_pipeline(
        project_root,
        "title-gen",
        &args,
        true,
        &extra,
        runner,
    )
    .map_err(|error| match error.downcast_ref::<PipelineHarnMismatch>() {
        Some(mismatch) => TitleGenerationFailure::HarnVersionMismatch(mismatch.to_string()),
        None => TitleGenerationFailure::PipelineFailed,
    })?;
    if !value.get("ok").and_then(Value::as_bool).unwrap_or(false) {
        return Err(TitleGenerationFailure::from_pipeline_value(&value));
    }
    normalize_generated_title(
        value
            .get("title")
            .and_then(Value::as_str)
            .ok_or(TitleGenerationFailure::InvalidTitleResponse)?,
    )
    .map(Some)
    .ok_or(TitleGenerationFailure::InvalidTitleResponse)
}

/// Generate and store a name for `session_id`, once.
///
/// Returns the stored name, or `None` when nothing was written. The write is
/// derived: it names no pin intent, so a name the user set wins.
pub fn name_session(
    project_root: &str,
    session_id: &str,
    first_prompt: &str,
    recon: Option<&str>,
    config: &SessionTitleConfig,
    session_route: Option<(&str, &str)>,
    runner: &dyn crate::harn_driver::ModelPipelineRunner,
) -> Result<Option<String>, TitleGenerationFailure> {
    let Some(title) = generate_title(
        project_root,
        session_id,
        first_prompt,
        recon,
        config,
        session_route,
        Some(runner),
    )?
    else {
        return Ok(None);
    };
    crate::conversation_store::write_derived_title(project_root, session_id, &title)
        .map_err(|_| TitleGenerationFailure::TitlePersistenceFailed)?;
    Ok(Some(title))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipeline_failure_reasons_become_secret_safe_diagnostics() {
        let failure = TitleGenerationFailure::from_pipeline_reason("no_model_route");
        assert_eq!(failure, TitleGenerationFailure::NoModelRoute);
        assert_eq!(
            failure.diagnostic(),
            "No model route was available for the session title."
        );
        // A code-shaped reason is kept verbatim; anything else is withheld.
        let unmapped = TitleGenerationFailure::from_pipeline_reason("route_probe_timeout");
        assert!(unmapped.diagnostic().ends_with(": route_probe_timeout"));
        assert_eq!(
            TitleGenerationFailure::from_pipeline_reason("Bearer sk-live secret detail"),
            TitleGenerationFailure::Unrecognized(None)
        );
    }

    /// The stale-harn failure: an older harn could not compile title-gen and
    /// answered with a Harn error event, not a title-gen reason. Its code is
    /// what the diagnostic must name.
    #[test]
    fn a_harn_error_event_is_named_by_its_code() {
        let value = json!({
            "event_type": "error",
            "error": {"code": "compile_error", "message": "call target `pick` is not defined"}
        });
        let failure = TitleGenerationFailure::from_pipeline_value(&value);
        assert_eq!(
            failure,
            TitleGenerationFailure::Unrecognized(Some("compile_error".to_string()))
        );
        assert!(!failure.diagnostic().contains("pick"));
    }

    /// title-gen's `TitleFailureReason` type is the one list of reasons. A
    /// member this host does not map by name fails here.
    #[test]
    fn every_pipeline_failure_reason_has_a_host_mapping() {
        let source = include_str!(
            "../../../../Sources/BurinCore/Resources/pipelines/oneshot/title-gen.harn"
        );
        let start = source
            .find("pub type TitleFailureReason =")
            .expect("title-gen declares TitleFailureReason");
        let declaration = &source[start..];
        let end = declaration
            .find("\n\n")
            .expect("the declaration ends at a blank line");
        let reasons: Vec<&str> = declaration[..end].split('"').skip(1).step_by(2).collect();
        assert!(reasons.len() >= 5, "parsed {reasons:?}");
        for reason in reasons {
            assert!(
                !matches!(
                    TitleGenerationFailure::from_pipeline_reason(reason),
                    TitleGenerationFailure::Unrecognized(_)
                ),
                "title-gen reason {reason:?} has no host mapping"
            );
        }
    }

    #[test]
    fn every_retired_placeholder_still_reads_as_unnamed() {
        // A session saved by an older build carries one of these. Reading it as
        // a real name would leave it permanently unnamed, because the namer
        // only replaces placeholders.
        for spelling in ["New chat", "new conversation", "Chat", "UNTITLED", "  "] {
            assert!(is_unnamed(spelling), "{spelling:?} must read as unnamed");
        }
        assert!(!is_unnamed("Retry budget for flaky uploads"));
        assert!(!is_unnamed("Chat export bug"));
    }

    #[test]
    fn generated_names_are_redacted_before_storage() {
        // Session names are metadata, so the store's event redaction never sees
        // them. If this stops holding, a name silently becomes a credential
        // leak in the picker.
        let raw = "Fix auth with sk-ant-api03-AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHHIIIIJJJJKKKKLLLL";
        let named = normalize_generated_title(raw).expect("a name survives");
        assert!(
            !named.contains("sk-ant-api03-AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHHIIIIJJJJKKKKLLLL"),
            "the secret must not reach storage; got {named:?}"
        );
    }

    #[test]
    fn normalization_collapses_whitespace_and_caps_length() {
        assert_eq!(
            normalize_generated_title("  Retry   budget\nfor uploads "),
            Some("Retry budget for uploads".to_string())
        );
        let long = "word ".repeat(60);
        let capped = normalize_generated_title(&long).expect("a name survives");
        // Capping can land mid-gap, and the trailing space is then trimmed, so
        // the cap is a ceiling rather than an exact length.
        assert!(
            capped.chars().count() <= MAX_TITLE_CHARS,
            "a long name is capped; got {} chars",
            capped.chars().count()
        );
        assert!(
            capped.chars().count() > MAX_TITLE_CHARS - 6,
            "and not over-trimmed"
        );
    }

    #[test]
    fn a_model_that_echoes_a_placeholder_writes_nothing() {
        // Replacing "New conversation" with "New chat" is churn, not a name.
        assert_eq!(normalize_generated_title("New chat"), None);
        assert_eq!(normalize_generated_title("   "), None);
    }

    #[test]
    fn modes_that_do_not_generate_never_reach_the_pipeline() {
        use crate::session_title_config::SessionTitleMode;
        for mode in [SessionTitleMode::Off, SessionTitleMode::Instant] {
            let config = SessionTitleConfig {
                mode,
                model: "auto".to_string(),
            };
            // A non-existent project root would make a real pipeline run fail
            // slowly; returning None before that proves the gate is checked
            // first, not merely that the call failed.
            assert_eq!(
                generate_title(
                    "/nonexistent",
                    "s1",
                    "Fix the upload test",
                    None,
                    &config,
                    None,
                    None
                ),
                Ok(None),
                "{mode:?} must not run the namer"
            );
        }
    }

    #[test]
    fn a_blank_opening_message_is_not_worth_a_model_call() {
        let config = SessionTitleConfig::default();
        assert_eq!(
            generate_title("/nonexistent", "s1", "   ", None, &config, None, None),
            Ok(None)
        );
    }

    #[test]
    fn siblings_exclude_self_placeholders_and_duplicates() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        for (id, title) in [
            ("s1", "Auth token refresh"),
            ("s2", "New conversation"),
            ("s3", "auth token refresh"),
            ("s4", "Sessions picker jargon"),
        ] {
            crate::conversation_store::persist_interactive_session_open(
                &project,
                &crate::conversation_store::InteractiveConversationSeed {
                    session_id: id,
                    parent_session_id: None,
                    title: Some(title),
                    provider: "test",
                    model: "test",
                    source: "burin-tui",
                },
            )
            .expect("seed");
        }
        let names = sibling_titles(&project, "s4");
        assert!(
            names
                .iter()
                .any(|name| name.eq_ignore_ascii_case("auth token refresh")),
            "a real sibling name is shown; got {names:?}"
        );
        assert!(
            !names.iter().any(|name| name == "New conversation"),
            "a placeholder is not a taken name; got {names:?}"
        );
        assert!(
            !names.iter().any(|name| name == "Sessions picker jargon"),
            "the session naming itself is not its own sibling; got {names:?}"
        );
        assert_eq!(
            names
                .iter()
                .filter(|name| name.eq_ignore_ascii_case("auth token refresh"))
                .count(),
            1,
            "a name taken twice is shown once; got {names:?}"
        );
    }
}
