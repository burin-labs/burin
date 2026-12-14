// ---- mutation ---------------------------------------------------------------

use burin_tui_util::mutation_receipt;

/// The subsystem name this store records under. One value, so an auditor
/// filtering the mutation ledger sees every policy write together.
const RECEIPT_SUBSYSTEM: &str = "permission-policy";

/// What a policy write *means*, independent of which store function performed
/// it.
///
/// `approvals revoke` and `permissions remove` both land in
/// [`remove_policy_rule`], and revoking a remembered security approval is not
/// the same event as deleting a rule the user typed. The ledger must not
/// flatten them together, so the caller names the event and the store records
/// the name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PolicyMutation {
    /// `permissions add`.
    RuleAdd,
    /// `permissions remove`.
    RuleRemove,
    /// An approval remembered from the interactive tool-call flow.
    ApprovalRemember,
    /// `approvals revoke`.
    ApprovalRevoke,
    /// A whole-layer replacement, e.g. `permissions import-opencode`.
    LayerImport,
    /// `permissions add-read-root`.
    ExternalRootAdd,
    /// `permissions remove-read-root`.
    ExternalRootRemove,
}

impl PolicyMutation {
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            PolicyMutation::RuleAdd => "rule.add",
            PolicyMutation::RuleRemove => "rule.remove",
            PolicyMutation::ApprovalRemember => "approval.remember",
            PolicyMutation::ApprovalRevoke => "approval.revoke",
            PolicyMutation::LayerImport => "layer.import",
            PolicyMutation::ExternalRootAdd => "external_root.add",
            PolicyMutation::ExternalRootRemove => "external_root.remove",
        }
    }

    fn target_kind(self) -> &'static str {
        match self {
            PolicyMutation::LayerImport => "policy-document",
            PolicyMutation::ExternalRootAdd | PolicyMutation::ExternalRootRemove => {
                "policy-external-root"
            }
            _ => "policy-rule",
        }
    }
}

/// Refuse a caller that is not admitted to `layer` at all.
///
/// Workspace trust is an authorization gate on the whole layer, checked before
/// the receipt rather than inside it: an untrusted workspace was never opened,
/// so there is nothing about it to record — and recording anyway would
/// materialize a `.burin/` in a project whose command just failed, which is
/// the same "a read-only-looking command left an artifact behind" defect
/// #6472 measured elsewhere. A refusal from *inside* the layer, such as a
/// `managed` document, is recorded: that store was opened, and the `.burin/`
/// holding it already exists.
fn admit_to_layer(
    project_root: &str,
    layer: Layer,
    explicit_trust: Option<TrustLevel>,
) -> Result<()> {
    if layer == Layer::Workspace
        && effective_workspace_trust(project_root, explicit_trust) != TrustLevel::Trusted
    {
        return Err(PolicyStoreError::WorkspaceUntrusted.into());
    }
    Ok(())
}

/// Run a policy write under a mutation receipt.
///
/// Every durable write to a policy document goes through here, so enrolling a
/// new policy command is a matter of naming its [`PolicyMutation`] rather than
/// remembering to record it. Validation runs *inside* the receipt too: a
/// refused edit to a managed layer is an attempted privileged mutation, and
/// leaving it unrecorded would reintroduce the gap in miniature.
fn record_policy_write<T>(
    project_root: &str,
    layer: Layer,
    mutation: PolicyMutation,
    target_id: &str,
    write: impl FnOnce(&Path) -> Result<T>,
) -> Result<T> {
    let path = path_for_layer(project_root, layer);
    record_policy_write_at(
        PolicyWriteTarget {
            project_root,
            layer,
            path: &path,
        },
        mutation,
        target_id,
        write,
    )
}

pub fn add_policy_rule(
    project_root: &str,
    layer: Layer,
    rule: Rule,
    now_iso: &str,
    explicit_trust: Option<TrustLevel>,
    mutation: PolicyMutation,
) -> Result<PolicyDocument> {
    let path = path_for_layer(project_root, layer);
    add_policy_rule_at(
        PolicyWriteTarget {
            project_root,
            layer,
            path: &path,
        },
        rule,
        now_iso,
        explicit_trust,
        mutation,
    )
}

pub fn add_policy_rule_at(
    target: PolicyWriteTarget<'_>,
    rule: Rule,
    now_iso: &str,
    explicit_trust: Option<TrustLevel>,
    mutation: PolicyMutation,
) -> Result<PolicyDocument> {
    admit_to_layer(target.project_root, target.layer, explicit_trust)?;
    let layer = target.layer;
    let target_id = rule.id.clone();
    record_policy_write_at(target, mutation, &target_id, move |path| {
        if layer == Layer::Workspace && rule.action == Action::Allow {
            return Err(PolicyStoreError::WorkspaceAllowUnsupported.into());
        }
        let mut doc = load_policy_document(path).into_document()?;
        ensure_writable(&doc, layer)?;
        let previous_created = doc
            .rules
            .iter()
            .find(|candidate| candidate.id == rule.id)
            .and_then(|candidate| candidate.created_at.clone());
        let mut stamped = rule.clone();
        stamped.created_at = stamped
            .created_at
            .or(previous_created)
            .or_else(|| Some(now_iso.to_string()));
        doc.rules.retain(|candidate| candidate.id != rule.id);
        doc.rules.push(normalize_rule(&stamped.to_json()));
        save_policy_document(path, &doc)?;
        Ok(doc)
    })
}

