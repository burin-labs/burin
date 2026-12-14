//! The session-open workspace-trust decision card.
//!
//! Workspace trust is keyed by exact path, so opening a git worktree of a
//! trusted checkout starts a read-only session. A banner alone left a founder
//! dogfood session on 2026-08-31 discovering that from a denied tool call
//! minutes into a turn. This asks the question up front instead.
//!
//! Client-originated like the spend stop card: the [`WORKSPACE_TRUST_REQUEST_ID`]
//! sentinel routes the answer locally, because there is no Harn waitpoint
//! behind it.
//!
//! The card's rule, copy, order and default come from the first-run contract in
//! `burin_host_core::first_run`, which the macOS IDE asks too; this module only
//! projects it onto an approval card.

use burin_host_core::first_run::{first_run_card, FirstRunCard, FirstRunFacts};

use crate::approval::{ApprovalOption, ApprovalRequest};

/// Sentinel `request_id` marking the card as client-originated.
pub const WORKSPACE_TRUST_REQUEST_ID: &str = "burin_workspace_trust";
/// Option id for granting trust.
pub const WORKSPACE_TRUST_GRANT: &str = "workspace_trust_grant";
/// Option id for continuing read-only.
pub const WORKSPACE_TRUST_DECLINE: &str = "workspace_trust_decline";

/// The index [`crate::approval::ApprovalState`] should start on for the
/// trust-only card: the read-only option, not the grant. A card that appears
/// unbidden at session open invites a reflexive Enter, and a reflexive Enter
/// must not be how a folder becomes writable.
pub const WORKSPACE_TRUST_DEFAULT_OPTION: usize = 1;

/// The trust-only card for `project_root`.
pub fn workspace_trust_request(project_root: &str) -> ApprovalRequest {
    let facts = FirstRunFacts {
        trust_pending: true,
        ..FirstRunFacts::default()
    };
    let card = first_run_card(facts).expect("pending trust always yields a card");
    approval_request(project_root, card)
}

/// The session-open card for these facts and the option it starts on, or
/// `None` when nothing is pending.
pub fn session_open_request(
    project_root: &str,
    facts: FirstRunFacts,
) -> Option<(ApprovalRequest, usize)> {
    let card = first_run_card(facts)?;
    let default = card
        .options
        .iter()
        .position(|option| option.id == WORKSPACE_TRUST_DECLINE)
        .unwrap_or(card.default_index as usize);
    Some((approval_request(project_root, card), default))
}

fn approval_request(project_root: &str, card: FirstRunCard) -> ApprovalRequest {
    let options = card
        .options
        .into_iter()
        .map(|option| {
            let built = if option.trust {
                ApprovalOption::approve(option.id.clone(), option.label)
            } else {
                ApprovalOption::deny(option.id.clone(), option.label)
            };
            // The trust-only card keeps its one-key answers; the combined
            // card's rows are chosen with the arrows.
            match option.id.as_str() {
                WORKSPACE_TRUST_GRANT => built.with_accelerator('y'),
                WORKSPACE_TRUST_DECLINE => built
                    .with_reason(burin_tui_util::localization::translate(
                        "Workspace left untrusted",
                    ))
                    .with_accelerator('n'),
                _ => built,
            }
        })
        .collect();
    ApprovalRequest {
        request_id: WORKSPACE_TRUST_REQUEST_ID.to_string(),
        tool_name: card.question,
        action_summary: project_root.to_string(),
        diff_preview: None,
        execution_context: Vec::new(),
        detail: Some(card.detail),
        options,
        locations: Vec::new(),
        tool_description: None,
        tool_schema_changed: false,
        risk_reason: None,
        workspace_trust_note: None,
    }
}

/// Option id for letting read-only `gh` commands use the person's login.
pub const GITHUB_LOGIN_ALLOW: &str = "github_login:allow";
/// Option id for keeping that login away from the agent.
pub const GITHUB_LOGIN_NOT_NOW: &str = "github_login:not_now";
/// The card starts on "Not now": a reflexive Enter must not share a login.
pub const GITHUB_LOGIN_DEFAULT_OPTION: usize = 1;

