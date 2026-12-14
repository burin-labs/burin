//! Persisted provenance projected into Harn's approval authority.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApprovalRuleAuthority {
    pub source: String,
    pub literal_identity: bool,
}

/// A remembered invocation is literal; a terminal pattern is explicit user
/// consent to that pattern. Unknown provenance retains authored-policy rank.
pub fn approval_rule_authority(source: Option<String>) -> ApprovalRuleAuthority {
    let (source, literal_identity) = match source.as_deref() {
        Some("burin-approval-memory") => ("user", true),
        Some("tui-command") => ("user", false),
        Some("burin-approval-mode") => ("mode", false),
        _ => ("policy", false),
    };
    ApprovalRuleAuthority {
        source: source.into(),
        literal_identity,
    }
}