pub fn remove_policy_rule(
    project_root: &str,
    layer: Layer,
    id: &str,
    explicit_trust: Option<TrustLevel>,
    mutation: PolicyMutation,
) -> Result<PolicyDocument> {
    let path = path_for_layer(project_root, layer);
    remove_policy_rule_at(
        PolicyWriteTarget {
            project_root,
            layer,
            path: &path,
        },
        id,
        explicit_trust,
        mutation,
    )
    .map(|(document, _)| document)
}

pub fn remove_policy_rule_at(
    target: PolicyWriteTarget<'_>,
    id: &str,
    explicit_trust: Option<TrustLevel>,
    mutation: PolicyMutation,
) -> Result<(PolicyDocument, bool)> {
    admit_to_layer(target.project_root, target.layer, explicit_trust)?;
    let layer = target.layer;
    record_policy_write_at(target, mutation, id, |path| {
        let mut doc = load_policy_document(path).into_document()?;
        ensure_writable(&doc, layer)?;
        let before = doc.rules.len();
        doc.rules.retain(|rule| rule.id != id);
        let removed = before != doc.rules.len();
        save_policy_document(path, &doc)?;
        Ok((doc, removed))
    })
}

/// Intentionally replace a whole policy layer under its document transaction.
///
/// Admission is checked here, not left to the caller, for the same reason the
/// receipt is: this is the whole-layer write, so a caller that forgot the gate
/// would hand the widest blast radius in the store to an untrusted workspace
/// (#6504). Every entry point that persists a layer now carries the same
/// opening line as [`add_policy_rule`] and [`remove_policy_rule`].
pub fn replace_policy_document(
    project_root: &str,
    layer: Layer,
    doc: &PolicyDocument,
    explicit_trust: Option<TrustLevel>,
    mutation: PolicyMutation,
) -> Result<()> {
    admit_to_layer(project_root, layer, explicit_trust)?;
    record_policy_write(project_root, layer, mutation, layer.as_str(), |path| {
        let current = load_policy_document(path).into_document()?;
        ensure_writable(&current, layer)?;
        save_policy_document(path, doc)
    })
}

/// Declare `root` as a read-only external root in the user policy.
///
/// The caller hands in an already canonical, validated directory. This is the
/// store half: load the typed document, add the one entry, write it back under
/// a receipt. Every other field round-trips through the same typed load and
/// save every policy command uses; the loader refuses a document carrying a
/// field it does not know, so there is no unknown field to drop.
///
/// Only the user layer. A workspace document cannot hold a root the session
/// honors (the trust filter strips it), so writing one there would record a
/// grant that silently grants nothing.
pub fn add_external_root(project_root: &str, root: &str) -> Result<PolicyDocument> {
    let layer = Layer::User;
    record_policy_write(
        project_root,
        layer,
        PolicyMutation::ExternalRootAdd,
        root,
        |path| {
            let mut doc = load_policy_document(path).into_document()?;
            ensure_writable(&doc, layer)?;
            let mut roots = doc.external_roots.take().unwrap_or_default();
            if !roots.iter().any(|existing| existing == root) {
                roots.push(root.to_string());
            }
            doc.external_roots = Some(roots);
            save_policy_document(path, &doc)?;
            Ok(doc)
        },
    )
}

/// Remove `root` from the user policy's external roots. Returns whether it
/// was declared.
pub fn remove_external_root(project_root: &str, root: &str) -> Result<(PolicyDocument, bool)> {
    let layer = Layer::User;
    record_policy_write(
        project_root,
        layer,
        PolicyMutation::ExternalRootRemove,
        root,
        |path| {
            let mut doc = load_policy_document(path).into_document()?;
            ensure_writable(&doc, layer)?;
            let mut roots = doc.external_roots.take().unwrap_or_default();
            let before = roots.len();
            roots.retain(|existing| existing != root);
            let removed = roots.len() != before;
            doc.external_roots = (!roots.is_empty()).then_some(roots);
            save_policy_document(path, &doc)?;
            Ok((doc, removed))
        },
    )
}

fn ensure_writable(doc: &PolicyDocument, layer: Layer) -> Result<()> {
    if doc.locked == Some(true) || doc.managed == Some(true) {
        return Err(PolicyStoreError::ManagedPolicy { layer }.into());
    }
    Ok(())
}

// ---- approval memory --------------------------------------------------------

pub fn is_user_saved_rule(rule: &Rule) -> bool {
    matches!(
        rule.source.as_deref(),
        Some("burin-approval-memory") | Some("tui-command")
    )
}

pub fn list_approval_memory_rules(
    project_root: &str,
    explicit_trust: Option<TrustLevel>,
) -> Result<Vec<ApprovalMemoryEntry>> {
    list_approval_memory_rules_from_paths(
        project_root,
        explicit_trust,
        &PolicyFilePaths::from_host(),
    )
}

