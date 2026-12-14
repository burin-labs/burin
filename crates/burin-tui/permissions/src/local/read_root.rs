//! `permissions add-read-root` / `remove-read-root`: declare or withdraw a
//! directory outside the workspace the agent may read and never write
//! (bc#9380).

use anyhow::{anyhow, Result};
use serde_json::{json, Value};

use crate::permission_policy as policy;
use crate::permission_policy::Layer;

use super::{layer_arg, resolve_relative, usage_err};

/// The directory argument of `add-read-root` / `remove-read-root`, and a
/// refusal of `--layer workspace`.
///
/// Named `add-read-root` rather than folded into `add`: `add` writes a RULE
/// (`allow|ask|deny` plus matchers), and a read root is not a rule. It is one
/// entry in the document's `external_roots`, which the engine projects into
/// three gates at once. The hyphenated verb follows `import-opencode`.
fn read_root_arg(args: &[String], verb: &str) -> Result<String> {
    if layer_arg(args).is_some_and(|layer| layer != Layer::User) {
        return Err(usage_err(&format!(
            "permissions {verb} writes the user policy only; a workspace policy cannot grant \
             the agent a directory outside the workspace"
        )));
    }
    let mut skip_next = false;
    for arg in args {
        if skip_next {
            skip_next = false;
            continue;
        }
        if arg == "--layer" {
            skip_next = true;
            continue;
        }
        if !arg.starts_with("--") {
            return Ok(arg.clone());
        }
    }
    Err(usage_err(&format!(
        "permissions {verb} requires a directory"
    )))
}

/// `permissions add-read-root <dir>`: let the agent read one directory outside
/// the workspace, and never write it.
///
/// Canonicalized here so the stored root is the path every gate resolves to,
/// and validated with the same check the effective policy applies, so a root
/// this command accepts is a root the session honors.
pub(super) fn permissions_add_read_root(project_root: &str, args: &[String]) -> Result<Value> {
    let raw = read_root_arg(args, "add-read-root")?;
    let root = policy::resolve_external_read_root(std::path::Path::new(project_root), &raw)
        .map_err(|error| usage_err(&error.to_string()))?;
    let doc = policy::add_external_root(project_root, &root)?;
    Ok(read_root_result(
        project_root,
        &root,
        &doc,
        format!(
            "The agent can now read {root} and cannot write it. This applies to every workspace."
        ),
    ))
}

/// `permissions remove-read-root <dir>`. Matches the stored root exactly after
/// canonicalizing when the directory still exists, so a root whose directory
/// was deleted can still be removed by the spelling `permissions list` shows.
pub(super) fn permissions_remove_read_root(project_root: &str, args: &[String]) -> Result<Value> {
    let raw = read_root_arg(args, "remove-read-root")?;
    let candidate = resolve_relative(project_root, &raw);
    let root = dunce::canonicalize(&candidate)
        .unwrap_or(candidate)
        .to_string_lossy()
        .into_owned();
    let (doc, removed) = policy::remove_external_root(project_root, &root)?;
    if !removed {
        return Err(anyhow!("{root} is not a declared read root"));
    }
    Ok(read_root_result(
        project_root,
        &root,
        &doc,
        format!("The agent can no longer read {root}."),
    ))
}

fn read_root_result(
    project_root: &str,
    root: &str,
    doc: &policy::PolicyDocument,
    line: String,
) -> Value {
    json!({
        "layer": Layer::User.as_str(),
        "path": policy::path_for_layer(project_root, Layer::User).to_string_lossy(),
        "root": root,
        "external_roots": doc.external_roots.clone().unwrap_or_default(),
        "summary": [line],
    })
}

#[cfg(test)]
mod tests {
    use super::super::run_permissions;
    use super::super::tests::{action, temp_project, trusted_env};
    use serde_json::{json, Value};

