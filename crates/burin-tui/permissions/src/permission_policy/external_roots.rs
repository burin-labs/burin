// ---- external read roots ----------------------------------------------------
//
// A directory outside the workspace that a person lets the agent READ.
//
// Roots come from `external_roots` in the user policy document or an admitted
// invocation grant. Three gates decide whether the agent may read outside the workspace, and each
// used to read its own list, so no single grant reached all of them (bc#9380):
//
// * the workspace boundary in Harn's approval policy reads `external_roots`
//   directly (the engine projects it into `ToolApprovalPolicy`);
// * Harn's in-process file builtins read the sandbox's `read_only_roots`;
// * confined child processes read `process.read_roots`.
//
// The engine projects [`declared_external_read_roots`] into the last two, so
// every gate reads the answer this module computes from the same effective
// document the live session evaluates.
//
// Harn's boundary admits only reads under these roots. The effective policy
// also retains one generated deny rule per root for `workspace_write`. Harn
// decides whether a `run` call is admitted; the OS sandbox keeps a confined
// child read-only on a read root. `permissions explain` uses the same Harn
// evaluator as the live call.
//
// A workspace layer cannot declare one. `trusted_workspace_policy` strips
// `external_roots` from a project's own document, because a checkout must not
// be able to grant itself reach outside itself.

/// The `source` stamped on every generated read-only rule. Only this module
/// writes it, so a reader can tell the generated rule from an authored one
/// that borrowed its id.
pub const EXTERNAL_ROOT_RULE_SOURCE: &str = "burin-external-root";

/// Prefix of the generated rule id; the root follows it.
pub const EXTERNAL_ROOT_RULE_PREFIX: &str = "external-root-read-only:";

/// The command that declares a read root, quoted by every surface that tells a
/// person how to grant one.
pub const ADD_READ_ROOT_COMMAND: &str = "burin headless permissions add-read-root";

/// The side-effect levels refused under an external root.
///
/// Only writes. Process admission belongs to Harn; the OS sandbox keeps a
/// confined child read-only there.
const EXTERNAL_ROOT_DENIED_SIDE_EFFECTS: &[&str] = &["workspace_write"];

/// A declared root the effective policy refused, and why.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RejectedExternalRoot {
    pub root: String,
    pub problem: String,
}

/// Split declared roots into the ones every gate honors and the ones none do.
///
/// The one place a root is validated. A root that fails here is dropped from
/// the boundary too, so the three gates cannot disagree about it.
///
/// A granted root comes back once, resolved when it exists. Harn owns alias
/// matching; the resolved path also reaches file builtins and child sandboxes.
/// A root whose real path is `/` or the home directory is refused however it
/// was written.
pub fn partition_external_roots(roots: &[String]) -> (Vec<String>, Vec<RejectedExternalRoot>) {
    let home = burin_tui_util::paths::home_dir();
    let resolved_home = home.as_ref().and_then(|path| dunce::canonicalize(path).ok());
    // A folder above it may be granted. The file tools keep Burin's part closed.
    // An entry that doesn't exist yet can't be resolved, so both spellings count.
    let own_folder: Vec<_> = burin_tui_util::paths::burin_home()
        .into_iter()
        .flat_map(|own| [dunce::canonicalize(&own).unwrap_or_else(|_| own.clone()), own])
        .collect();
    let mut granted = Vec::new();
    let mut rejected = Vec::new();
    for root in roots {
        let checked = burin_tui_util::sandbox_roots::validate_external_read_root(
            "external_roots",
            root,
            home.as_deref(),
        )
        .and_then(|()| {
            let resolved = dunce::canonicalize(root).ok();
            let path = resolved.as_deref().unwrap_or_else(|| Path::new(root));
            let normalized = path
                .to_str()
                .ok_or_else(|| anyhow::anyhow!("external_roots entry `{root}` resolves to a non-UTF-8 path"))?;
            burin_tui_util::sandbox_roots::validate_external_read_root(
                "external_roots",
                normalized,
                resolved_home.as_deref().or(home.as_deref()),
            )
            .map_err(|error| anyhow::anyhow!("{error} (`{root}` resolves to `{}`)", path.display()))?;
            anyhow::ensure!(
                !own_folder.iter().any(|own| path.starts_with(own)),
                "Burin's own folder can't be opened to the assistant."
            );
            Ok(normalized.trim_end_matches(['/', '\\']).to_string())
        });
        match checked {
            Ok(normalized) => {
                if !granted.contains(&normalized) {
                    granted.push(normalized);
                }
            }
            Err(error) => rejected.push(RejectedExternalRoot {
                root: root.clone(),
                problem: error.to_string(),
            }),
        }
    }
    (granted, rejected)
}

