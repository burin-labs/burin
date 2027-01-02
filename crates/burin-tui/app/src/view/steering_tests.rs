//! Frame-to-frame steering status regressions for the whole-screen view.

use super::*;
use crate::core::{apply_render_event, App, PendingSteeringMessage, PendingSteeringStatus};
use burin_tui_state::AgentStatus;
use ratatui::backend::TestBackend;
use ratatui::Terminal;

#[test]
fn accepted_steering_replaces_queued_status_on_the_same_terminal() {
    for width in [80, 24] {
        let mut app = App::new();
        app.active_prompt_id = Some(7);
        app.runtime.set_status(AgentStatus::Running);
        let pending = app
            .prompt_deliveries
            .send(
                |_, _| Ok::<u64, std::convert::Infallible>(42),
                "s",
                burin_tui_protocol::PromptDelivery::Steer,
                vec![serde_json::json!({"type": "text", "text": "use auth_v2.go instead"})],
                Some("m-42".to_string()),
                None,
            )
            .unwrap();
        app.pending_steering.push(PendingSteeringMessage {
            request_id: pending.request_id,
            message_id: pending.message_id,
            delivery: burin_tui_protocol::PromptDelivery::Steer,
            text: "use auth_v2.go instead".to_string(),
            mode: Default::default(),
            status: PendingSteeringStatus::Queued,
            turn_ended: false,
        });

        let mut terminal = Terminal::new(TestBackend::new(width, 14)).unwrap();
        let config = RenderConfig::resolve(false, "auto", app.runtime.mode(), false);
        terminal
            .draw(|frame| {
                let _ = draw(frame, &app.view(), &config);
            })
            .unwrap();
        let queued = terminal.backend().to_string();
        assert!(queued.contains("queued"), "{width}: {queued}");

        apply_render_event(
            &mut app,
            &burin_tui_engine::RenderEvent::Response {
                id: serde_json::json!(42),
                result: serde_json::json!({ "messageId": "m-42" }),
            },
        );
        terminal
            .draw(|frame| {
                let _ = draw(frame, &app.view(), &config);
            })
            .unwrap();
        let rendered = terminal.backend().to_string();
        assert!(rendered.contains("accepted"), "{width}: {rendered}");
        assert!(!rendered.contains("queued"), "{width}: {rendered}");
        if width == 80 {
            assert!(rendered.contains("accepted the turn took it up"));
        }
    }
}
