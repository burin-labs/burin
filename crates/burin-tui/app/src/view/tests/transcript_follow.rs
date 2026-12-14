use super::draw_to_backend;
use crate::core::{apply_action, Action, App};
use burin_tui_engine::ChannelTransport;
use burin_tui_render::FOLLOW_TRANSCRIPT_TAIL;
use burin_tui_state::MessageRole;

#[test]
fn a_streaming_transcript_opens_and_stays_on_its_newest_row() {
    let mut app = App::new();
    for index in 0..20 {
        app.timeline
            .append_message(MessageRole::User, format!("transcript row {index}"));
    }
    let first = draw_to_backend(&app.view(), 80, 16).backend().to_string();
    assert!(first.contains("transcript row 19"), "{first}");

    app.timeline
        .append_message(MessageRole::User, "streaming newest row");
    let next = draw_to_backend(&app.view(), 80, 16).backend().to_string();
    assert!(next.contains("streaming newest row"), "{next}");

    let (transport, _requests) = ChannelTransport::for_test();
    apply_action(&mut app, &transport, Action::Scroll(-5)).expect("page upward");
    let reading_position = app.scroll;
    assert_ne!(reading_position, FOLLOW_TRANSCRIPT_TAIL);
    app.timeline
        .append_message(MessageRole::User, "new output while reading older rows");
    let held = draw_to_backend(&app.view(), 80, 16).backend().to_string();
    assert!(
        !held.contains("new output while reading older rows"),
        "{held}"
    );
    assert_eq!(app.scroll, reading_position);

    apply_action(&mut app, &transport, Action::Scroll(10_000)).expect("return to bottom");
    let resumed = draw_to_backend(&app.view(), 80, 16).backend().to_string();
    assert!(
        resumed.contains("new output while reading older rows"),
        "{resumed}"
    );
}