/// Resolve an operator-supplied directory using the same admission for saved
/// and invocation-scoped read roots. Relative paths are project-relative.
pub fn resolve_external_read_root(project_root: &Path, raw: &str) -> anyhow::Result<String> {
    let candidate = project_root.join(raw);
    let canonical = dunce::canonicalize(&candidate)
        .map_err(|error| anyhow::anyhow!("{}: {error}", candidate.display()))?;
    anyhow::ensure!(
        canonical.is_dir(),
        "{} is not a directory; a read root is a directory",
        canonical.display()
    );
    let canonical_project = dunce::canonicalize(project_root)
        .map_err(|error| anyhow::anyhow!("{}: {error}", project_root.display()))?;
    anyhow::ensure!(
        !canonical.starts_with(&canonical_project),
        "{} is inside the project at {}, so it is already readable as part of the workspace",
        canonical.display(),
        canonical_project.display()
    );
    let root = canonical.to_string_lossy().into_owned();
    let (_, rejected) = partition_external_roots(std::slice::from_ref(&root));
    if let Some(rejected) = rejected.first() {
        anyhow::bail!("{}", rejected.problem);
    }
    anyhow::ensure!(
        !canonical_project.starts_with(&canonical),
        "{} contains the project at {}; a read-only root over it would make the workspace unwritable",
        canonical.display(),
        canonical_project.display()
    );
    Ok(root)
}

/// Add already admitted invocation roots to the effective policy without
/// persisting them, retaining the same read-only rules as a saved grant.
pub fn extend_external_read_roots(doc: &mut PolicyDocument, roots: &[String]) {
    let declared = doc.external_roots.get_or_insert_with(Vec::new);
    for root in roots {
        if !declared.contains(root) {
            declared.push(root.clone());
            doc.rules.push(external_root_read_only_rule(root));
        }
    }
}

/// The generated rule that keeps one external root read-only.
///
/// The path patterns are the root itself and `<root>/*`. Harn matches rule
/// paths with its name glob, where `*` crosses `/`, so `<root>/*` covers every
/// depth. Validation refuses a root carrying a glob character, so the pattern
/// means exactly the root.
pub fn external_root_read_only_rule(root: &str) -> Rule {
    let trimmed = root.trim_end_matches(['/', '\\']);
    let mut r#match = RuleMatch::default();
    r#match.set(
        "side_effect",
        MatchValue::Many(
            EXTERNAL_ROOT_DENIED_SIDE_EFFECTS
                .iter()
                .map(|level| (*level).to_string())
                .collect(),
        ),
    );
    r#match.set(
        "path",
        MatchValue::Many(vec![trimmed.to_string(), format!("{trimmed}/*")]),
    );
    Rule {
        id: format!("{EXTERNAL_ROOT_RULE_PREFIX}{trimmed}"),
        action: Action::Deny,
        r#match,
        reason: Some(format!(
            "{trimmed} is a read-only external root: the agent may read it but not change it."
        )),
        source: Some(EXTERNAL_ROOT_RULE_SOURCE.to_string()),
        created_at: None,
        approval_memory_family: None,
    }
}

