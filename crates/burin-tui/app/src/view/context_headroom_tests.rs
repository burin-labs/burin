//! Render proofs for the latest Harn-measured request in the persistent header.

use super::tests::{draw_to_backend, draw_to_backend_with};
use crate::core::App;
use burin_tui_render::RenderConfig;
use burin_tui_state::ContextTokenBreakdown;

fn measured_context(model: &str) -> ContextTokenBreakdown {
    ContextTokenBreakdown {
        provider: "fixture".to_string(),
        model: model.to_string(),
        call_id: "call-1".to_string(),
        iteration: 1,
        tool_format: "native".to_string(),
        segments: vec![],
        input_tokens: 45_000,
        output_budget_tokens: 5_000,
        context_tokens: 50_000,
        message_count: 1,
        native_tool_count: 0,
        provider_tool_count: 0,
    }
}

#[test]
fn header_shows_latest_measured_context_without_treating_session_spend_as_context() {
    let mut app = App::new();
    app.runtime
        .set_context_token_breakdown(measured_context("unknown-model"));
    let rendered = draw_to_backend(&app.view(), 180, 8).backend().to_string();
    assert!(
        rendered.contains("ctx 50k"),
        "the persistent header must show the latest Harn-measured request, not cumulative spend:\n{rendered}"
    );
    // With no known window there is no meter and no invented percentage.
    assert!(!rendered.contains('%'), "{rendered}");
}

#[test]
fn header_shows_remaining_window_and_hides_a_stale_model_measurement() {
    let mut app = App::new();
    app.host_session_controls
        .set_selected_model("fixture", "current", 200_000, Some("native"));
    app.runtime
        .set_context_token_breakdown(measured_context("current"));
    let rendered = draw_to_backend(&app.view(), 180, 8).backend().to_string();
    assert!(
        rendered
            .contains("ctx \u{25b0}\u{25b0}\u{25b1}\u{25b1}\u{25b1}\u{25b1}\u{25b1}\u{25b1} 25%"),
        "{rendered}"
    );
    let narrow = draw_to_backend(&app.view(), 80, 8).backend().to_string();
    assert!(
        narrow.contains("ctx 25%") || narrow.contains("25%"),
        "the context meter must survive an 80-column header:\n{narrow}"
    );

    app.host_session_controls
        .set_selected_model("fixture", "other", 100_000, Some("native"));
    let rendered = draw_to_backend(&app.view(), 180, 8).backend().to_string();
    assert!(!rendered.contains("ctx "), "{rendered}");

    app.runtime.reset();
    let rendered = draw_to_backend(&app.view(), 180, 8).backend().to_string();
    assert!(!rendered.contains("ctx "), "{rendered}");
}

#[test]
fn accessible_layout_reads_latest_context_headroom() {
    let mut app = App::new();
    app.host_session_controls
        .set_selected_model("fixture", "current", 200_000, Some("native"));
    app.runtime
        .set_context_token_breakdown(measured_context("current"));
    let config = RenderConfig::resolve(false, "auto", app.runtime.mode(), true);
    let rendered = draw_to_backend_with(&app.view(), &config, 120, 12)
        .backend()
        .to_string();
    assert!(
        rendered.contains("[event] Latest context: 50k used, 150k left"),
        "the screen-reader layout must expose measured context headroom:\n{rendered}"
    );

    app.host_session_controls
        .set_selected_model("fixture", "other", 100_000, Some("native"));
    let stale = draw_to_backend_with(&app.view(), &config, 120, 12)
        .backend()
        .to_string();
    assert!(
        !stale.contains("Latest context"),
        "a model switch must not announce the previous model's context:\n{stale}"
    );

    app.host_session_controls
        .set_selected_model("fixture", "unknown-model", 0, Some("native"));
    app.runtime
        .set_context_token_breakdown(measured_context("unknown-model"));
    let unknown = draw_to_backend_with(&app.view(), &config, 120, 12)
        .backend()
        .to_string();
    assert!(
        unknown.contains("[event] Latest context: 50k used, limit unknown"),
        "the accessible status must not invent capacity:\n{unknown}"
    );

    let narrow = draw_to_backend_with(&app.view(), &config, 40, 12)
        .backend()
        .to_string();
    assert!(
        narrow.contains("[event] Latest context: 50k used, limit")
            && narrow.contains("unknown (reply reserved)."),
        "a narrow screen-reader status must wrap rather than truncate its value:\n{narrow}"
    );
}
