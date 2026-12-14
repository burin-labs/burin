use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};
use serde_json::{json, Map, Value};

use burin_tui_util::permissions_config::WildcardRuleLevel;

use crate::sha256::sha256_hex;

// ---- public types ----------------------------------------------------------

/// `allow` | `ask` | `deny`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Allow,
    Ask,
    Deny,
}

impl Action {
    pub fn as_str(self) -> &'static str {
        match self {
            Action::Allow => "allow",
            Action::Ask => "ask",
            Action::Deny => "deny",
        }
    }

    fn parse(value: &str) -> Option<Self> {
        match value {
            "allow" => Some(Action::Allow),
            "ask" => Some(Action::Ask),
            "deny" => Some(Action::Deny),
            _ => None,
        }
    }
}

/// `user` | `workspace`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Layer {
    User,
    Workspace,
}

impl Layer {
    pub fn as_str(self) -> &'static str {
        match self {
            Layer::User => "user",
            Layer::Workspace => "workspace",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "user" => Some(Layer::User),
            "workspace" => Some(Layer::Workspace),
            _ => None,
        }
    }
}

/// `auto` | `auto-edit` | `prompt` | `prompt-writes`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApprovalMode {
    Auto,
    /// Editing this workspace runs without asking; running commands, reaching
    /// the network, deleting, moving, and controlling the desktop still ask.
    ///
    /// The default for every surface that has a person present to answer
    /// ([`DEFAULT_INTERACTIVE_APPROVAL_MODE`]). Named the same word on both
    /// surfaces so the IDE tier, the TUI rung, and the persisted policy
    /// document all spell one tier.
    AutoEdit,
    Prompt,
    PromptWrites,
}

impl ApprovalMode {
    pub fn as_str(self) -> &'static str {
        match self {
            ApprovalMode::Auto => "auto",
            ApprovalMode::AutoEdit => "auto-edit",
            ApprovalMode::Prompt => "prompt",
            ApprovalMode::PromptWrites => "prompt-writes",
        }
    }

    pub fn parse(value: &str) -> ApprovalMode {
        match value {
            "prompt" => ApprovalMode::Prompt,
            "prompt-writes" => ApprovalMode::PromptWrites,
            "auto-edit" => ApprovalMode::AutoEdit,
            _ => ApprovalMode::Auto,
        }
    }
}

/// The one owner of the approval tier a surface starts in when a person is
/// present to answer a prompt: the interactive TUI and the macOS IDE.
///
/// Every interactive surface reads this constant rather than restating a
/// literal, and the cross-surface vocabulary fixture
/// (`Sources/BurinCore/Resources/approval-policy-vocabulary.fixture.json`)
/// carries the same id so the Swift side is held to it by a contract test
/// rather than by two independent literals staying in sync by luck.
///
/// Headless is deliberately NOT this value: with nobody to answer an `ask`,
/// its default is [`DEFAULT_HEADLESS_APPROVAL_RUNG`].
pub const DEFAULT_INTERACTIVE_APPROVAL_MODE: ApprovalMode = ApprovalMode::AutoEdit;

/// The `--approve` rung a headless run selects when the caller names none.
///
/// Unchanged by the interactive default flip, and stated here so the two
/// answers sit next to each other instead of in two crates.
pub const DEFAULT_HEADLESS_APPROVAL_RUNG: &str = "auto";

/// A scalar-or-list matcher field. Mirrors the TS `string | string[]`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MatchValue {
    One(String),
    Many(Vec<String>),
}

impl MatchValue {
    pub fn to_json(&self) -> Value {
        match self {
            MatchValue::One(value) => Value::String(value.clone()),
            MatchValue::Many(values) => {
                Value::Array(values.iter().cloned().map(Value::String).collect())
            }
        }
    }

    /// Canonical form for the stable rule id: arrays are sorted + bracketed.
    fn canonical(&self) -> String {
        match self {
            MatchValue::One(value) => value.clone(),
            MatchValue::Many(values) => {
                let mut sorted = values.clone();
                sorted.sort();
                format!("[{}]", sorted.join(","))
            }
        }
    }
}

