// ---- path resolution --------------------------------------------------------

// This rule moved to `burin_tui_util::test_only_override`, the
// one owner shared by the permission policy, the workspace-trust ledger, the
// provider credential store, and the MCP client-secret store. Its Swift
// counterpart is `TestOnlyOverridePolicy`. Both spell the same two terms in the
// same order: a debug build, or an explicit `BURIN_TESTING=1`.
fn user_path_override_allowed() -> bool {
    burin_tui_util::test_only_override::test_only_overrides_allowed()
}

/// `~/.burin/permission-policy.json`, honoring the test-only override env.
pub fn user_policy_path() -> PathBuf {
    if let Ok(override_path) = std::env::var("BURIN_PERMISSION_POLICY_USER_PATH") {
        if !override_path.is_empty() && user_path_override_allowed() {
            return absolutize(&override_path);
        }
    }
    burin_home().join("permission-policy.json")
}

/// The policy files one session evaluation reads.
///
/// Resolve these at the process boundary and hand them in. Re-calling
/// [`user_policy_path`] / [`workspace_trust_path`] later re-reads the live
/// environment, which is what let an unguarded `App` test pick up a sibling
/// writer's override (bc#7913).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PolicyFilePaths {
    /// User-layer `permission-policy.json`.
    pub user_policy: PathBuf,
    /// Workspace-trust ledger (`workspace-trust.json`).
    pub workspace_trust: PathBuf,
}

impl PolicyFilePaths {
    /// Snapshot the live host resolver. Production construction, and any
    /// command that is already holding the environment lock.
    #[must_use]
    pub fn from_host() -> Self {
        Self {
            user_policy: user_policy_path(),
            workspace_trust: workspace_trust_path(),
        }
    }

    /// Unique nonexistent files. `AppHostConfig::fixed` uses this so a test
    /// `App` cannot read a sibling's user-policy override.
    #[must_use]
    pub fn isolated_empty() -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "burin-tui-policy-isolated-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        Self {
            user_policy: dir.join("permission-policy.json"),
            workspace_trust: dir.join("workspace-trust.json"),
        }
    }
}

/// `<projectRoot>/.burin/permission-policy.json`.
pub fn workspace_policy_path(project_root: &str) -> PathBuf {
    absolutize(project_root)
        .join(".burin")
        .join("permission-policy.json")
}

fn workspace_policy_sources(project_root: &str, ledger_path: &Path) -> Vec<PathBuf> {
    let local = workspace_policy_path(project_root);
    let mut sources = Vec::new();
    if let Some(parent) = inherited_policy_parent_at(project_root, ledger_path) {
        sources.push(workspace_policy_path(&parent));
    }
    sources.push(local);
    sources
}

fn merge_workspace_restrictions(sources: Vec<PolicyDocument>) -> PolicyDocument {
    let restricted = sources
        .into_iter()
        .map(trusted_workspace_policy)
        .collect::<Vec<_>>();
    let mut merged = merge_policies(&restricted);
    // Generic document merge uses last-writer-wins for repeat controls. A
    // worktree-local policy must not erase a stricter source-checkout limit.
    merged.repeat_action = if restricted.iter().any(|doc| doc.repeat_action == Some(Action::Deny)) {
        Some(Action::Deny)
    } else if restricted.iter().any(|doc| doc.repeat_action == Some(Action::Ask)) {
        Some(Action::Ask)
    } else {
        None
    };
    merged.repeat_limit = restricted.iter().filter_map(|doc| doc.repeat_limit).min();
    merged
}

pub fn path_for_layer(project_root: &str, layer: Layer) -> PathBuf {
    match layer {
        Layer::User => user_policy_path(),
        Layer::Workspace => workspace_policy_path(project_root),
    }
}

/// bc#6493: this used to derive `~/.burin` from `home_dir()` directly, which
/// ignored `BURIN_HOME`. `util::paths::burin_home` is the documented owner and
/// honors the override, so relocating Burin's state moved everything EXCEPT the
/// permission policy and the workspace-trust ledger — silently, because a
/// missing policy file is indistinguishable from a legitimately empty one.
/// Delegate rather than re-derive.
fn burin_home() -> PathBuf {
    burin_tui_util::paths::burin_home().unwrap_or_else(|| PathBuf::from(".").join(".burin"))
}

