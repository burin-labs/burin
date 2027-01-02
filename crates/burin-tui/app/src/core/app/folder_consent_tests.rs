use super::*;
use crate::core::{apply_action, resolve_key, Action};
use burin_tui_engine::ChannelTransport;
use burin_tui_util::test_env::EnvGuard;
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use std::fs;
use std::path::Path;

struct Fixture {
    _guard: EnvGuard,
    _dir: tempfile::TempDir,
    home: PathBuf,
}

impl Fixture {
    /// A fake home with two repositories and a repository inside each kind of
    /// personal folder, so the card's list is the discovery rule's answer.
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        let home = std::fs::canonicalize(dir.path()).unwrap().join("home");
        for repo in [
            "projects/app",
            "work/site",
            "Documents/old-repo",
            "Downloads/zip-repo",
            "Library/Caches/repo",
            ".ollama/repo",
            "models/repo",
        ] {
            fs::create_dir_all(home.join(repo).join(".git")).unwrap();
        }
        let guard = EnvGuard::new(&[
            "HOME",
            "USERPROFILE",
            "BURIN_HOME",
            "BURIN_WORKSPACE_TRUST_PATH",
        ]);
        guard.set("HOME", &home);
        guard.set("USERPROFILE", &home);
        guard.set("BURIN_HOME", home.join(".burin"));
        Self {
            _guard: guard,
            _dir: dir,
            home,
        }
    }

    fn app(&self) -> App {
        let mut app = App::new_with_project_root(
            self.home
                .join(".burin/assistant-workspace")
                .to_str()
                .unwrap(),
        );
        app.session_id = Some("folder-consent-test".into());
        app.enable_folder_consent();
        assert!(app.offer_folder_consent());
        app
    }

    fn ledger(&self) -> PathBuf {
        self.home.join(".burin/workspace-trust.json")
    }

    fn consented(&self) -> Vec<PathBuf> {
        folder_consent::consented_folders_at(&self.ledger(), Some(&self.home))
    }
}

fn labels(app: &App) -> Vec<String> {
    app.approval
        .as_ref()
        .unwrap()
        .request
        .options
        .iter()
        .map(|option| option.label.clone())
        .collect()
}

fn select(app: &mut App, transport: &ChannelTransport, index: usize) {
    while app.approval.as_ref().unwrap().state.selected() > index {
        apply_action(app, transport, Action::ModalUp).unwrap();
    }
    while app.approval.as_ref().unwrap().state.selected() < index {
        apply_action(app, transport, Action::ModalDown).unwrap();
    }
}