/// The ordered set of matcher fields. Insertion order is preserved so the
/// serialized JSON keeps the order rules were authored in (matching the TS
/// object literal order).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RuleMatch {
    fields: Vec<(String, MatchField)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum MatchField {
    Patterns(MatchValue),
    RepeatCountGte(i64),
}

/// The recognized matcher keys, in the canonical authored order used by both
/// the parser and the normalizer.
/// Matcher keys that name *who* is being authorized, as opposed to where.
///
/// Mirrors `PermissionPolicyStore.identityMatchFields`. `extension_id` is in
/// the Swift set but not in [`MATCH_KEYS`]; it is kept here so the two sets stay
/// literally comparable if it is ever persisted by Burin.
const IDENTITY_MATCH_KEYS: &[&str] = &[
    "tool",
    "tool_kind",
    "command",
    "command_identity",
    "env_mode",
    "mcp_server",
    "mcp_tool",
    "method",
    "capability",
    "extension_id",
];

const MATCH_KEYS: &[&str] = &[
    "invocation_sha256",
    "tool",
    "tool_kind",
    "side_effect",
    "path",
    "command",
    "command_identity",
    "url",
    "domain",
    "method",
    "mcp_server",
    "mcp_tool",
    "agent",
    "persona",
    "mode",
    "env_mode",
    "capability",
];