fn absolutize(path: &str) -> PathBuf {
    let p = PathBuf::from(path);
    if p.is_absolute() {
        return p;
    }
    std::env::current_dir().map(|cwd| cwd.join(&p)).unwrap_or(p)
}


// ---- load / save ------------------------------------------------------------

struct PersistedPolicy<'a>(&'a PolicyDocument);

impl serde::Serialize for PersistedPolicy<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        use serde::ser::SerializeMap;

        let policy = self.0;
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("version", &1)?;
        if let Some(managed) = policy.managed {
            map.serialize_entry("managed", &managed)?;
        }
        if let Some(locked) = policy.locked {
            map.serialize_entry("locked", &locked)?;
        }
        map.serialize_entry("rules", &PersistedRules(&policy.rules))?;
        for (key, values) in [
            ("auto_approve", &policy.auto_approve),
            ("auto_deny", &policy.auto_deny),
            ("require_approval", &policy.require_approval),
            ("write_path_allowlist", &policy.write_path_allowlist),
            ("external_roots", &policy.external_roots),
        ] {
            if let Some(values) = values.as_ref().filter(|values| !values.is_empty()) {
                map.serialize_entry(key, values)?;
            }
        }
        if let Some(allow) = policy.allow_external_paths {
            map.serialize_entry("allow_external_paths", &allow)?;
        }
        if let Some(allow) = policy.allow_sensitive_paths {
            map.serialize_entry("allow_sensitive_paths", &allow)?;
        }
        if let Some(limit) = policy.repeat_limit {
            map.serialize_entry("repeat_limit", &limit)?;
        }
        if let Some(action) = policy.repeat_action {
            map.serialize_entry("repeat_action", action.as_str())?;
        }
        map.end()
    }
}

struct PersistedRules<'a>(&'a [Rule]);

impl serde::Serialize for PersistedRules<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        use serde::ser::SerializeSeq;

        let mut sequence = serializer.serialize_seq(Some(self.0.len()))?;
        for rule in self.0 {
            sequence.serialize_element(&PersistedRule(rule))?;
        }
        sequence.end()
    }
}

struct PersistedRule<'a>(&'a Rule);

impl serde::Serialize for PersistedRule<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        use serde::ser::SerializeMap;

        let rule = self.0;
        let mut map = serializer.serialize_map(None)?;
        map.serialize_entry("id", &rule.id)?;
        map.serialize_entry("action", rule.action.as_str())?;
        map.serialize_entry("match", &PersistedRuleMatch(&rule.r#match))?;
        if let Some(reason) = &rule.reason {
            map.serialize_entry("reason", reason)?;
        }
        if let Some(source) = &rule.source {
            map.serialize_entry("source", source)?;
        }
        if let Some(created_at) = &rule.created_at {
            map.serialize_entry("created_at", created_at)?;
        }
        if let Some(family) = &rule.approval_memory_family {
            map.serialize_entry("approval_memory_family", family)?;
        }
        map.end()
    }
}

struct PersistedRuleMatch<'a>(&'a RuleMatch);

