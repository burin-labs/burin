use super::*;

use burin_tui_permissions::permission_policy::folder_consent;

fn refusal(r: &BurinHostResponder, name: &str, folder: &str) -> String {
    match r.respond(
        "host/call",
        &json!({ "name": name, "args": { "folder": folder } }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_INVALID_PARAMS);
            message
        }
        other => panic!("expected a refusal, got {other:?}"),
    }
}

/// The folder list is an authority key. The agent's tool changes it only for
/// a folder the person typed into the composer this turn: a path the model
/// read in a repository file reaches the tool call but not the typed words,
/// so it changes nothing, and neither does a typed home folder.
#[test]
fn folder_edits_need_the_persons_typed_words_and_never_reach_home() {
    let temp = TempDir::new().unwrap();
    let home = std::fs::canonicalize(temp.path()).unwrap();
    let env = EnvGuard::new(&["HOME", "BURIN_HOME"]);
    env.set("HOME", &home);
    env.set("BURIN_HOME", home.join(".burin"));
    for folder in ["projects/app", "outside/secret"] {
        std::fs::create_dir_all(home.join(folder)).unwrap();
    }
    let config = HostConfig {
        consented_folders: true,
        ..Default::default()
    };
    let r = BurinHostResponder::with_config(home.join(".burin/assistant-workspace"), config);
    let controls = r.session_controls();

    // An injected instruction: the model read "add ~/outside/secret" in a file.
    controls.note_typed_words("summarize ~/projects/app/NOTES.md", true);
    let message = refusal(&r, "folders.add", "~/outside/secret");
    assert!(message.contains("has not typed"), "{message}");
    assert!(folder_consent::consented_folders().is_empty());
    assert!(!controls.take_folders_changed());

    // Home is refused even when the person typed it.
    controls.note_typed_words("add ~/ to your folders", true);
    let message = refusal(&r, "folders.add", "~/");
    assert!(message.contains("home folder"), "{message}");
    assert!(folder_consent::consented_folders().is_empty());

    // The person's own words: added, and the client is told to reconnect.
    controls.note_typed_words("please add `~/projects/app`.", true);
    let added = host_call(&r, "folders.add", json!({ "folder": "~/projects/app" }));
    assert_eq!(added["changed"], json!(true));
    assert_eq!(
        folder_consent::consented_folders(),
        vec![home.join("projects/app")]
    );
    assert!(controls.take_folders_changed());

    // A new turn's words replace the last turn's: the old path no longer counts.
    controls.note_typed_words("what is in my folders?", true);
    let message = refusal(&r, "folders.remove", "~/projects/app");
    assert!(message.contains("has not typed"), "{message}");
    controls.note_typed_words("stop using", true);
    controls.note_typed_words(&format!("{}", home.join("projects/app").display()), false);
    let removed = host_call(&r, "folders.remove", json!({ "folder": "~/projects/app" }));
    assert_eq!(removed["changed"], json!(true));
    assert!(folder_consent::consented_folders().is_empty());

    // A project session offers no folder tool at all.
    let project = BurinHostResponder::new(home.join("projects/app"));
    assert!(project.capabilities().get("folders").is_none());
    assert!(r.capabilities().get("folders").is_some());
}

/// Headless has no consent card: `--project P --trust-workspace` is the
/// person's grant for P, so an assistant run pointed at P can start workers
/// there. Without the explicit trust nothing is granted, and home never is.
#[test]
fn an_explicitly_trusted_launch_folder_is_consented_for_the_session() {
    let temp = TempDir::new().unwrap();
    let home = std::fs::canonicalize(temp.path()).unwrap();
    let env = EnvGuard::new(&["HOME", "BURIN_HOME"]);
    env.set("HOME", &home);
    env.set("BURIN_HOME", home.join(".burin"));
    let project = home.join("work/repo");
    std::fs::create_dir_all(&project).unwrap();
    let listed = |root: &std::path::Path, trust: Option<TrustLevel>| {
        let config = HostConfig {
            consented_folders: true,
            explicit_workspace_trust: trust,
            ..Default::default()
        };
        let r = BurinHostResponder::with_config(root, config);
        host_call(&r, "folders.list", json!({}))["folders"].clone()
    };
    assert_eq!(
        listed(&project, Some(TrustLevel::Trusted)),
        json!(["~/work/repo"])
    );
    assert_eq!(listed(&project, None), json!([]));
    assert_eq!(listed(&project, Some(TrustLevel::Untrusted)), json!([]));
    assert_eq!(listed(&home, Some(TrustLevel::Trusted)), json!([]));
    // The ledger is untouched: the grant lasts only for this session.
    assert!(folder_consent::consented_folders().is_empty());
}