impl RuleMatch {
    /// Matcher names persisted by Burin and projected into the canonical Harn
    /// evaluator. The engine parity test prevents the two typed boundaries
    /// from drifting.
    pub fn recognized_keys() -> &'static [&'static str] {
        MATCH_KEYS
    }

    /// The matcher keys this rule actually constrains, in authored order.
    ///
    /// For a reader comparing a rule against a declared shape (the shared
    /// cross-surface vocabulary fixture) rather than reserializing it.
    pub fn field_names(&self) -> Vec<&str> {
        self.fields.iter().map(|(key, _)| key.as_str()).collect()
    }

    /// Build the exact `(tool, path-set)` shape owned by interactive approval
    /// memory. Keeping construction here prevents callers from assembling a
    /// subtly different policy projection.
    pub(crate) fn for_tool_command(tool_name: &str, command: &str) -> Self {
        let mut rule_match = Self::default();
        rule_match.set("tool", MatchValue::One(tool_name.to_string()));
        rule_match.set("command", MatchValue::One(command.to_string()));
        rule_match
    }

    /// Whether this match names exactly this one tool.
    #[must_use]
    pub fn is_for_tool(&self, tool_name: &str) -> bool {
        self.fields.iter().any(|(key, field)| {
            key == "tool"
                && matches!(field, MatchField::Patterns(MatchValue::One(tool)) if tool == tool_name)
        })
    }

    pub(crate) fn for_tool_paths(tool_name: &str, paths: Vec<String>) -> Self {
        debug_assert!(!paths.is_empty());
        let mut rule_match = Self::default();
        rule_match.set("tool", MatchValue::One(tool_name.to_string()));
        rule_match.set(
            "path",
            if paths.len() == 1 {
                MatchValue::One(
                    paths
                        .into_iter()
                        .next()
                        .expect("path approval matcher requires at least one path"),
                )
            } else {
                MatchValue::Many(paths)
            },
        );
        rule_match
    }

    /// Match the literal shape produced by [`Self::for_tool_paths`] without
    /// interpreting file names as user-authored glob patterns.
    pub(crate) fn matches_literal_tool_path(&self, tool_name: &str, path: &str) -> bool {
        let tool_matches = matches!(
            self.get("tool"),
            Some(MatchValue::One(tool)) if tool == tool_name
        );
        let path_matches = match self.get("path") {
            Some(MatchValue::One(candidate)) => candidate == path,
            Some(MatchValue::Many(candidates)) => candidates.iter().any(|candidate| candidate == path),
            None => false,
        };
        tool_matches && path_matches
    }

    fn set(&mut self, key: &str, value: MatchValue) {
        self.fields.retain(|(existing, _)| existing != key);
        self.fields
            .push((key.to_string(), MatchField::Patterns(value)));
    }

    fn set_repeat(&mut self, value: i64) {
        self.fields
            .retain(|(existing, _)| existing != "repeat_count_gte");
        self.fields.push((
            "repeat_count_gte".to_string(),
            MatchField::RepeatCountGte(value),
        ));
    }

    /// The side-effect levels this matcher constrains, in authored order, or an
    /// empty slice when the rule does not mention `side_effect` at all.
    ///
    /// The one owner of "is this a side-effect matched rule?". A request that
    /// carries no side effect cannot match any of these, so a caller assembling
    /// a request by hand needs to be able to name what it therefore skipped
    /// (bc#6540).
    pub fn side_effect_patterns(&self) -> &[String] {
        match self.get("side_effect") {
            Some(MatchValue::One(level)) => std::slice::from_ref(level),
            Some(MatchValue::Many(levels)) => levels,
            None => &[],
        }
    }

    fn get(&self, key: &str) -> Option<&MatchValue> {
        self.fields.iter().find_map(|(name, field)| {
            if name == key {
                if let MatchField::Patterns(value) = field {
                    return Some(value);
                }
            }
            None
        })
    }

    pub fn is_empty(&self) -> bool {
        self.fields.is_empty()
    }

    /// Whether this matcher grants across an identity dimension or has no
    /// effective constraint at all.
    ///
    /// The Rust projection of `PermissionPolicyStore.isBroadAllowMatch`,
    /// which is the IDE projection of the same policy question. The two
    /// surfaces must remove the same authored allows before Harn evaluates.
    ///
    /// Identity fields name *who* is being authorized — the tool, command, MCP
    /// server, capability. A `*` there grants blanket authority over that
    /// dimension, which is the canonical bypass shape, and it stays a wildcard
    /// even when another dimension narrows it: `{tool: "*", path: "src/**"}`
    /// still auto-approves every tool inside `src`. A location-only subtree is
    /// scoped, while a location-only universal glob contributes no constraint.
    pub fn is_broad_allow_match(&self) -> bool {
        let mut has_constraint = false;
        for (key, field) in &self.fields {
            let MatchField::Patterns(value) = field else {
                if matches!(field, MatchField::RepeatCountGte(threshold) if *threshold > 0) {
                    has_constraint = true;
                }
                continue;
            };
            let patterns: &[String] = match value {
                MatchValue::One(pattern) => std::slice::from_ref(pattern),
                MatchValue::Many(patterns) => patterns,
            };
            let universal = patterns
                .iter()
                .any(|pattern| pattern == "*" || pattern == "**" || pattern.is_empty());
            if universal && IDENTITY_MATCH_KEYS.contains(&key.as_str()) {
                return true;
            }
            if !patterns.is_empty() && !universal {
                has_constraint = true;
            }
        }
        !has_constraint
    }

    pub fn to_json(&self) -> Value {
        let mut map = Map::new();
        for (key, field) in &self.fields {
            let value = match field {
                MatchField::Patterns(value) => value.to_json(),
                MatchField::RepeatCountGte(number) => json!(number),
            };
            map.insert(key.clone(), value);
        }
        Value::Object(map)
    }

    /// `key=value` pairs for `formatPermissionRuleMatch`, in authored order.
    pub fn format(&self) -> String {
        if self.fields.is_empty() {
            return "match=*".to_string();
        }
        let parts: Vec<String> = self
            .fields
            .iter()
            .map(|(key, field)| match field {
                MatchField::Patterns(MatchValue::One(value)) => format!("{key}={value}"),
                MatchField::Patterns(MatchValue::Many(values)) => {
                    format!("{key}={}", values.join("|"))
                }
                MatchField::RepeatCountGte(number) => format!("{key}={number}"),
            })
            .collect();
        parts.join(", ")
    }
}

/// One allow/ask/deny rule.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rule {
    pub id: String,
    pub action: Action,
    pub r#match: RuleMatch,
    pub reason: Option<String>,
    pub source: Option<String>,
    pub created_at: Option<String>,
    /// Canonical Git common-directory identity for an in-flow, literal
    /// root-relative approval. Persistence-only: Harn never sees this field.
    pub approval_memory_family: Option<String>,
}