impl serde::Serialize for PersistedRuleMatch<'_> {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: serde::Serializer,
    {
        use serde::ser::SerializeMap;

        let mut map = serializer.serialize_map(Some(self.0.fields.len()))?;
        for (key, field) in &self.0.fields {
            match field {
                MatchField::Patterns(MatchValue::One(value)) => {
                    map.serialize_entry(key, value)?;
                }
                MatchField::Patterns(MatchValue::Many(values)) => {
                    map.serialize_entry(key, values)?;
                }
                MatchField::RepeatCountGte(value) => {
                    map.serialize_entry(key, value)?;
                }
            }
        }
        map.end()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PolicyLoadDiagnostic {
    pub path: PathBuf,
    pub problem: String,
}

impl std::fmt::Display for PolicyLoadDiagnostic {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            formatter,
            "permission policy at {} is invalid: {}",
            self.path.to_string_lossy(),
            self.problem
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PolicyLoadResult {
    Absent { path: PathBuf },
    Valid { path: PathBuf, document: PolicyDocument },
    Invalid(PolicyLoadDiagnostic),
}

impl PolicyLoadResult {
    pub fn into_document(self) -> Result<PolicyDocument> {
        match self {
            Self::Absent { .. } => Ok(PolicyDocument::default()),
            Self::Valid { document, .. } => Ok(document),
            Self::Invalid(diagnostic) => Err(PolicyStoreError::InvalidPolicy {
                path: diagnostic.path.to_string_lossy().into_owned(),
                problem: diagnostic.problem,
            }
            .into()),
        }
    }

    pub fn for_execution(self, layer: Layer) -> PolicyDocument {
        match self {
            Self::Absent { .. } => PolicyDocument::default(),
            Self::Valid { document, .. } => document,
            Self::Invalid(diagnostic) => invalid_policy_document(layer, &diagnostic),
        }
    }
}

pub fn load_policy_document(path: &Path) -> PolicyLoadResult {
    let text = match burin_tui_durable_file::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return PolicyLoadResult::Absent {
                path: path.to_path_buf(),
            }
        }
        Err(error) => {
            return PolicyLoadResult::Invalid(PolicyLoadDiagnostic {
                path: path.to_path_buf(),
                problem: format!("could not read file: {error}"),
            })
        }
    };
    let value = match serde_json::from_str::<Value>(&text) {
        Ok(value) => value,
        Err(error) => {
            return PolicyLoadResult::Invalid(PolicyLoadDiagnostic {
                path: path.to_path_buf(),
                problem: format!("invalid JSON: {error}"),
            })
        }
    };
    match parse_persisted_policy(&value) {
        Ok(document) => PolicyLoadResult::Valid {
            path: path.to_path_buf(),
            document,
        },
        Err(problem) => PolicyLoadResult::Invalid(PolicyLoadDiagnostic {
            path: path.to_path_buf(),
            problem,
        }),
    }
}

fn invalid_policy_document(layer: Layer, diagnostic: &PolicyLoadDiagnostic) -> PolicyDocument {
    let mut r#match = RuleMatch::default();
    r#match.set("tool", MatchValue::One("*".to_string()));
    PolicyDocument {
        rules: vec![Rule {
            id: format!("invalid-{}-permission-policy", layer.as_str()),
            action: Action::Deny,
            r#match,
            reason: Some(format!(
                "{}. Fix or remove this file; Burin is denying tool calls until it is valid.",
                diagnostic
            )),
            source: Some("burin-invalid-permission-policy".to_string()),
            created_at: None,
            approval_memory_family: None,
        }],
        ..Default::default()
    }
}

/// Publish bytes inside the policy transaction, or seed a private test fixture.
fn save_policy_document(path: &Path, doc: &PolicyDocument) -> Result<()> {
    let normalized = normalize_document(&doc.to_json());
    if let Some(parent) = path.parent() {
        burin_tui_durable_file::create_private_dir_all(parent)?;
    }
    let serialized = serde_json::to_string_pretty(&PersistedPolicy(&normalized))?;
    burin_tui_durable_file::replace(path, format!("{serialized}\n").as_bytes())?;
    Ok(())
}

pub fn load_layered_policies(
    project_root: &str,
    explicit_trust: Option<TrustLevel>,
) -> Result<(PolicyDocument, PolicyDocument)> {
    load_layered_policies_from_paths(project_root, explicit_trust, &PolicyFilePaths::from_host())
}

pub fn load_layered_policies_from_paths(
    project_root: &str,
    explicit_trust: Option<TrustLevel>,
    paths: &PolicyFilePaths,
) -> Result<(PolicyDocument, PolicyDocument)> {
    let trust =
        effective_workspace_trust_at(project_root, explicit_trust, &paths.workspace_trust);
    let user = load_policy_document(&paths.user_policy).into_document()?;
    let workspace = if trust == TrustLevel::Trusted {
        let sources = workspace_policy_sources(project_root, &paths.workspace_trust)
            .into_iter()
            .map(|path| load_policy_document(&path).into_document())
            .collect::<Result<Vec<_>>>()?;
        merge_workspace_restrictions(sources)
    } else {
        PolicyDocument::default()
    };
    Ok((user, workspace))
}

