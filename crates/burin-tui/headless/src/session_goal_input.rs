//! The operator's declared session goal, as typed pipeline input.
//!
//! A headless run has three things an operator may state up front: what the run
//! is for (the objective), what "done" means in prose (the acceptance note), and
//! the command that decides green (the verifier). Before this module those
//! arrived — when they arrived at all — as the `BURIN_VERIFY_COMMAND` env var
//! plus an implicit "the objective is whatever the task text said". This module
//! is the one owner that turns whatever the CLI collected into the typed keys
//! the Harn pipelines already read, so the agent turn and the preflight
//! pipeline cannot disagree about the contract for the same run.
//!
//! The deliberate non-goal: nothing here decides what the goal *means*. It does
//! not infer a verifier, does not rank candidates, and does not enforce a
//! budget. Harn's `lib/runtime/headless-verify-seed.harn` owns persistence
//! (including scanner inference when no explicit value is supplied) and
//! `lib/agent/session_goal.harn` owns the stored goal's shape.

use burin_tui_engine::{LinkNotRequiredReason, LinkRequirement};
use serde_json::{Map, Value};

/// Pipeline-input key for an explicitly declared verifier command. It is the
/// canonical spelling in `DECLARED_VERIFY_COMMAND_INPUT_KEYS`
/// (`pipelines/lib/runtime/verify-command.harn`).
pub const VERIFY_COMMAND_KEY: &str = "verify_command";

/// Pipeline-input key for the operator-declared session-goal objective, read by
/// `declared_session_goal_objective` in `pipelines/lib/agent/session_goal.harn`.
pub const GOAL_OBJECTIVE_KEY: &str = "session_goal_objective";

/// Pipeline-input key for the operator-declared acceptance note, read by
/// `declared_session_goal_acceptance` in `pipelines/lib/agent/session_goal.harn`.
pub const GOAL_ACCEPTANCE_KEY: &str = "session_goal_acceptance";

/// Pipeline-input key for an explicit declaration that this run must produce
/// an executable.
///
/// A contract that declares it wins over the shape of the verify command, so a
/// run whose verifier this host does not recognise can still say what it needs.
pub const NEEDS_LINK_KEY: &str = "needs_link";

/// Read the link decision back out of the overlay this module wrote it into.
///
/// Lives here because the key names and their encoding are this module's, so
/// the side that writes them is the side that reads them. A consumer that
/// decoded the three keys itself would be a second owner of the encoding
/// (#9079).
pub fn link_requirement_from_overlay(
    overlay: &serde_json::Map<String, serde_json::Value>,
) -> burin_tui_engine::LinkRequirement {
    burin_tui_engine::LinkRequirement::from_overlay(
        overlay
            .get(NEEDS_LINK_KEY)
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false),
        overlay
            .get(NEEDS_LINK_REASON_KEY)
            .and_then(serde_json::Value::as_str),
        overlay
            .get(NEEDS_LINK_VERIFIER_KEY)
            .and_then(serde_json::Value::as_str),
    )
}

/// Why this run needs no executable, when it does not. One of the reasons
/// [`LinkNotRequiredReason`] names, so the receipt can say which.
pub const NEEDS_LINK_REASON_KEY: &str = "needs_link_reason";

/// The verifier's first token, carried only when it was not recognised.
pub const NEEDS_LINK_VERIFIER_KEY: &str = "needs_link_verifier";

/// Legacy fallback for the verifier. Eval launchers and
/// `scripts/lib/preflight-harn-runtime.harn` still export it, so `--verify-command`
/// supersedes it rather than replacing it.
pub const VERIFY_COMMAND_ENV: &str = "BURIN_VERIFY_COMMAND";

/// Host-only pipeline-input key carrying an exact verifier binding from the
/// active prepared-run lease. It is inserted after ambient/persisted overlays
/// are merged, so callers cannot mint or replay it.
pub const VERIFIER_AUTHORITY_KEY: &str = "verifier_authority";

