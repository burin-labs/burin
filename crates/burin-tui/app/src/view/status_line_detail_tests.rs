//! Status-line detail proofs (bc#8751). The simplified status line is one
//! priority floor over the chrome's drop ladder; these render the real header
//! and hint bar through `draw` at both levels and name the chips that move.

use super::tests::draw_to_backend_with;
use super::*;
use crate::core::App;

#[test]
fn default_mode_and_theme_do_not_crowd_the_header() {
    let mut app = App::new();
    let header = |app: &App| {
        let model = app.view();
        let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false);
        let terminal = draw_to_backend_with(&model, &config, 200, 8);
        let buffer = terminal.backend().buffer();
        (0..buffer.area.width)
            .map(|x| buffer[(x, 0)].symbol().to_string())
            .collect::<String>()
    };
    let normal = header(&app);
    assert!(!normal.contains("mode: agent"), "{normal}");
    assert!(!normal.contains("theme: auto"), "{normal}");
    assert!(
        normal.contains("model:") && normal.contains("idle"),
        "{normal}"
    );
    app.runtime.set_mode(burin_tui_state::AgentMode::Plan);
    let plan = header(&app);
    assert!(plan.contains("mode: plan"), "{plan}");
}

/// bc#8751: the simplified status line keeps what the session is doing and
/// drops how it is configured. This is the product path — the real header
/// through `draw` — at both levels, wide enough that nothing drops for width,
/// so every difference between the two rows is the setting's doing.
#[test]
fn simplified_status_line_drops_configuration_chips_and_keeps_the_session() {
    let mut app = App::new();
    app.runtime.set_mode(burin_tui_state::AgentMode::Plan);
    let mut model = app.view();
    model.build_identity = "v9.9.9 abc1234";
    model.theme = "dark";
    let row = |detail: burin_tui_state::StatusLineDetail, y: u16| -> String {
        let config = RenderConfig::resolve(false, model.theme, model.runtime.mode(), false)
            .with_status_line_detail(detail);
        let terminal = draw_to_backend_with(&model, &config, 200, 8);
        let buffer = terminal.backend().buffer();
        (0..buffer.area.width)
            .map(|x| buffer[(x, y)].symbol().to_string())
            .collect()
    };

    let standard = row(burin_tui_state::StatusLineDetail::Standard, 0);
    for chip in ["burin", "mode:", "model:", "idle", "theme: dark", "v9.9.9"] {
        assert!(
            standard.contains(chip),
            "standard header lacks {chip:?}:\n{standard}"
        );
    }

    let simplified = row(burin_tui_state::StatusLineDetail::Simplified, 0);
    for chip in ["burin", "mode:", "model:", "idle"] {
        assert!(
            simplified.contains(chip),
            "simplified header lost {chip:?}:\n{simplified}"
        );
    }
    for chip in ["theme:", "v9.9.9"] {
        assert!(
            !simplified.contains(chip),
            "simplified header still shows {chip:?}:\n{simplified}"
        );
    }
    assert!(
        !simplified.contains('\u{2026}'),
        "a chosen drop must not read as overflow:\n{simplified}"
    );

    // The hint bar is the last row: it loses the density hint and nothing else.
    let standard_hints = row(burin_tui_state::StatusLineDetail::Standard, 7);
    let simplified_hints = row(burin_tui_state::StatusLineDetail::Simplified, 7);
    assert!(
        standard_hints.contains("ctrl+t: density"),
        "{standard_hints}"
    );
    assert!(
        !simplified_hints.contains("ctrl+t: density"),
        "{simplified_hints}"
    );
    for hint in ["enter: send", "ctrl+c: quit", "esc: cancel"] {
        assert!(
            simplified_hints.contains(hint),
            "simplified hints lost {hint:?}:\n{simplified_hints}"
        );
    }
}