fn screen(app: &App, width: u16) -> String {
    let mut terminal =
        ratatui::Terminal::new(ratatui::backend::TestBackend::new(width, 40)).unwrap();
    terminal
        .draw(|frame| {
            crate::view::draw(
                frame,
                &app.view(),
                &burin_tui_render::RenderConfig::default(),
            );
        })
        .unwrap();
    terminal
        .backend()
        .buffer()
        .content
        .chunks(usize::from(width))
        .map(|row| row.iter().map(|cell| cell.symbol()).collect::<String>())
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn the_card_lists_found_repositories_and_never_a_personal_folder() {
    let fx = Fixture::new();
    let app = fx.app();
    assert_eq!(
        labels(&app),
        vec![
            "[x] ~/projects/app",
            "[x] ~/work/site",
            translate("Yes, use the checked folders"),
            translate("No, keep Burin out of my folders"),
        ]
    );
    let pending = app.approval.as_ref().unwrap();
    assert_eq!(
        pending.state.selected_option(&pending.request).unwrap().id,
        FOLDER_CONSENT_NO,
        "a reflexive Enter must not be how folders become writable"
    );
    let shown = screen(&app, 80);
    assert!(
        shown.contains(translate("Choose the folders to read and edit")),
        "{shown}"
    );
    assert!(shown.contains(translate("Folders")), "{shown}");
    assert!(
        !shown.contains(translate("Tool approval required")),
        "{shown}"
    );
    // Esc asks again next launch, so the footer must not promise a denial.
    assert!(
        shown.contains("Esc ask later") && !shown.contains("Esc deny"),
        "{shown}"
    );
    for label in labels(&app) {
        assert!(shown.contains(&label), "{label}: {shown}");
    }
    for personal in [
        "Documents",
        "Downloads",
        "Library",
        ".ollama",
        "models/repo",
    ] {
        assert!(
            !shown.contains(&format!("~/{personal}")),
            "{personal}: {shown}"
        );
    }
}

#[test]
fn enter_on_a_folder_unchecks_it_and_yes_saves_only_the_checked_ones() {
    let fx = Fixture::new();
    let (transport, mut requests) = ChannelTransport::for_test();
    let mut app = fx.app();
    select(&mut app, &transport, 1);
    apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
    assert_eq!(labels(&app)[1], "[ ] ~/work/site");
    assert_eq!(app.approval.as_ref().unwrap().state.selected(), 1);
    assert!(fx.consented().is_empty(), "toggling saves nothing");

    let typed = vec![serde_json::json!({"type": "text", "text": "typed early"})];
    app.enqueue_prompt(
        "typed early",
        typed,
        None,
        Default::default(),
        crate::core::app::queued_prompts::PromptQueueOrigin::New,
    );
    select(&mut app, &transport, 2);
    apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
    assert!(app.approval.is_none());
    assert_eq!(app.composer.text(), "typed early", "handed back, not lost");
    assert_eq!(fx.consented(), vec![fx.home.join("projects/app")]);
    assert!(
        app.restart_harn_requested,
        "the session reconnects to mount them"
    );
    assert!(
        requests.try_recv().is_err(),
        "a local card never replies on the wire"
    );

    let mut next = App::new_with_project_root(fx.home.to_str().unwrap());
    next.enable_folder_consent();
    assert!(
        !next.offer_folder_consent(),
        "an answered card does not return"
    );
}

#[test]
fn no_saves_the_answer_and_no_folder_and_escape_saves_nothing() {
    let fx = Fixture::new();
    let (transport, _) = ChannelTransport::for_test();
    let mut app = fx.app();
    apply_action(&mut app, &transport, Action::ModalDismiss).unwrap();
    assert!(app.approval.is_none());
    assert!(!folder_consent::consent_answered_at(&fx.ledger()));

    let mut app = fx.app();
    apply_action(&mut app, &transport, Action::ModalConfirm).unwrap();
    assert!(folder_consent::consent_answered_at(&fx.ledger()));
    assert!(fx.consented().is_empty());
    assert!(!app.restart_harn_requested);
}

#[test]
fn enter_over_a_draft_does_not_answer_the_card() {
    let fx = Fixture::new();
    let (transport, _) = ChannelTransport::for_test();
    let mut app = fx.app();
    select(&mut app, &transport, 2);
    app.composer.set_text("keep my draft");
    let map = burin_tui_input::KeyMap::defaults();
    let mut resolver = burin_tui_input::ChordResolver::new(&map);
    let action = resolve_key(
        &app,
        &mut resolver,
        KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE),
    );
    assert_eq!(action, Action::Ignore);
    assert!(fx.consented().is_empty());
    assert!(Path::new(&fx.home).is_dir());
}

/// A folder the agent added mid-turn mounts only after a reconnect, and a
/// reconnect mid-turn would kill the reply, so it waits for the turn to end.
/// The typed words a fresh prompt records replace the last turn's; a message
/// typed while the turn runs adds to them.
#[test]
fn a_folder_edit_reconnects_once_the_turn_ends() {
    let fx = Fixture::new();
    let mut app = fx.app();
    app.approval = None;
    let controls = app.host_session_controls.clone();

    app.note_typed_words("add ~/work/site");
    app.active_prompt_id = Some(7);
    app.note_typed_words("and ~/projects/app");
    assert_eq!(
        controls.typed_words(),
        vec!["add ~/work/site", "and ~/projects/app"]
    );

    controls.mark_folders_changed();
    assert!(
        !app.offer_folder_consent(),
        "no reconnect while the reply runs"
    );
    assert!(!app.restart_harn_requested);

    app.active_prompt_id = None;
    assert!(app.offer_folder_consent());
    assert!(
        app.restart_harn_requested,
        "the turn ended, so the new list mounts"
    );
    assert!(
        !controls.take_folders_changed(),
        "one change, one reconnect"
    );

    app.note_typed_words("what next?");
    assert_eq!(controls.typed_words(), vec!["what next?"]);
}