pub fn build_effective_policy(
    project_root: &str,
    approval_mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
) -> PolicyDocument {
    build_effective_policy_from_paths(
        project_root,
        approval_mode,
        explicit_trust,
        &PolicyFilePaths::from_host(),
    )
}

/// Build the effective policy from already-resolved document paths.
///
/// Session evaluation on `App` must use this. The live-env wrapper above is
/// for slash/headless commands that hold the environment lock while they run.
pub fn build_effective_policy_from_paths(
    project_root: &str,
    approval_mode: ApprovalMode,
    explicit_trust: Option<TrustLevel>,
    paths: &PolicyFilePaths,
) -> PolicyDocument {
    // A data-only workspace is never asked for its own policy document, and
    // no trust decision about it, recorded or explicit, changes that.
    if burin_tui_util::workspace_authority::WorkspaceAuthority::current().is_data_only() {
        let user = load_policy_document(&paths.user_policy).for_execution(Layer::User);
        return effective_data_only_policy_from_layers(
            &user,
            approval_mode,
            burin_tui_util::permissions_config::wildcard_rule_policy(),
        );
    }
    let trust =
        effective_workspace_trust_at(project_root, explicit_trust, &paths.workspace_trust);
    let workspace = if trust == TrustLevel::Trusted {
        let sources = workspace_policy_sources(project_root, &paths.workspace_trust)
            .into_iter()
            .map(|path| load_policy_document(&path).for_execution(Layer::Workspace))
            .collect::<Vec<_>>();
        merge_workspace_restrictions(sources)
    } else {
        PolicyDocument::default()
    };
    let user = load_policy_document(&paths.user_policy).for_execution(Layer::User);
    effective_policy_from_layers(
        &user,
        &workspace,
        approval_mode,
        trust,
        burin_tui_util::permissions_config::wildcard_rule_policy(),
    )
}

#[cfg(test)]
mod override_unlock_tests {
    // The rule this crate delegates to. Asserted here as well as in its owning
    // crate so a future re-implementation of the predicate inside
    // `permission_policy` cannot silently loosen the permission path.
    use burin_tui_util::test_only_override::test_only_overrides_allowed_for as override_allowed_for;

    #[test]
    fn release_build_unlocks_only_on_explicit_burin_testing() {
        assert!(override_allowed_for(false, Some("1")));
        assert!(!override_allowed_for(false, None));
        assert!(!override_allowed_for(false, Some("0")));
        // The ambient values the old predicate honored. `NODE_ENV=test` and
        // `VITEST=true` are not Burin-namespaced, so a release binary must not
        // redirect its permission policy or workspace-trust ledger for them.
        assert!(!override_allowed_for(false, Some("test")));
        assert!(!override_allowed_for(false, Some("true")));
    }

    #[test]
    fn debug_build_always_unlocks() {
        assert!(override_allowed_for(true, None));
    }
}

#[cfg(test)]
mod path_policy_tests {
    use super::*;
    use serde_json::json;
    use tempfile::TempDir;

    use burin_tui_util::test_env;

    #[test]
    fn user_policy_resolves_and_loads_from_burin_home() {
        let _lock = crate::test_env_lock();
        let saved = ["BURIN_HOME", "BURIN_PERMISSION_POLICY_USER_PATH", "BURIN_TESTING"]
            .map(|key| (key, std::env::var_os(key)));

        let home = TempDir::new().expect("temp home");
        std::env::set_var("BURIN_TESTING", "1");
        // The explicit override wins over BURIN_HOME, so it must be absent for
        // this test to exercise the fallback path at all.
        std::env::remove_var("BURIN_PERMISSION_POLICY_USER_PATH");
        std::env::set_var("BURIN_HOME", home.path());

        let expected = home.path().join("permission-policy.json");
        write_json(
            &expected,
            json!({
                "rules": [
                    { "id": "home-scoped-deny", "action": "deny", "match": { "tool": "edit" } }
                ]
            }),
        );

        let resolved = user_policy_path();
        let loaded = load_policy_document(&resolved)
            .into_document()
            .expect("valid policy");

        for (key, value) in &saved {
            match value {
                Some(value) => std::env::set_var(key, value),
                None => std::env::remove_var(key),
            }
        }

        assert_eq!(resolved, expected, "user policy must resolve under BURIN_HOME");
        assert_eq!(
            loaded.rules.iter().map(|rule| rule.id.as_str()).collect::<Vec<_>>(),
            ["home-scoped-deny"],
            "the rule under BURIN_HOME must actually be read"
        );
    }