impl Rule {
    pub fn to_json(&self) -> Value {
        let mut map = Map::new();
        map.insert("id".to_string(), json!(self.id));
        map.insert("action".to_string(), json!(self.action.as_str()));
        map.insert("match".to_string(), self.r#match.to_json());
        if let Some(reason) = &self.reason {
            map.insert("reason".to_string(), json!(reason));
        }
        if let Some(source) = &self.source {
            map.insert("source".to_string(), json!(source));
        }
        if let Some(created_at) = &self.created_at {
            map.insert("created_at".to_string(), json!(created_at));
        }
        if let Some(family) = &self.approval_memory_family {
            map.insert("approval_memory_family".to_string(), json!(family));
        }
        Value::Object(map)
    }

    /// The rule as Harn's evaluator accepts it, which is NOT the persisted
    /// shape (bc#6486).
    ///
    /// Disk metadata records provenance for the settings UI. The wire maps it
    /// to Harn's typed source authority and literal approval identity, while
    /// withholding persistence-only timestamps and portable memory metadata.
    ///
    /// Built by construction rather than by deleting keys from `to_json`, so a
    /// future persisted field cannot leak onto the wire by default.
    pub fn to_harn_wire_json(&self) -> Value {
        let mut map = Map::new();
        map.insert("id".to_string(), json!(self.id));
        map.insert("action".to_string(), json!(self.action.as_str()));
        map.insert("match".to_string(), self.r#match.to_json());
        let authority = crate::approval_rule_authority(self.source.clone());
        map.insert("source".into(), json!(authority.source));
        if authority.literal_identity {
            map.insert("identity_match".into(), json!("literal"));
        }
        if let Some(reason) = &self.reason {
            map.insert("reason".to_string(), json!(reason));
        }
        // Lets the pipeline keep a resolver off the trust question by provenance,
        // not by an id a person's rule can reuse (#12386).
        if self.source.as_deref() == Some(UNTRUSTED_WORKSPACE_RULE_SOURCE) {
            map.insert(
                "approval".to_string(),
                json!({"metadata": {"authority": WORKSPACE_TRUST_AUTHORITY}}),
            );
        }
        Value::Object(map)
    }
}

/// A policy document on disk (or merged effective policy).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PolicyDocument {
    pub managed: Option<bool>,
    pub locked: Option<bool>,
    pub rules: Vec<Rule>,
    pub auto_approve: Option<Vec<String>>,
    pub auto_deny: Option<Vec<String>>,
    pub require_approval: Option<Vec<String>>,
    pub write_path_allowlist: Option<Vec<String>>,
    pub external_roots: Option<Vec<String>>,
    pub allow_external_paths: Option<bool>,
    pub allow_sensitive_paths: Option<bool>,
    pub repeat_limit: Option<i64>,
    pub repeat_action: Option<Action>,
}

impl PolicyDocument {
    /// The document as Harn's evaluator accepts it (bc#6486). Same as
    /// [`Self::to_json`] except every rule uses [`Rule::to_harn_wire_json`],
    /// mapping source authority and dropping persistence-only metadata.
    ///
    /// This is the shape to inject into `runtime.pipeline_input`. `to_json` is
    /// the shape to write to disk.
    pub fn to_harn_wire_json(&self) -> Value {
        let mut value = self.to_json();
        if let Some(map) = value.as_object_mut() {
            for key in ["version", "managed", "locked"] {
                map.remove(key);
            }
            map.insert(
                "rules".to_string(),
                Value::Array(self.rules.iter().map(Rule::to_harn_wire_json).collect()),
            );
        }
        value
    }