/// The launch-scoped facts that bind a declared verifier to one prepared run.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PreparedVerifierAuthority {
    pub intent_id: String,
    pub lease_fingerprint: String,
    pub plan_fingerprint: String,
    pub workspace_root: String,
    /// The effective Harn confinement profile minted on this authority.
    /// Names come from `spec/sandbox-profile-mapping.toml`; `run-trust.harn`
    /// admits only the generated projection of that registry.
    pub sandbox_profile: String,
}

/// Replace any caller-supplied verifier authority with the active lease's
/// exact command/root binding. With no declared verifier, remove the key: an
/// old launch record must never survive into a scanner-inferred verifier.
/// Harn projects these path-bearing facts before validating a replay's binding.
pub(crate) fn bind_prepared_verifier_authority(
    overlay: &mut Map<String, Value>,
    authority: &PreparedVerifierAuthority,
) {
    overlay.remove(VERIFIER_AUTHORITY_KEY);
    let Some(command) = overlay
        .get(VERIFY_COMMAND_KEY)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|command| !command.is_empty())
    else {
        return;
    };
    overlay.insert(
        VERIFIER_AUTHORITY_KEY.to_string(),
        // Harn's run-trust validator supplies its own schema version.
        serde_json::json!({
            "source": "prepared_headless_run",
            "intent_id": authority.intent_id,
            "lease_fingerprint": authority.lease_fingerprint,
            "plan_fingerprint": authority.plan_fingerprint,
            "sandbox_profile": authority.sandbox_profile,
            "workspace_root": authority.workspace_root,
            "command": command,
        }),
    );
}

/// What the operator declared about this run's goal, normalized once.
///
/// Absent fields mean "not declared" and must not be serialized as empty
/// strings: an empty `verify_command` in pipeline input reads to Harn as an
/// explicit declaration that beats scanner inference.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SessionGoalInput {
    verify_command: Option<String>,
    objective: Option<String>,
    acceptance: Option<String>,
    /// An explicit declaration, when the contract made one. `None` means the
    /// answer comes from the verify command's shape instead.
    needs_link: Option<bool>,
}

/// Whether a verify command will make the toolchain link an executable.
///
/// The ONE place this is derived. Consumers read the typed field and never
/// re-derive it, because two owners of one decision disagree eventually
/// (#9079).
///
/// Deliberately a recognition list rather than a guess, and deliberately
/// answering `false` for a command it does not recognise. The link probe this
/// feeds is not free, and the compile probe's unconditional budget only holds
/// because this one is conditional. The cost of the choice is real and is
/// stated rather than hidden: an unrecognised verifier that does link gets no
/// probe, and the receipt says `not_required`, which is "nobody asked" rather
/// than "this run can link".
///
/// `cargo check`, `clippy` and `fmt` are the cases that matter most to get
/// right, because they are the common verifiers that never reach a linker and
/// would otherwise pay for a probe on every run.
fn classify_verify_command(command: &str) -> VerifierShape {
    let lowered = command.to_ascii_lowercase();
    // A cargo subcommand that stops at type checking never links, whatever
    // else is on the line.
    for non_linking in ["cargo check", "cargo clippy", "cargo fmt", "cargo doc"] {
        if lowered.contains(non_linking) {
            return VerifierShape::DoesNotLink;
        }
    }
    for linking in [
        "cargo build",
        "cargo run",
        "cargo test",
        "cargo bench",
        "cargo install",
        "cargo nextest",
        "go build",
        "go test",
        "swift build",
        "swift test",
        "make ",
        "cmake",
        "ninja",
    ] {
        if lowered.contains(linking) {
            return VerifierShape::Links;
        }
    }
    VerifierShape::Unrecognised
}

/// What the recognition list made of a verifier. Three answers, not two: a
/// verifier nobody recognised is a different fact from one recognised as
/// never linking, and the receipt has to be able to say which.
enum VerifierShape {
    Links,
    DoesNotLink,
    Unrecognised,
}

/// The verifier's first token, so the receipt can name what it did not
/// recognise without carrying a whole command line, which can hold paths.
fn first_token(command: &str) -> String {
    command
        .split_whitespace()
        .next()
        .unwrap_or_default()
        .to_string()
}