    /// bc#6486: the assistant workspace Burin provisions is trusted, and only
    /// that one.
    ///
    /// The sibling directory is the control. Both live under the same
    /// `BURIN_HOME` with no trust ledger, so a fix that trusted everything —
    /// or a probe that never reached the trust decision at all — would leave
    /// them agreeing. They must disagree.
    #[test]
    fn the_provisioned_assistant_workspace_is_trusted_and_a_sibling_is_not() {
        let _lock = crate::test_env_lock();
        let saved = ["BURIN_HOME", "BURIN_WORKSPACE_TRUST_PATH", "BURIN_TESTING"]
            .map(|key| (key, std::env::var_os(key)));

        let home = TempDir::new().expect("temp home");
        std::env::set_var("BURIN_TESTING", "1");
        std::env::remove_var("BURIN_WORKSPACE_TRUST_PATH");
        std::env::set_var("BURIN_HOME", home.path());

        let assistant = home.path().join("assistant-workspace");
        let sibling = home.path().join("some-other-folder");
        std::fs::create_dir_all(&assistant).expect("mkdir assistant workspace");
        std::fs::create_dir_all(&sibling).expect("mkdir sibling");

        let untrusted_rule_ids = |root: &Path| {
            build_effective_policy(&root.to_string_lossy(), ApprovalMode::Auto, None)
                .rules
                .iter()
                .filter(|rule| rule.id == "workspace-untrusted-read-only")
                .count()
        };
        let assistant_denials = untrusted_rule_ids(&assistant);
        let sibling_denials = untrusted_rule_ids(&sibling);

        for (key, value) in &saved {
            match value {
                Some(value) => std::env::set_var(key, value),
                None => std::env::remove_var(key),
            }
        }

        assert_eq!(
            assistant_denials, 0,
            "an assistant session must not be denied writes in the workspace Burin made for it"
        );
        assert_eq!(
            sibling_denials, 1,
            "trust must still be withheld from a folder Burin did not provision"
        );
    }