    /// `add-read-root` edits one field of a document the IDE also writes.
    /// Everything else in the file must come back as it went in, and a file
    /// this build cannot read in full is refused rather than rewritten, so a
    /// field it does not know is never silently dropped.
    #[test]
    fn add_read_root_keeps_every_other_field_and_refuses_what_it_cannot_round_trip() {
        let project = temp_project("readroot");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();
        let user_path = project.join("home").join("permission.json");
        let outside_guard = tempfile::TempDir::new().expect("outside tempdir");
        let outside = outside_guard.path().to_path_buf();
        let canonical = dunce::canonicalize(&outside)
            .expect("canonical")
            .to_string_lossy()
            .into_owned();

        let before = json!({
            "version": 1,
            "rules": [{
                "id": "deny-env",
                "action": "deny",
                "match": { "path": "**/.env*" },
                "reason": "keep secrets out",
                "source": "tui-command",
                "created_at": "2026-01-01T00:00:00.000Z"
            }],
            "auto_approve": ["look"],
            "write_path_allowlist": ["src/**"],
            "external_roots": ["/opt/already/declared"],
            "allow_sensitive_paths": false,
            "repeat_limit": 4,
            "repeat_action": "ask"
        });
        std::fs::write(&user_path, serde_json::to_string(&before).unwrap()).expect("write user");

        let added = run_permissions(
            &root,
            &action("add-read-root", &[outside.to_str().unwrap()]),
        )
        .expect("add-read-root");
        assert_eq!(added["root"], json!(canonical));

        let after: Value =
            serde_json::from_str(&std::fs::read_to_string(&user_path).unwrap()).unwrap();
        let mut expected = before.clone();
        expected["external_roots"] = json!(["/opt/already/declared", canonical]);
        assert_eq!(after, expected, "only external_roots may change");

        // Idempotent: a second add does not duplicate the entry.
        run_permissions(
            &root,
            &action("add-read-root", &[outside.to_str().unwrap()]),
        )
        .expect("second add");
        let again: Value =
            serde_json::from_str(&std::fs::read_to_string(&user_path).unwrap()).unwrap();
        assert_eq!(again, expected);

        // Remove restores the original document.
        run_permissions(
            &root,
            &action("remove-read-root", &[outside.to_str().unwrap()]),
        )
        .expect("remove-read-root");
        let removed: Value =
            serde_json::from_str(&std::fs::read_to_string(&user_path).unwrap()).unwrap();
        assert_eq!(removed, before);

        // A field this build does not know: refused, file untouched.
        let foreign = json!({ "version": 1, "rules": [], "ide_only_setting": true });
        let foreign_text = serde_json::to_string(&foreign).unwrap();
        std::fs::write(&user_path, &foreign_text).expect("write foreign");
        let refused = run_permissions(
            &root,
            &action("add-read-root", &[outside.to_str().unwrap()]),
        )
        .expect_err("an unreadable document must not be rewritten");
        assert!(
            refused.to_string().contains("ide_only_setting"),
            "{refused}"
        );
        assert_eq!(std::fs::read_to_string(&user_path).unwrap(), foreign_text);

        let _ = std::fs::remove_dir_all(&project);
    }

    /// The refusals, each against a directory that exists, so the error is the
    /// validation and not a missing path.
    #[test]
    fn add_read_root_refuses_the_workspace_layer_broad_roots_and_files() {
        let project = temp_project("readroot-refuse");
        let _env = trusted_env(&project);
        let root = project.to_string_lossy().into_owned();
        let outside_guard = tempfile::TempDir::new().expect("outside tempdir");
        let outside = outside_guard.path().to_path_buf();
        let inside = project.join("docs");
        std::fs::create_dir_all(&inside).expect("mkdir");
        let file = project.join("a-file.txt");
        std::fs::write(&file, "x").expect("write file");

        let workspace = run_permissions(
            &root,
            &action(
                "add-read-root",
                &[outside.to_str().unwrap(), "--layer", "workspace"],
            ),
        )
        .expect_err("workspace layer");
        assert!(
            workspace.to_string().contains("user policy only"),
            "{workspace}"
        );

        let inside_refused =
            run_permissions(&root, &action("add-read-root", &["docs"])).expect_err("inside");
        assert!(
            inside_refused.to_string().contains("already readable"),
            "{inside_refused}"
        );

        let broad_root = project.ancestors().last().unwrap().to_str().unwrap();
        let broad = run_permissions(&root, &action("add-read-root", &[broad_root]))
            .expect_err("broad root");
        assert!(broad.to_string().contains("too broad"), "{broad}");

        let not_dir = run_permissions(&root, &action("add-read-root", &[file.to_str().unwrap()]))
            .expect_err("file");
        assert!(not_dir.to_string().contains("not a directory"), "{not_dir}");

        let missing = run_permissions(&root, &action("add-read-root", &[])).expect_err("no dir");
        assert!(
            missing.to_string().contains("requires a directory"),
            "{missing}"
        );

        let _ = std::fs::remove_dir_all(&project);
    }
}