/// Keep only valid external roots in a merged document and add the rule that
/// holds each one read-only.
fn apply_external_read_roots(doc: &mut PolicyDocument) {
    let declared = doc.external_roots.take().unwrap_or_default();
    let (granted, _rejected) = partition_external_roots(&declared);
    doc.rules
        .extend(granted.iter().map(|root| external_root_read_only_rule(root)));
    doc.external_roots = (!granted.is_empty()).then_some(granted);
}

/// The external read roots the live session honors, for the engine to project
/// into Harn's file builtins and the child sandbox.
///
/// Computed by [`effective_policy_from_layers`], the same merge the session
/// evaluates, with an empty workspace layer. That is not a shortcut: the
/// workspace layer cannot contribute a root (see the module note), so the
/// answer does not depend on the project, the approval mode, or trust, and the
/// engine can resolve it before it knows any of them.
pub fn declared_external_read_roots(paths: &PolicyFilePaths) -> Vec<String> {
    let user = load_policy_document(&paths.user_policy).for_execution(Layer::User);
    effective_policy_from_layers(
        &user,
        &PolicyDocument::default(),
        DEFAULT_INTERACTIVE_APPROVAL_MODE,
        TrustLevel::Untrusted,
        burin_tui_util::permissions_config::wildcard_rule_policy(),
    )
    .external_roots
    .unwrap_or_default()
}

#[cfg(test)]
mod external_root_tests {
    use super::*;
    use serde_json::json;

    fn user_with_roots(roots: &[&str]) -> PolicyDocument {
        normalize_document(&json!({ "rules": [], "external_roots": roots }))
    }

    fn effective(user: &PolicyDocument, workspace: &PolicyDocument) -> PolicyDocument {
        effective_policy_from_layers(
            user,
            workspace,
            ApprovalMode::Auto,
            TrustLevel::Trusted,
            burin_tui_util::permissions_config::WildcardRuleLevel::default(),
        )
    }

    /// Every honored root gets exactly one generated write refusal, matching
    /// on the write level and on the root's own path glob; a refused root gets
    /// neither the rule nor the boundary grant.
    #[test]
    fn each_valid_root_is_kept_and_held_read_only_and_an_invalid_one_is_dropped() {
        let root = "/Users/someone-else/projects/fixture";
        let merged = effective(&user_with_roots(&[root, "/tmp"]), &PolicyDocument::default());

        assert_eq!(merged.external_roots, Some(vec![root.to_string()]));
        let generated: Vec<&Rule> = merged
            .rules
            .iter()
            .filter(|rule| rule.source.as_deref() == Some(EXTERNAL_ROOT_RULE_SOURCE))
            .collect();
        assert_eq!(generated.len(), 1, "{:?}", merged.rules);
        let rule = generated[0];
        assert_eq!(rule.id, format!("external-root-read-only:{root}"));
        assert_eq!(rule.action, Action::Deny);
        assert_eq!(
            rule.r#match.to_json(),
            json!({
                "side_effect": ["workspace_write"],
                "path": [root, format!("{root}/*")],
            })
        );
    }

    /// A project's own policy cannot grant itself reach outside itself, so a
    /// root declared only in the workspace layer grants nothing and generates
    /// nothing.
    #[test]
    fn a_workspace_layer_root_grants_nothing() {
        let merged = effective(
            &PolicyDocument::default(),
            &user_with_roots(&["/Users/someone-else/projects/fixture"]),
        );
        assert_eq!(merged.external_roots, None);
        assert!(merged
            .rules
            .iter()
            .all(|rule| rule.source.as_deref() != Some(EXTERNAL_ROOT_RULE_SOURCE)));
    }

