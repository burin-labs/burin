//! The permissions command's persisted grant must reach Harn's evaluator and
//! file builtins, including native Windows canonicalization and junctions.

use crate::{evaluate_permission_policy, SandboxConfig};
use burin_tui_permissions::{
    permission_policy::{declared_external_read_roots, PolicyFilePaths, TrustLevel},
    ActionArgs,
};
use harn_vm::orchestration::{scope_execution_policy, CapabilityPolicy, SandboxProfile};
use serde_json::{json, Value};
use std::path::Path;

fn link_directory(target: &Path, link: &Path) {
    #[cfg(unix)]
    std::os::unix::fs::symlink(target, link).expect("directory symlink");
    #[cfg(windows)]
    assert!(std::process::Command::new("cmd")
        .args(["/C", "mklink", "/J"])
        .arg(link)
        .arg(target)
        .status()
        .expect("create directory junction")
        .success());
}

#[tokio::test(flavor = "current_thread")]
async fn declared_read_roots_reach_explain_and_builtins_without_broad_alias_grants() {
    harn_stdlib::install().expect("install the pinned Harn standard library");
    let temp = tempfile::tempdir().unwrap();
    let workspace = temp.path().join("workspace");
    let home = temp.path().join("home");
    let outside = home.join("fixture");
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::create_dir_all(&outside).unwrap();
    let file = outside.join("existing.txt");
    std::fs::write(&file, "EXTERNAL-READ-OK").unwrap();
    let ungranted = temp.path().join("ungranted.txt");
    std::fs::write(&ungranted, "UNGRANTED-CONTROL").unwrap();
    let alias = temp.path().join("fixture-alias");
    let home_alias = temp.path().join("home-alias");
    let drive_alias = temp.path().join("drive-alias");
    link_directory(&outside, &alias);
    link_directory(&home, &home_alias);
    let drive = temp.path().ancestors().last().unwrap();
    link_directory(drive, &drive_alias);

    let env = burin_tui_util::test_env::EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_PERMISSION_POLICY_USER_PATH",
        "BURIN_WORKSPACE_TRUST_PATH",
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
    ]);
    env.set("HOME", &home_alias);
    env.set("USERPROFILE", &home_alias);
    env.set("BURIN_HOME", home.join(".burin"));
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set(
        "BURIN_PERMISSION_POLICY_USER_PATH",
        home.join("permission-policy.json"),
    );
    env.set(
        "BURIN_WORKSPACE_TRUST_PATH",
        home.join("workspace-trust.json"),
    );
    env.set("HARN_PROJECT_ROOT", &workspace);
    env.set("HARN_STATE_DIR", workspace.join(".harn"));
    let command = |verb: &str, args: Vec<String>| {
        burin_tui_permissions::run_permissions_with_evaluator(
            workspace.to_str().unwrap(),
            &ActionArgs::new(Some(verb.into()), args),
            evaluate_permission_policy,
            Some(TrustLevel::Trusted),
        )
    };
    let add = |path: &Path| command("add-read-root", vec![path.to_str().unwrap().into()]);
    #[cfg(windows)]
    {
        let verbatim = std::fs::canonicalize(&outside).unwrap();
        assert!(verbatim.to_str().unwrap().starts_with(r"\\?\"));
        assert!(
            burin_tui_util::sandbox_roots::validate_external_read_root(
                "external_roots",
                verbatim.to_str().unwrap(),
                None,
            )
            .is_err(),
            "the original canonical spelling must reproduce the refusal"
        );
    }
    for broad in [
        drive,
        drive_alias.as_path(),
        home.as_path(),
        home_alias.as_path(),
    ] {
        let error = add(broad).expect_err("a broad root or its alias must be refused");
        assert!(error.to_string().contains("too broad"), "{error}");
    }
    let added = add(&outside).expect("normal existing directory");
    let resolved = added["root"].as_str().expect("resolved grant").to_string();
    let via_alias = add(&alias).expect("narrow directory alias");
    assert_eq!(via_alias["external_roots"], json!([resolved]));
    assert_eq!(
        std::fs::canonicalize(&resolved).unwrap(),
        std::fs::canonicalize(&outside).unwrap()
    );

    for path in [&file, &alias.join("existing.txt")] {
        for (tool, expected) in [("look", "allow"), ("edit", "deny")] {
            let answer = command(
                "explain",
                vec![
                    "--tool".into(),
                    tool.into(),
                    "--path".into(),
                    path.to_str().unwrap().into(),
                ],
            )
            .expect("explain through Harn");
            assert_eq!(answer["decision"]["action"], expected, "{answer}");
        }
    }
    let roots = declared_external_read_roots(&PolicyFilePaths::from_host());
    assert_eq!(roots, vec![resolved]);
    let files = json!([file, alias.join("existing.txt")]);
    let control = json!(workspace.join("write-control.txt"));
    let ungranted_json = json!(ungranted);
    // Use Burin's actual projection, then Harn's scoped builtin owner. Windows
    // cannot start the product's OS-hardened profile; this does not relax that
    // startup requirement or claim child-process confinement.
    for granted in [false, true] {
        let projected = crate::sandbox::acp_sandbox_config(
            SandboxConfig {
                external_read_roots: if granted { roots.clone() } else { Vec::new() },
                ..Default::default()
            },
            &[],
            &workspace,
        );
        for root in &roots {
            assert_eq!(projected.read_only_roots.contains(root), granted);
        }
        let source = format!(
            r#"
fn main(harness: Harness) {{
harness.fs.write_text({control}, "WORKSPACE-WRITE-OK")
assert(harness.fs.read_text({control}) == "WORKSPACE-WRITE-OK")
for path in {files} {{
  const readable = try {{ harness.fs.read_text(path) == "EXTERNAL-READ-OK" }} catch (_) {{ false }}
  assert(readable == {granted}, path)
  const write_refused = try {{ harness.fs.write_text(path, "forbidden"); false }} catch (_) {{ true }}
  assert(write_refused, path)
}}
const ungranted_refused = try {{ harness.fs.read_text({ungranted_json}); false }} catch (_) {{ true }}
assert(ungranted_refused)
}}
"#
        );
        let policy = CapabilityPolicy {
            workspace_roots: vec![workspace.to_str().unwrap().into()],
            read_only_roots: projected.read_only_roots,
            sandbox_profile: SandboxProfile::WorkspacePaths,
            ..Default::default()
        };
        scope_execution_policy(policy, async {
            let mut vm = harn_vm::new_vm();
            harn_vm::register_vm_stdlib(&mut vm);
            let main = vm
                .load_module_callable_from_source(
                    workspace.join("read-root-probe.harn"),
                    &source,
                    "main",
                )
                .await
                .expect("compile the builtin probe")
                .expect("probe main");
            vm.call_closure_pub(&main, &[harn_vm::Harness::real().into_vm_value()])
                .await
                .expect("actual scoped builtin assertions");
        })
        .await;
    }
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "EXTERNAL-READ-OK");
    assert_eq!(
        std::fs::read_to_string(&ungranted).unwrap(),
        "UNGRANTED-CONTROL"
    );
    let removed: Value = command("remove-read-root", vec![alias.to_str().unwrap().into()]).unwrap();
    assert_eq!(removed["external_roots"], json!([]));
    for link in [&alias, &home_alias, &drive_alias] {
        #[cfg(windows)]
        std::fs::remove_dir(link).unwrap();
        #[cfg(unix)]
        std::fs::remove_file(link).unwrap();
    }
}