/// Resolve the run's link decision on the merged overlay, which is the only
/// place that sees every channel it can arrive by.
///
/// Two channels exist and they are not interchangeable. A headless caller
/// declares through `--needs-link` or supplies a verifier through
/// `--verify-command`. An eval case declares through its catalog entry and
/// supplies its verifier through the pipeline-input overlay, never as a flag.
/// Resolving before the merge meant resolving from one channel and then
/// overwriting the other, which is how an eval run came to report
/// `no_verifier` while holding a real verifier (#9166).
///
/// Precedence: an explicit declaration from either channel wins, because a
/// declaration is a statement about the run rather than a guess about it.
/// Otherwise the merged verifier's shape decides, through the same recognition
/// list the flag path uses. Only with neither is the answer "nobody asked".
pub fn resolve_link_requirement_into(overlay: &mut Map<String, Value>) {
    let declared = overlay.get(NEEDS_LINK_KEY).and_then(Value::as_bool);
    let requirement = match declared {
        Some(true) => LinkRequirement::Required,
        Some(false) => LinkRequirement::NotRequired {
            reason: LinkNotRequiredReason::DeclaredFalse,
        },
        None => match overlay
            .get(VERIFY_COMMAND_KEY)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|command| !command.is_empty())
        {
            Some(command) => requirement_from_verifier(command),
            None => LinkRequirement::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            },
        },
    };
    let (needs_link, reason, verifier) = requirement.overlay_parts();
    overlay.insert(NEEDS_LINK_KEY.to_string(), Value::Bool(needs_link));
    overlay.insert(
        NEEDS_LINK_REASON_KEY.to_string(),
        Value::String(reason.to_string()),
    );
    match verifier {
        Some(verifier) => {
            overlay.insert(NEEDS_LINK_VERIFIER_KEY.to_string(), Value::String(verifier));
        }
        // A stale token from an earlier resolution would name a verifier this
        // decision did not consult.
        None => {
            overlay.remove(NEEDS_LINK_VERIFIER_KEY);
        }
    }
}

/// The verifier's shape as a requirement. One owner of the recognition list,
/// shared by the flag path and the merged-overlay path.
fn requirement_from_verifier(command: &str) -> LinkRequirement {
    match classify_verify_command(command) {
        VerifierShape::Links => LinkRequirement::Required,
        VerifierShape::DoesNotLink => LinkRequirement::NotRequired {
            reason: LinkNotRequiredReason::DerivedNonLinking,
        },
        VerifierShape::Unrecognised => LinkRequirement::NotRequired {
            reason: LinkNotRequiredReason::VerifierUnrecognised {
                verifier: first_token(command),
            },
        },
    }
}

impl SessionGoalInput {
    /// Whether this run must produce an executable.
    ///
    /// An explicit declaration wins; otherwise the verify command's shape
    /// decides. This is the field that threads into the build preflight, and
    /// it is computed here once rather than anywhere downstream.
    pub fn link_requirement(&self) -> LinkRequirement {
        if let Some(declared) = self.needs_link {
            return if declared {
                LinkRequirement::Required
            } else {
                LinkRequirement::NotRequired {
                    reason: LinkNotRequiredReason::DeclaredFalse,
                }
            };
        }
        let Some(command) = self.verify_command.as_deref() else {
            return LinkRequirement::NotRequired {
                reason: LinkNotRequiredReason::NoVerifier,
            };
        };
        requirement_from_verifier(command)
    }

    /// Whether this run must produce an executable, as a plain answer.
    pub fn needs_link(&self) -> bool {
        matches!(self.link_requirement(), LinkRequirement::Required)
    }

    /// Resolve the declared goal from CLI values, falling back to the legacy env
    /// var for the verifier only. A flag always wins over the environment.
    pub fn resolve(
        verify_command: Option<&str>,
        objective: Option<&str>,
        acceptance: Option<&str>,
        needs_link: Option<bool>,
    ) -> Self {
        let env_fallback = trimmed_env(VERIFY_COMMAND_ENV);
        Self::from_declared(
            trimmed(verify_command).or(env_fallback),
            trimmed(objective),
            trimmed(acceptance),
        )
        .with_declared_needs_link(needs_link)
    }