    /// Serialize to the canonical JSON shape, with `version: 1` first and only
    /// the populated fields present (mirroring TS `JSON.stringify` of the
    /// normalized doc, which drops `undefined`).
    pub fn to_json(&self) -> Value {
        let mut map = Map::new();
        map.insert("version".to_string(), json!(1));
        if let Some(managed) = self.managed {
            map.insert("managed".to_string(), json!(managed));
        }
        if let Some(locked) = self.locked {
            map.insert("locked".to_string(), json!(locked));
        }
        map.insert(
            "rules".to_string(),
            Value::Array(self.rules.iter().map(Rule::to_json).collect()),
        );
        insert_string_array(&mut map, "auto_approve", &self.auto_approve);
        insert_string_array(&mut map, "auto_deny", &self.auto_deny);
        insert_string_array(&mut map, "require_approval", &self.require_approval);
        insert_string_array(&mut map, "write_path_allowlist", &self.write_path_allowlist);
        insert_string_array(&mut map, "external_roots", &self.external_roots);
        if let Some(value) = self.allow_external_paths {
            map.insert("allow_external_paths".to_string(), json!(value));
        }
        if let Some(value) = self.allow_sensitive_paths {
            map.insert("allow_sensitive_paths".to_string(), json!(value));
        }
        if let Some(value) = self.repeat_limit {
            map.insert("repeat_limit".to_string(), json!(value));
        }
        if let Some(value) = self.repeat_action {
            map.insert("repeat_action".to_string(), json!(value.as_str()));
        }
        Value::Object(map)
    }
}

fn insert_string_array(map: &mut Map<String, Value>, key: &str, value: &Option<Vec<String>>) {
    if let Some(values) = value {
        if !values.is_empty() {
            map.insert(
                key.to_string(),
                Value::Array(values.iter().cloned().map(Value::String).collect()),
            );
        }
    }
}

/// A request to evaluate against a policy.
#[derive(Debug, Clone, Default)]
pub struct PolicyRequest {
    pub tool_name: String,
    pub args: Map<String, Value>,
    pub policy_decision: Option<Map<String, Value>>,
    pub approval_request: Option<Map<String, Value>>,
    /// The workspace-boundary facts a live call carries implicitly and a
    /// request assembled outside a run has to state.
    ///
    /// At runtime Harn reads a tool's declared path arguments through its
    /// annotations and classifies them against the execution root, which is
    /// how a path outside the workspace is denied before any rule is consulted.
    /// `permissions explain` runs with no VM and no annotations, so nothing
    /// tells the evaluator which argument is a path or where the workspace is.
    /// This carries both, so the same boundary guard fires (bc#7555). `None`
    /// means the caller supplied no such facts, not that the request is inside
    /// the workspace.
    pub workspace_boundary: Option<WorkspaceBoundary>,
}

/// Where the workspace is and which request values are paths into it.
///
/// Burin owns this shape because it owns the flag semantics; Harn owns the
/// classification of each path against the root.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspaceBoundary {
    pub root: PathBuf,
    pub declared_paths: Vec<String>,
}

/// The result of evaluating a request against a policy.
#[derive(Debug, Clone)]
pub struct Evaluation {
    pub action: Action,
    /// Persisted Burin rule selected by Harn, when the decision came from the
    /// projected `rules` list. Harn default guards and legacy policy fields do
    /// not fabricate a presentation rule.
    pub rule: Option<Rule>,
    pub reason: String,
    /// Canonical Harn decision receipt. Presentation derives evaluator
    /// identity from this receipt instead of maintaining another constant.
    pub receipt: Value,
}

/// One remembered-approval audit entry.
#[derive(Debug, Clone)]
pub struct ApprovalMemoryEntry {
    pub rule: Rule,
    pub layer: Layer,
    pub path: PathBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrustLevel {
    Trusted,
    Untrusted,
}

#[cfg(test)]
mod model_tests {
    use super::*;

    #[test]
    fn action_parse_and_as_str_round_trip() {
        for (text, action) in [
            ("allow", Action::Allow),
            ("ask", Action::Ask),
            ("deny", Action::Deny),
        ] {
            assert_eq!(Action::parse(text), Some(action));
            assert_eq!(action.as_str(), text);
        }
        assert_eq!(Action::parse("maybe"), None);
        assert_eq!(Action::parse(""), None);
    }

    #[test]
    fn layer_parse_and_as_str_round_trip() {
        for (text, layer) in [("user", Layer::User), ("workspace", Layer::Workspace)] {
            assert_eq!(Layer::parse(text), Some(layer));
            assert_eq!(layer.as_str(), text);
        }
        assert_eq!(Layer::parse("project"), None);
    }

