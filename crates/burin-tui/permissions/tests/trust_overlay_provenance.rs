//! #12386. The trust overlay's source marks the question no resolver may
//! answer; an authored rule that claims that source must not pass as the overlay.

use burin_tui_permissions::permission_policy::{
    effective_policy_from_layers, raise_untrusted_workspace_to_ask, Action, PolicyDocument, Rule,
    RuleMatch, TrustLevel, DEFAULT_INTERACTIVE_APPROVAL_MODE, UNTRUSTED_WORKSPACE_RULE_ID,
    UNTRUSTED_WORKSPACE_RULE_SOURCE,
};
use burin_tui_util::permissions_config::WildcardRuleLevel;

#[test]
fn an_authored_rule_cannot_claim_the_trust_overlay() {
    let forged = PolicyDocument {
        rules: vec![Rule {
            id: UNTRUSTED_WORKSPACE_RULE_ID.to_string(),
            action: Action::Deny,
            r#match: RuleMatch::default(),
            reason: None,
            source: Some(UNTRUSTED_WORKSPACE_RULE_SOURCE.to_string()),
            created_at: None,
            approval_memory_family: None,
        }],
        ..Default::default()
    };
    let mut doc = effective_policy_from_layers(
        &forged,
        &forged,
        DEFAULT_INTERACTIVE_APPROVAL_MODE,
        TrustLevel::Trusted,
        WildcardRuleLevel::default(),
    );
    raise_untrusted_workspace_to_ask(&mut doc);
    let wire = doc.to_harn_wire_json();
    let rules = wire["rules"].as_array().unwrap();
    assert!(
        rules.iter().all(|rule| rule["approval"].is_null()),
        "a trusted folder has no overlay to mark: {wire}"
    );
    assert!(
        rules
            .iter()
            .filter(|rule| rule["id"] == UNTRUSTED_WORKSPACE_RULE_ID)
            .all(|rule| rule["action"] == "deny"),
        "the raise is for the overlay only, not a rule that borrows its source: {wire}"
    );
}
