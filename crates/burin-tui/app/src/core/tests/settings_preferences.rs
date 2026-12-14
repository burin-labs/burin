//! The `/settings` rows for the terminal's display preferences: transcript
//! density and status-line detail. Split from `keyboard.rs`, which sits at
//! the file-length cap.

use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_input::{ChordResolver, KeyMap};
use burin_tui_state::Overlay;
use ratatui::crossterm::event::KeyCode;
/// bc#8751 review: the Transcript density and Status line rows were inert
/// from `/settings`. Their surface said Session, so the adjust routed to the
/// pane, which does not own either value and returned `None`; the arm that
/// applies and persists them was unreachable. Density's `ctrl+t` binding
/// worked, which is why nobody noticed. This drives the real key path — the
/// right arrow on the focused row — and asserts the live value moved AND the
/// leaf landed in the file, for both rows.
#[test]
fn settings_overlay_adjusts_and_persists_the_display_preferences() {
    use crate::core::SettingsFieldId;
    use burin_tui_state::{StatusLineDetail, TranscriptDensity};
    use burin_tui_util::tui_preference;

    let _guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_HOME"]);
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    std::env::set_var("BURIN_HOME", dir.path());
    let config_path = dir.path().join("config.json");

    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new();
    app.open_overlay(Overlay::Settings);
    let map = KeyMap::defaults();
    let mut resolver = ChordResolver::new(&map);

    // Density: Standard -> Full on a right arrow.
    assert_eq!(app.ui.density(), TranscriptDensity::Standard);
    app.overlay_data
        .settings
        .focus_field(SettingsFieldId::Density);
    assert_eq!(
        app.overlay_data.settings.focused_id(),
        Some(SettingsFieldId::Density)
    );
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Right));
    assert_eq!(action, Action::SettingsAdjust(1));
    apply_action(&mut app, &transport, action).expect("adjust density");
    assert_eq!(
        app.ui.density(),
        TranscriptDensity::Full,
        "live value moved"
    );
    assert_eq!(
        app.overlay_data.settings.runtime.density,
        TranscriptDensity::Full,
        "the row mirrors the new value"
    );
    assert_eq!(
        tui_preference::load::<TranscriptDensity>(Some(&config_path)),
        TranscriptDensity::Full,
        "tui.transcriptDensity persisted"
    );

    // Status line: Standard -> Simplified on a left arrow (the quieter end).
    assert_eq!(app.ui.status_line_detail(), StatusLineDetail::Standard);
    app.overlay_data
        .settings
        .focus_field(SettingsFieldId::StatusLine);
    let action = resolve_key(&app, &mut resolver, press(KeyCode::Left));
    assert_eq!(action, Action::SettingsAdjust(-1));
    apply_action(&mut app, &transport, action).expect("adjust status line");
    assert_eq!(
        app.ui.status_line_detail(),
        StatusLineDetail::Simplified,
        "live value moved"
    );
    assert_eq!(
        app.overlay_data.settings.runtime.status_line_detail,
        StatusLineDetail::Simplified,
        "the row mirrors the new value"
    );
    assert_eq!(
        tui_preference::load::<StatusLineDetail>(Some(&config_path)),
        StatusLineDetail::Simplified,
        "tui.statusLine persisted"
    );
    // The two leaves share one block; writing the second kept the first.
    assert_eq!(
        tui_preference::load::<TranscriptDensity>(Some(&config_path)),
        TranscriptDensity::Full
    );

    // Each end clamps rather than wraps: another left on Simplified stays.
    apply_action(&mut app, &transport, Action::SettingsAdjust(-1)).expect("clamp");
    assert_eq!(app.ui.status_line_detail(), StatusLineDetail::Simplified);
}