    /// Normalize already-trimmed declarations. Split out from [`Self::resolve`]
    /// so the shape rules are testable without touching process-global env,
    /// which every test in this crate shares.
    ///
    /// An acceptance note without an objective is dropped: acceptance describes
    /// one goal, and Harn stores it on the goal record the objective creates.
    /// Clap rejects that combination up front (`--goal-acceptance` requires
    /// `--goal`), so a drop here only happens for in-process callers.
    fn from_declared(
        verify_command: Option<String>,
        objective: Option<String>,
        acceptance: Option<String>,
    ) -> Self {
        Self {
            verify_command,
            acceptance: acceptance.filter(|_| objective.is_some()),
            objective,
            // Undeclared here. `from_declared` carries the CLI's declarations,
            // and an explicit link requirement arrives on the pipeline-input
            // overlay rather than as a flag.
            needs_link: None,
        }
    }

    /// Record an explicit declaration from the run's contract, which beats the
    /// verify command's shape.
    pub fn with_declared_needs_link(mut self, declared: Option<bool>) -> Self {
        self.needs_link = declared;
        self
    }

    /// Merge the declared goal into a pipeline-input overlay. Undeclared fields
    /// insert nothing, leaving Harn's own resolution in control.
    /// Whether this side holds anything the link decision can be resolved
    /// from: an explicit declaration, or a verifier of its own.
    ///
    /// Neither means the answer belongs to whoever else supplied one, not that
    /// the answer is "nobody asked".
    fn declares_link_requirement(&self) -> bool {
        self.needs_link.is_some() || self.verify_command.is_some()
    }

    pub fn insert_into(&self, overlay: &mut Map<String, Value>) {
        for (key, value) in [
            (VERIFY_COMMAND_KEY, &self.verify_command),
            (GOAL_OBJECTIVE_KEY, &self.objective),
            (GOAL_ACCEPTANCE_KEY, &self.acceptance),
        ] {
            if let Some(value) = value {
                overlay.insert(key.to_string(), Value::String(value.clone()));
            }
        }
        // The RESOLVED answer, written only when this side has something to
        // resolve it FROM.
        //
        // Writing it unconditionally was wrong, and measurably so (#9166). The
        // eval launcher never passes `--verify-command`; it delivers the
        // verifier through the pipeline-input overlay instead. An
        // unconditional write here resolves to `no_verifier` from the absent
        // flag and then WINS the merge, discarding both the eval contract's
        // verifier and any declaration it made. `no_verifier` then reads as a
        // measurement while recording only which channel the verifier took.
        //
        // Silence here is not an absent decision. It hands the question to the
        // merge seam, which is the only place that sees both channels.
        if !self.declares_link_requirement() {
            return;
        }
        let (needs_link, reason, verifier) = self.link_requirement().overlay_parts();
        overlay.insert(NEEDS_LINK_KEY.to_string(), Value::Bool(needs_link));
        overlay.insert(
            NEEDS_LINK_REASON_KEY.to_string(),
            Value::String(reason.to_string()),
        );
        if let Some(verifier) = verifier {
            overlay.insert(NEEDS_LINK_VERIFIER_KEY.to_string(), Value::String(verifier));
        }
    }
}