    #[test]
    fn approval_mode_parse_defaults_to_auto_for_unknown_input() {
        assert_eq!(ApprovalMode::parse("prompt"), ApprovalMode::Prompt);
        assert_eq!(ApprovalMode::parse("prompt-writes"), ApprovalMode::PromptWrites);
        // Every unrecognized value — including the canonical "auto" string
        // itself and garbage input — falls back to Auto.
        assert_eq!(ApprovalMode::parse("auto"), ApprovalMode::Auto);
        assert_eq!(ApprovalMode::parse("whatever"), ApprovalMode::Auto);
        assert_eq!(ApprovalMode::Prompt.as_str(), "prompt");
        assert_eq!(ApprovalMode::PromptWrites.as_str(), "prompt-writes");
        assert_eq!(ApprovalMode::Auto.as_str(), "auto");
    }

    #[test]
    fn match_value_canonical_sorts_many_but_leaves_one_bare() {
        assert_eq!(MatchValue::One("read".to_string()).canonical(), "read");
        assert_eq!(
            MatchValue::Many(vec!["b".to_string(), "a".to_string()]).canonical(),
            "[a,b]"
        );
    }

    #[test]
    fn rule_match_format_defaults_to_match_star_when_empty() {
        assert_eq!(RuleMatch::default().format(), "match=*");
    }

    #[test]
    fn rule_match_format_joins_fields_in_authored_order() {
        let mut rule_match = RuleMatch::default();
        rule_match.set("tool", MatchValue::One("read".to_string()));
        rule_match.set(
            "path",
            MatchValue::Many(vec!["src/a.rs".to_string(), "src/b.rs".to_string()]),
        );
        assert_eq!(rule_match.format(), "tool=read, path=src/a.rs|src/b.rs");
    }

    #[test]
    fn rule_to_json_omits_absent_optional_fields() {
        let mut bare_match = RuleMatch::default();
        bare_match.set("tool", MatchValue::One("read".to_string()));
        let rule = Rule {
            id: "r1".to_string(),
            action: Action::Allow,
            r#match: bare_match,
            reason: None,
            source: None,
            created_at: None,
            approval_memory_family: None,
        };
        let json = rule.to_json();
        assert_eq!(json["id"], "r1");
        assert_eq!(json["action"], "allow");
        assert!(json.get("reason").is_none());
        assert!(json.get("source").is_none());
        assert!(json.get("created_at").is_none());
    }

    #[test]
    fn rule_to_json_includes_present_optional_fields() {
        let rule = Rule {
            id: "r2".to_string(),
            action: Action::Deny,
            r#match: RuleMatch::default(),
            reason: Some("blocked".to_string()),
            source: Some("workspace".to_string()),
            created_at: Some("2026-05-14T12:00:00.000Z".to_string()),
            approval_memory_family: None,
        };
        let json = rule.to_json();
        assert_eq!(json["reason"], "blocked");
        assert_eq!(json["source"], "workspace");
        assert_eq!(json["created_at"], "2026-05-14T12:00:00.000Z");
    }

    #[test]
    fn policy_document_to_json_omits_unset_optional_collections() {
        let doc = PolicyDocument::default();
        let json = doc.to_json();
        assert_eq!(json["version"], 1);
        assert_eq!(json["rules"], json!([]));
        assert!(json.get("managed").is_none());
        assert!(json.get("locked").is_none());
        assert!(json.get("auto_approve").is_none());
        assert!(json.get("repeat_limit").is_none());
        assert!(json.get("repeat_action").is_none());
    }

    #[test]
    fn policy_document_to_json_includes_set_fields() {
        let doc = PolicyDocument {
            managed: Some(true),
            locked: Some(false),
            auto_approve: Some(vec!["read".to_string()]),
            repeat_limit: Some(3),
            repeat_action: Some(Action::Ask),
            ..Default::default()
        };
        let json = doc.to_json();
        assert_eq!(json["managed"], true);
        assert_eq!(json["locked"], false);
        assert_eq!(json["auto_approve"], json!(["read"]));
        assert_eq!(json["repeat_limit"], 3);
        assert_eq!(json["repeat_action"], "ask");
    }
}