/// The one-time question about the person's GitHub CLI login. It shares the
/// session-open card's sentinel, which routes the answer locally: there is no
/// Harn waitpoint behind it either.
pub fn github_login_request() -> ApprovalRequest {
    use burin_tui_util::localization::translate;
    ApprovalRequest {
        request_id: WORKSPACE_TRUST_REQUEST_ID.to_string(),
        tool_name: translate("Let the agent use your GitHub login?").to_string(),
        action_summary: String::new(),
        diff_preview: None,
        execution_context: Vec::new(),
        detail: Some(
            translate(
                "Read-only gh commands, like listing issues, would use your gh login and can see your private repositories. Burin keeps it in memory and gives it to gh alone. Commands that change anything never get it.",
            )
            .to_string(),
        ),
        options: vec![
            ApprovalOption::approve(GITHUB_LOGIN_ALLOW, translate("Allow")).with_accelerator('y'),
            ApprovalOption::deny(GITHUB_LOGIN_NOT_NOW, translate("Not now")).with_accelerator('n'),
        ],
        locations: Vec::new(),
        tool_description: None,
        tool_schema_changed: false,
        risk_reason: None,
        workspace_trust_note: None,
    }
}

/// Frame title for the session-open card.
pub fn session_open_title(request: &ApprovalRequest) -> &'static str {
    if request.options.iter().any(|o| o.id == GITHUB_LOGIN_ALLOW) {
        return burin_tui_util::localization::translate("GitHub login");
    }
    if request
        .options
        .iter()
        .any(|o| o.id.starts_with("first_run:"))
    {
        burin_tui_util::localization::translate("Set up Burin")
    } else {
        burin_tui_util::localization::translate("Workspace trust")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The card must offer exactly one granting option, and must not start on
    /// it. A default that lands on "Trust this folder" would turn the Enter a
    /// user presses to dismiss an unexpected modal into a grant.
    #[test]
    fn the_card_defaults_to_the_read_only_option() {
        let request = workspace_trust_request("/tmp/example");
        let granting: Vec<&ApprovalOption> = request.options.iter().filter(|o| o.grants).collect();
        assert_eq!(granting.len(), 1);
        assert_eq!(granting[0].id, WORKSPACE_TRUST_GRANT);

        let default = &request.options[WORKSPACE_TRUST_DEFAULT_OPTION];
        assert!(
            !default.grants,
            "Enter on the default must not grant trust, got {}",
            default.label
        );
        assert_eq!(default.id, WORKSPACE_TRUST_DECLINE);
    }

    #[test]
    fn session_open_defaults_to_read_only_when_only_trust_is_pending() {
        let facts = FirstRunFacts {
            trust_pending: true,
            ..FirstRunFacts::default()
        };
        let (request, selected) = session_open_request("/tmp/example", facts).unwrap();
        assert_eq!(request.options[selected].id, WORKSPACE_TRUST_DECLINE);
    }

    /// The path is the load-bearing fact — trust is keyed by exact path, and
    /// the surprise is always which path the session actually opened.
    #[test]
    fn the_card_names_the_exact_path() {
        let request = workspace_trust_request("/tmp/worktrees/lane-a");
        assert_eq!(request.action_summary, "/tmp/worktrees/lane-a");
    }

    /// Both answers get a one-key accelerator, rendered as the `[Ctrl+Y]` /
    /// `[Ctrl+N]` badge. The modifier is required for every approval card so
    /// bare printable input stays composer text — here that also means a first
    /// prompt beginning with "yes" cannot grant trust by accident.
    #[test]
    fn both_options_carry_a_modified_accelerator() {
        let request = workspace_trust_request("/tmp/example");
        let accelerators: Vec<Option<char>> =
            request.options.iter().map(|o| o.accelerator).collect();
        assert_eq!(accelerators, vec![Some('y'), Some('n')]);
    }
}