    /// A root reached through a link is granted and held read-only under its
    /// real path too, so a tool that resolves the path first is still inside
    /// the grant and still refused a write.
    #[cfg(unix)]
    #[test]
    fn linked_and_real_roots_produce_one_resolved_read_only_grant() {
        let temp = tempfile::TempDir::new().expect("tempdir");
        let real = temp.path().join("real");
        std::fs::create_dir(&real).expect("real dir");
        let link = temp.path().join("link");
        std::os::unix::fs::symlink(&real, &link).expect("symlink");
        let declared = link.to_str().expect("utf8").to_string();
        let resolved = std::fs::canonicalize(&real)
            .expect("canonical")
            .to_str()
            .expect("utf8")
            .to_string();

        let merged = effective(&user_with_roots(&[&declared, &resolved]), &PolicyDocument::default());
        let roots = merged.external_roots.expect("granted");
        assert_eq!(roots, vec![resolved.clone()]);
        let generated: Vec<_> = merged.rules.iter()
            .filter(|rule| rule.source.as_deref() == Some(EXTERNAL_ROOT_RULE_SOURCE))
            .collect();
        assert_eq!(generated.len(), 1);
        assert_eq!(generated[0].id, format!("{EXTERNAL_ROOT_RULE_PREFIX}{resolved}"));

        let user_policy = temp.path().join("permission-policy.json");
        std::fs::write(&user_policy, serde_json::to_string(&json!({
            "version": 1, "rules": [], "external_roots": [&declared],
        })).unwrap()).expect("write policy");
        assert_eq!(declared_external_read_roots(&PolicyFilePaths {
            user_policy, workspace_trust: temp.path().join("workspace-trust.json"),
        }), vec![resolved]);
    }

    /// A link whose real path is too broad is refused, however it is spelled.
    #[cfg(unix)]
    #[test]
    fn a_root_that_resolves_to_the_filesystem_root_is_refused() {
        let temp = tempfile::TempDir::new().expect("tempdir");
        let link = temp.path().join("everything");
        std::os::unix::fs::symlink("/", &link).expect("symlink");
        let declared = link.to_str().expect("utf8").to_string();
        let (granted, rejected) = partition_external_roots(std::slice::from_ref(&declared));
        assert!(granted.is_empty(), "{granted:?}");
        assert_eq!(rejected.len(), 1);
        assert!(rejected[0].problem.contains("resolves to `/`"), "{}", rejected[0].problem);
    }