pub fn list_approval_memory_rules_from_paths(
    project_root: &str,
    explicit_trust: Option<TrustLevel>,
    paths: &PolicyFilePaths,
) -> Result<Vec<ApprovalMemoryEntry>> {
    let (user, workspace) = load_layered_policies_from_paths(project_root, explicit_trust, paths)?;
    let mut entries: Vec<ApprovalMemoryEntry> = Vec::new();
    for (layer, doc) in [(Layer::User, &user), (Layer::Workspace, &workspace)] {
        let path = match layer {
            Layer::User => paths.user_policy.clone(),
            Layer::Workspace => workspace_policy_path(project_root),
        };
        for rule in &doc.rules {
            if is_user_saved_rule(rule) {
                entries.push(ApprovalMemoryEntry {
                    rule: rule.clone(),
                    layer,
                    path: path.clone(),
                });
            }
        }
    }
    entries.sort_by(|left, right| {
        let left_stamp = left.rule.created_at.clone().unwrap_or_default();
        let right_stamp = right.rule.created_at.clone().unwrap_or_default();
        if left_stamp != right_stamp {
            return left_stamp.cmp(&right_stamp);
        }
        left.rule.id.cmp(&right.rule.id)
    });
    Ok(entries)
}

pub fn find_approval_memory_rule(
    project_root: &str,
    id: &str,
    explicit_trust: Option<TrustLevel>,
) -> Result<Option<ApprovalMemoryEntry>> {
    Ok(list_approval_memory_rules(project_root, explicit_trust)?
        .into_iter()
        .find(|entry| entry.rule.id == id))
}

pub fn revoke_approval_memory_rule(
    project_root: &str,
    id: &str,
    explicit_trust: Option<TrustLevel>,
) -> Result<Option<ApprovalMemoryEntry>> {
    let Some(entry) = find_approval_memory_rule(project_root, id, explicit_trust)? else {
        return Ok(None);
    };
    remove_policy_rule(
        project_root,
        entry.layer,
        id,
        explicit_trust,
        PolicyMutation::ApprovalRevoke,
    )?;
    Ok(Some(entry))
}

// ---- summary / formatting ---------------------------------------------------

pub fn policy_summary(doc: &PolicyDocument) -> Vec<String> {
    if doc.rules.is_empty() {
        return vec!["No permission rules configured.".to_string()];
    }
    doc.rules
        .iter()
        .map(|rule| {
            let predicate = rule.r#match.format();
            let reason = rule
                .reason
                .as_ref()
                .map(|r| format!(" - {r}"))
                .unwrap_or_default();
            format!("{}: {} {predicate}{reason}", rule.id, rule.action.as_str())
        })
        .collect()
}

pub fn format_rule_match(r#match: &RuleMatch) -> String {
    r#match.format()
}

// ---- add-arg parsing --------------------------------------------------------

/// The parsed `permissions add` argument vector.
#[derive(Debug, Clone)]
pub struct ParsedAddArgs {
    pub action: Option<Action>,
    pub layer: Layer,
    pub reason: Option<String>,
    pub id: Option<String>,
    pub r#match: RuleMatch,
}

pub fn parse_add_args(args: &[String]) -> ParsedAddArgs {
    let action = args.first().and_then(|a| Action::parse(a));
    let mut parsed = ParsedAddArgs {
        action,
        layer: if action == Some(Action::Allow) {
            Layer::User
        } else {
            Layer::Workspace
        },
        reason: None,
        id: None,
        r#match: RuleMatch::default(),
    };
    let mut index = if action.is_some() { 1 } else { 0 };
    while index < args.len() {
        let arg = args[index].as_str();
        let value = args.get(index + 1).cloned().unwrap_or_default();
        let mut matched = true;
        match arg {
            "--layer" => {
                parsed.layer = if value == "user" {
                    Layer::User
                } else {
                    Layer::Workspace
                };
            }
            "--id" => parsed.id = Some(value.clone()),
            "--reason" => parsed.reason = Some(value.clone()),
            "--tool" => parsed.r#match.set("tool", MatchValue::One(value.clone())),
            "--tool-kind" => parsed
                .r#match
                .set("tool_kind", MatchValue::One(value.clone())),
            "--side-effect" => parsed
                .r#match
                .set("side_effect", MatchValue::One(value.clone())),
            "--path" => parsed.r#match.set("path", MatchValue::One(value.clone())),
            "--command" => parsed
                .r#match
                .set("command", MatchValue::One(value.clone())),
            "--url" => parsed.r#match.set("url", MatchValue::One(value.clone())),
            "--domain" => parsed.r#match.set("domain", MatchValue::One(value.clone())),
            "--mcp-server" => parsed
                .r#match
                .set("mcp_server", MatchValue::One(value.clone())),
            "--mcp-tool" => parsed
                .r#match
                .set("mcp_tool", MatchValue::One(value.clone())),
            "--env-mode" => parsed
                .r#match
                .set("env_mode", MatchValue::One(value.clone())),
            _ => matched = false,
        }
        index += if matched { 2 } else { 1 };
    }
    parsed
}