    fn write_json(path: &Path, value: Value) {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).expect("mkdir parent");
        }
        std::fs::write(path, serde_json::to_string_pretty(&value).unwrap()).expect("write json");
    }

    #[test]
    fn env_path_overrides_are_test_gated() {
        let temp = TempDir::new().expect("tempdir");
        let user_path = temp.path().join("home").join("permission-policy.json");
        let trust_path = temp.path().join("home").join("workspace-trust.json");
        let _env = test_env::permission_policy(&user_path, &trust_path);

        assert_eq!(user_policy_path(), user_path);
        assert_eq!(workspace_trust_path(), trust_path);
    }

    #[test]
    fn build_effective_policy_from_paths_does_not_read_live_user_override() {
        let temp = TempDir::new().expect("tempdir");
        let live = temp.path().join("live.json");
        let isolated = temp.path().join("isolated.json");
        let trust = temp.path().join("trust.json");
        write_json(
            &live,
            json!({
                "rules": [
                    { "id": "live-allow-edit", "action": "allow", "match": { "tool": "edit" } }
                ]
            }),
        );
        let _env = test_env::permission_policy(&live, &trust);

        let from_live = build_effective_policy(".", ApprovalMode::Prompt, None);
        assert!(
            from_live.rules.iter().any(|rule| rule.id == "live-allow-edit"),
            "live wrapper still sees the override"
        );

        let from_isolated = build_effective_policy_from_paths(
            ".",
            ApprovalMode::Prompt,
            None,
            &PolicyFilePaths {
                user_policy: isolated,
                workspace_trust: trust,
            },
        );
        assert!(
            from_isolated
                .rules
                .iter()
                .all(|rule| rule.id != "live-allow-edit"),
            "explicit isolated path must not pick up the live override"
        );
    }

    #[test]
    fn malformed_persisted_user_policy_fails_closed_in_the_effective_policy() {
        let temp = TempDir::new().expect("tempdir");
        let project = temp.path().join("project");
        let user_path = temp.path().join("home").join("permission-policy.json");
        let trust_path = temp.path().join("home").join("workspace-trust.json");
        let _env = test_env::permission_policy(&user_path, &trust_path);
        std::fs::create_dir_all(user_path.parent().expect("policy parent"))
            .expect("mkdir policy parent");
        std::fs::write(&user_path, b"{").expect("write malformed policy");

        let effective = build_effective_policy(
            &project.to_string_lossy(),
            ApprovalMode::Auto,
            Some(TrustLevel::Trusted),
        );

        let projected = effective
            .rules
            .iter()
            .filter(|rule| rule.source.as_deref() == Some("burin-invalid-permission-policy"))
            .collect::<Vec<_>>();
        assert_eq!(projected.len(), 1, "invalid input gets one deny projection");
        let rule = projected[0];
        assert_eq!(rule.id, "invalid-user-permission-policy");
        assert_eq!(rule.action, Action::Deny);
        assert!(matches!(
            rule.r#match.get("tool"),
            Some(MatchValue::One(value)) if value == "*"
        ));
        let reason = rule.reason.as_deref().expect("recovery diagnostic");
        assert!(reason.contains(&user_path.to_string_lossy().to_string()), "{reason}");
        assert!(reason.contains("invalid JSON"), "{reason}");
    }

    #[test]
    fn persisted_load_matches_the_shared_swift_rust_corpus() {
        let corpus_path = Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../Sources/BurinCore/Resources/permission-policy-parity.fixture.json"
        ));
        let corpus: Value = serde_json::from_str(
            &std::fs::read_to_string(corpus_path).expect("read parity corpus"),
        )
        .expect("parse parity corpus");
        let cases = corpus["loadCases"].as_array().expect("loadCases");
        assert!(!cases.is_empty(), "load corpus must exercise the typed seam");

        for case in cases {
            let temp = TempDir::new().expect("tempdir");
            let path = temp.path().join("permission-policy.json");
            if let Some(contents) = case["contents"].as_str() {
                std::fs::write(&path, contents).expect("write case");
            }
            let name = case["name"].as_str().expect("case name");
            match (case["result"].as_str().expect("case result"), load_policy_document(&path)) {
                ("absent", PolicyLoadResult::Absent { .. }) => {}
                ("valid", PolicyLoadResult::Valid { document, .. }) => assert_eq!(
                    document.to_json(),
                    case["normalized"],
                    "{name}: normalized document diverged"
                ),
                ("invalid", PolicyLoadResult::Invalid(diagnostic)) => assert!(
                    diagnostic.problem.contains(
                        case["errorContains"].as_str().expect("invalid errorContains")
                    ),
                    "{name}: {diagnostic}"
                ),
                (expected, actual) => panic!("{name}: expected {expected}, got {actual:?}"),
            }
        }
    }

    #[test]
    fn workspace_trust_file_fallback_allows_workspace_layer_and_sanitizes_it() {
        let temp = TempDir::new().expect("tempdir");
        let project = temp.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).expect("mkdir project");
        let user_path = temp.path().join("home").join("permission-policy.json");
        let trust_path = temp.path().join("home").join("workspace-trust.json");
        let _env = test_env::permission_policy(&user_path, &trust_path);

        write_json(
            &user_path,
            json!({
                "rules": [
                    { "id": "user-allow-read", "action": "allow", "match": { "tool": "read" } }
                ],
                "auto_approve": ["read"]
            }),
        );
        write_json(
            &workspace_policy_path(&project.to_string_lossy()),
            json!({
                "rules": [
                    { "id": "workspace-allow-edit", "action": "allow", "match": { "tool": "edit" } },
                    { "id": "workspace-deny-env", "action": "deny", "match": { "path": "**/.env*" } }
                ],
                "write_path_allowlist": ["src/**"],
                "allow_external_paths": true,
                "repeat_limit": 3,
                "repeat_action": "allow"
            }),
        );
        write_json(
            &trust_path,
            json!({
                "entries": [
                    {
                        "id": workspace_trust_id(&project.to_string_lossy()),
                        "trustLevel": "trusted"
                    }
                ]
            }),
        );

        let effective =
            build_effective_policy(&project.to_string_lossy(), ApprovalMode::PromptWrites, None);

        assert_eq!(
            effective.rules.iter().map(|rule| rule.id.as_str()).collect::<Vec<_>>(),
            vec![
                "mode-prompt-write-side-effects",
                "mode-prompt-write-tools",
                "user-allow-read",
                "workspace-deny-env",
            ]
        );
        assert_eq!(effective.auto_approve, Some(vec!["read".to_string()]));
        assert_eq!(effective.write_path_allowlist, None);
        assert_eq!(effective.allow_external_paths, Some(false));
        assert_eq!(effective.repeat_limit, None);
        assert_eq!(effective.repeat_action, None);
    }

    #[test]
    fn untrusted_default_ignores_workspace_policy_and_adds_read_only_overlay() {
        let temp = TempDir::new().expect("tempdir");
        let project = temp.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).expect("mkdir project");
        let user_path = temp.path().join("home").join("permission-policy.json");
        let trust_path = temp.path().join("home").join("workspace-trust.json");
        let _env = test_env::permission_policy(&user_path, &trust_path);

        write_json(
            &workspace_policy_path(&project.to_string_lossy()),
            json!({
                "rules": [
                    { "id": "workspace-deny-env", "action": "deny", "match": { "path": "**/.env*" } }
                ]
            }),
        );

        let effective = build_effective_policy(&project.to_string_lossy(), ApprovalMode::Auto, None);

        assert_eq!(
            effective.rules.iter().map(|rule| rule.id.as_str()).collect::<Vec<_>>(),
            vec!["workspace-untrusted-read-only"]
        );
        assert_eq!(effective.rules[0].action, Action::Deny);
    }

    #[test]
    fn explicit_trust_overrides_trust_file() {
        let temp = TempDir::new().expect("tempdir");
        let project = temp.path().join("project");
        std::fs::create_dir_all(project.join(".burin")).expect("mkdir project");
        let user_path = temp.path().join("home").join("permission-policy.json");
        let trust_path = temp.path().join("home").join("workspace-trust.json");
        let _env = test_env::permission_policy(&user_path, &trust_path);

        write_json(
            &trust_path,
            json!({
                "entries": [
                    {
                        "id": workspace_trust_id(&project.to_string_lossy()),
                        "trustLevel": "untrusted"
                    }
                ]
            }),
        );
        write_json(
            &workspace_policy_path(&project.to_string_lossy()),
            json!({
                "rules": [
                    { "id": "workspace-ask-run", "action": "ask", "match": { "tool": "run" } }
                ]
            }),
        );

        let effective = build_effective_policy(
            &project.to_string_lossy(),
            ApprovalMode::Auto,
            Some(TrustLevel::Trusted),
        );

        assert_eq!(
            effective.rules.iter().map(|rule| rule.id.as_str()).collect::<Vec<_>>(),
            vec!["workspace-ask-run"]
        );
    }

    #[test]
    fn save_policy_document_writes_pretty_json_with_trailing_newline() {
        let temp = TempDir::new().expect("tempdir");
        let path = temp.path().join("nested").join("permission-policy.json");
        let mut r#match = RuleMatch::default();
        r#match.set("tool", MatchValue::One("run".to_string()));
        let doc = PolicyDocument {
            rules: vec![Rule {
                id: "ask-run".to_string(),
                action: Action::Ask,
                r#match,
                reason: None,
                source: None,
                created_at: None,
                approval_memory_family: None,
            }],
            ..Default::default()
        };

        save_policy_document(&path, &doc).expect("save");

        assert_eq!(
            std::fs::read_to_string(&path).expect("read"),
            concat!(
                "{\n",
                "  \"version\": 1,\n",
                "  \"rules\": [\n",
                "    {\n",
                "      \"id\": \"ask-run\",\n",
                "      \"action\": \"ask\",\n",
                "      \"match\": {\n",
                "        \"tool\": \"run\"\n",
                "      }\n",
                "    }\n",
                "  ]\n",
                "}\n"
            )
        );
    }
}