    /// Spelling expansion used to refuse these through `/etc` and `/var/tmp`.
    /// Their canonical spellings must be refused by the shared validator too.
    #[test]
    fn canonical_macos_broad_roots_are_refused_without_spelling_expansion() {
        let roots = ["/private/etc".to_string(), "/private/var/tmp".to_string()];
        let (granted, rejected) = partition_external_roots(&roots);
        assert!(granted.is_empty(), "{granted:?}");
        assert_eq!(rejected.len(), roots.len(), "{rejected:?}");
        assert!(rejected.iter().all(|root| root.problem.contains("too broad")));
        let narrow = tempfile::tempdir().unwrap();
        let (granted, rejected) = partition_external_roots(&[narrow.path().to_str().unwrap().into()]);
        assert_eq!(granted.len(), 1);
        assert!(rejected.is_empty(), "{rejected:?}");
        #[cfg(unix)]
        for (index, root) in ["/etc", "/var/tmp"].iter().enumerate() {
            let link = narrow.path().join(format!("broad-{index}"));
            std::os::unix::fs::symlink(root, &link).unwrap();
            let (granted, rejected) = partition_external_roots(&[link.to_str().unwrap().into()]);
            assert!(granted.is_empty(), "{root}: {granted:?}");
            assert_eq!(rejected.len(), 1, "{root}: {rejected:?}");
            assert!(rejected[0].problem.contains("too broad"), "{rejected:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_root_that_resolves_to_the_home_directory_is_refused() {
        let temp = tempfile::TempDir::new().expect("tempdir");
        let home = temp.path().join("home");
        std::fs::create_dir(&home).expect("home dir");
        let home_alias = temp.path().join("home-alias");
        std::os::unix::fs::symlink(&home, &home_alias).expect("home symlink");
        let env = burin_tui_util::test_env::EnvGuard::new(&["HOME"]);
        env.set("HOME", &home_alias);
        let link = temp.path().join("external-root");
        std::os::unix::fs::symlink(&home, &link).expect("root symlink");
        let (granted, rejected) = partition_external_roots(&[link.to_str().unwrap().to_string()]);
        assert!(granted.is_empty(), "{granted:?}");
        assert_eq!(rejected.len(), 1);
        assert!(rejected[0].problem.contains("home directory"), "{rejected:?}");
        let narrow = home.join("project");
        std::fs::create_dir(&narrow).expect("project dir");
        let (granted, rejected) = partition_external_roots(&[narrow.to_str().unwrap().to_string()]);
        assert_eq!(granted.len(), 1);
        assert!(rejected.is_empty(), "{rejected:?}");
    }

    /// A saved entry is ignored like a new one, however it is written. A folder
    /// above Burin's may be granted.
    #[test]
    fn burins_own_folder_is_never_granted() {
        let temp = tempfile::TempDir::new().expect("tempdir");
        let parent = temp.path().join("parent");
        let own = parent.join("own");
        std::fs::create_dir_all(own.join("skills")).expect("own folder");
        let env = burin_tui_util::test_env::EnvGuard::new(&["BURIN_HOME"]);
        env.set("BURIN_HOME", &own);
        #[allow(unused_mut)]
        let mut refused = vec![own.clone(), own.join("skills"), own.join("not-there-yet")];
        #[cfg(unix)]
        {
            let link = temp.path().join("link");
            std::os::unix::fs::symlink(&own, &link).expect("symlink");
            refused.push(link);
        }
        for path in refused {
            let (granted, rejected) = partition_external_roots(&[path.to_str().unwrap().into()]);
            assert!(granted.is_empty(), "{}: {granted:?}", path.display());
            assert_eq!(rejected[0].problem, "Burin's own folder can't be opened to the assistant.");
        }
        let (granted, rejected) = partition_external_roots(&[parent.to_str().unwrap().into()]);
        assert_eq!(granted.len(), 1, "{rejected:?}");
    }

    #[test]
    fn a_read_root_inside_the_project_is_refused() {
        let project = tempfile::TempDir::new().expect("tempdir");
        std::fs::create_dir(project.path().join("docs")).expect("docs dir");
        let outside = tempfile::TempDir::new().expect("tempdir");
        for raw in ["docs", ".", ""] {
            let error = resolve_external_read_root(project.path(), raw).unwrap_err();
            assert!(error.to_string().contains("already readable"), "{raw}: {error}");
        }
        let nested = project.path().join("docs").join("deep");
        std::fs::create_dir_all(&nested).expect("nested dir");
        for raw in ["..", "../..", project.path().to_str().unwrap()] {
            let error = resolve_external_read_root(&nested, raw).unwrap_err();
            assert!(error.to_string().contains("contains the project"), "{raw}: {error}");
        }
        assert!(resolve_external_read_root(project.path(), outside.path().to_str().unwrap()).is_ok());
    }

    /// The engine's answer is the session's answer: read from the user file
    /// through the same merge.
    #[test]
    fn declared_roots_are_read_from_the_user_policy_file() {
        let temp = tempfile::TempDir::new().expect("tempdir");
        let user_policy = temp.path().join("permission-policy.json");
        std::fs::write(
            &user_policy,
            serde_json::to_string(&json!({
                "version": 1,
                "rules": [],
                "external_roots": ["/Users/someone-else/projects/fixture", "/"],
            }))
            .unwrap(),
        )
        .expect("write policy");
        let paths = PolicyFilePaths {
            user_policy,
            workspace_trust: temp.path().join("workspace-trust.json"),
        };
        assert_eq!(
            declared_external_read_roots(&paths),
            vec!["/Users/someone-else/projects/fixture".to_string()]
        );
    }
}