fn trimmed(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn trimmed_env(name: &str) -> Option<String> {
    trimmed(std::env::var(name).ok().as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn overlay_of(
        verify_command: Option<&str>,
        objective: Option<&str>,
        acceptance: Option<&str>,
    ) -> Map<String, Value> {
        let mut overlay = Map::new();
        SessionGoalInput::from_declared(
            trimmed(verify_command),
            trimmed(objective),
            trimmed(acceptance),
        )
        .insert_into(&mut overlay);
        overlay
    }

    #[test]
    fn undeclared_goal_injects_nothing() {
        assert!(
            overlay_of(None, None, None).is_empty(),
            "an undeclared goal must inject nothing"
        );
    }

    #[test]
    fn blank_flag_values_are_not_declarations() {
        assert!(
            overlay_of(Some("   "), Some(""), Some("\t")).is_empty(),
            "whitespace-only flags must not read as an explicit declaration"
        );
    }

    /// The link keys follow the same rule as the goal keys, and this is the
    /// case that #9166 broke: an eval run declares neither flag, so a written
    /// answer here would win the merge and discard the eval contract's.
    #[test]
    fn a_goal_with_no_verifier_and_no_declaration_writes_no_link_keys() {
        let overlay = overlay_of(None, Some("ship it"), None);

        assert!(overlay.contains_key(GOAL_OBJECTIVE_KEY));
        assert!(
            !overlay.contains_key(NEEDS_LINK_KEY) && !overlay.contains_key(NEEDS_LINK_REASON_KEY),
            "nothing to resolve from must stay silent, not claim no_verifier"
        );
    }

    #[test]
    fn acceptance_without_an_objective_is_dropped() {
        assert!(
            !overlay_of(None, None, Some("all tests green")).contains_key(GOAL_ACCEPTANCE_KEY),
            "acceptance belongs to a goal; it cannot stand alone"
        );
    }

    #[test]
    fn declared_goal_projects_every_typed_key() {
        let overlay = overlay_of(
            Some(" make test "),
            Some(" Ship the parser "),
            Some(" no new clippy warnings "),
        );

        assert_eq!(overlay[VERIFY_COMMAND_KEY], serde_json::json!("make test"));
        assert_eq!(
            overlay[GOAL_OBJECTIVE_KEY],
            serde_json::json!("Ship the parser")
        );
        assert_eq!(
            overlay[GOAL_ACCEPTANCE_KEY],
            serde_json::json!("no new clippy warnings")
        );
    }

    #[test]
    fn prepared_run_replaces_replayed_authority_with_exact_launch_binding() {
        let mut overlay = Map::from_iter([
            (
                VERIFY_COMMAND_KEY.to_string(),
                Value::String("make test".into()),
            ),
            (
                VERIFIER_AUTHORITY_KEY.to_string(),
                serde_json::json!({"intent_id": "stale", "command_sha256": "sha256:stale"}),
            ),
        ]);
        bind_prepared_verifier_authority(
            &mut overlay,
            &PreparedVerifierAuthority {
                intent_id: "headless-fresh".into(),
                lease_fingerprint: "blake3:fresh-lease".into(),
                plan_fingerprint: "blake3:fresh-plan".into(),
                workspace_root: "/workspace".into(),
                sandbox_profile: "os_hardened".to_string(),
            },
        );
        let binding = &overlay[VERIFIER_AUTHORITY_KEY];
        assert!(binding.get("schema").is_none());
        assert_eq!(binding["intent_id"], "headless-fresh");
        assert_eq!(binding["lease_fingerprint"], "blake3:fresh-lease");
        assert_eq!(binding["command"], "make test");
        assert_eq!(binding["workspace_root"], "/workspace");
    }

    #[test]
    fn absent_declared_verifier_cannot_replay_an_old_authority() {
        let mut overlay = Map::from_iter([(
            VERIFIER_AUTHORITY_KEY.to_string(),
            serde_json::json!({"intent_id": "stale"}),
        )]);
        bind_prepared_verifier_authority(
            &mut overlay,
            &PreparedVerifierAuthority {
                intent_id: "headless-fresh".into(),
                lease_fingerprint: "blake3:fresh-lease".into(),
                plan_fingerprint: "blake3:fresh-plan".into(),
                workspace_root: "/workspace".into(),
                sandbox_profile: "os_hardened".to_string(),
            },
        );
        assert!(!overlay.contains_key(VERIFIER_AUTHORITY_KEY));
    }
}

#[cfg(test)]
mod needs_link_tests {
    use super::*;

    fn reason_of(goal: &SessionGoalInput) -> String {
        match goal.link_requirement() {
            LinkRequirement::Required => "required".to_string(),
            LinkRequirement::NotRequired { reason } => reason.as_str().to_string(),
        }
    }

    /// A contract that says what it needs beats what its verifier looks like,
    /// and the receipt says the declaration is why.
    #[test]
    fn an_explicit_declaration_beats_the_verify_commands_shape() {
        let declared_true = SessionGoalInput::from_declared(
            // A verifier the shape rule reads as non-linking, so agreement
            // between the two would prove nothing here.
            Some("cargo check --workspace".to_string()),
            None,
            None,
        )
        .with_declared_needs_link(Some(true));
        assert_eq!(reason_of(&declared_true), "required");

        let declared_false =
            SessionGoalInput::from_declared(Some("cargo build --release".to_string()), None, None)
                .with_declared_needs_link(Some(false));
        assert_eq!(
            reason_of(&declared_false),
            "declared_false",
            "an explicit false must be recorded as a declaration, not as a derivation"
        );
    }

    /// With nothing declared, the verifier's shape decides, and it has to
    /// decide all THREE ways. Two would leave the coverage gap folded into
    /// one of the others, which is what the reason exists to prevent.
    #[test]
    fn an_undeclared_requirement_comes_from_the_verify_command() {
        for linking in [
            "cargo build",
            "cargo test --workspace",
            "cargo nextest run",
            "swift build -c release",
            "go test ./...",
            "make all",
        ] {
            let goal = SessionGoalInput::from_declared(Some(linking.to_string()), None, None);
            assert_eq!(
                reason_of(&goal),
                "required",
                "`{linking}` reaches a linker and must be recognised as needing one"
            );
        }
        for non_linking in [
            "cargo check",
            "cargo clippy --all-targets",
            "cargo fmt --check",
        ] {
            let goal = SessionGoalInput::from_declared(Some(non_linking.to_string()), None, None);
            assert_eq!(
                reason_of(&goal),
                "derived_non_linking",
                "`{non_linking}` never reaches a linker and must not pay for a probe"
            );
        }
    }

    /// The gap, stated rather than hidden. A verifier on neither list is not
    /// the same fact as one recognised as non-linking, and the receipt names
    /// what it did not recognise.
    #[test]
    fn an_unrecognised_verifier_is_named_rather_than_folded_in() {
        let goal = SessionGoalInput::from_declared(
            Some("./tools/verify.sh --all".to_string()),
            None,
            None,
        );
        let LinkRequirement::NotRequired { reason } = goal.link_requirement() else {
            panic!("an unrecognised verifier must not be treated as needing a link");
        };
        assert_eq!(reason.as_str(), "verifier_unrecognised");
        assert_eq!(
            reason,
            LinkNotRequiredReason::VerifierUnrecognised {
                verifier: "./tools/verify.sh".to_string(),
            },
            "the receipt must name the verifier it did not recognise, and only its first token"
        );
    }

    /// No verifier and no declaration is its own reason. Neither "derived"
    /// nor "unrecognised" is true of a run that declared nothing at all.
    #[test]
    fn no_verify_command_is_its_own_reason() {
        assert_eq!(reason_of(&SessionGoalInput::default()), "no_verifier");
    }

    /// The overlay carries the RESOLVED decision, so a consumer reads it back
    /// rather than re-deriving it, and a round trip is lossless.
    #[test]
    fn the_overlay_round_trips_every_reason() {
        for goal in [
            SessionGoalInput::from_declared(Some("cargo build".to_string()), None, None),
            SessionGoalInput::from_declared(Some("cargo check".to_string()), None, None),
            SessionGoalInput::from_declared(Some("./verify.sh".to_string()), None, None),
            SessionGoalInput::default(),
            SessionGoalInput::default().with_declared_needs_link(Some(false)),
        ] {
            let mut overlay = Map::new();
            goal.insert_into(&mut overlay);
            let Some(needs_link) = overlay.get(NEEDS_LINK_KEY).and_then(Value::as_bool) else {
                // A goal holding neither a declaration nor a verifier writes
                // nothing, so the merge seam can see the other channel's
                // answer (#9166). Asserted rather than skipped: silence here
                // is the contract, not a gap in this loop.
                assert!(
                    !goal.declares_link_requirement(),
                    "a goal with something to resolve from must still write it"
                );
                assert!(!overlay.contains_key(NEEDS_LINK_REASON_KEY));
                continue;
            };
            let read_back = LinkRequirement::from_overlay(
                needs_link,
                overlay.get(NEEDS_LINK_REASON_KEY).and_then(Value::as_str),
                overlay.get(NEEDS_LINK_VERIFIER_KEY).and_then(Value::as_str),
            );
            assert_eq!(
                read_back,
                goal.link_requirement(),
                "the overlay lost part of the decision it was given"
            );
        }
    }
}
