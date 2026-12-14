use super::tests::draw_to_backend_with;
use super::*;
use crate::core::{apply_render_event, App};
use burin_tui_protocol::decode_frame;
use burin_tui_state::{AgentMode, StatusLineDetail};

#[test]
fn inference_speed_notification_reaches_header_stats_and_turn_summary() {
    let mut app = App::new();
    app.active_prompt_id = Some(7);
    app.runtime
        .set_status(burin_tui_state::AgentStatus::Running);
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), false);
    let mut settled = 0;
    let mut live_event = None;
    for (is_final, source, rate, label) in [
        (false, "estimated", Some(68.6), Some("~69 tok/s")),
        (true, "estimated", None, None),
        (false, "estimated", Some(68.6), Some("~69 tok/s")),
        (true, "provider", Some(51.0), Some("~51 tok/s")),
        (true, "server", Some(51.0), Some("51 tok/s")),
    ] {
        let event = decode_frame(
            &serde_json::json!({
                "jsonrpc": "2.0", "method": "session/update",
                "params": {"sessionId": "speed-session", "update": {
                    "sessionUpdate": "inference_speed", "_meta": {"harn": {
                        "kind": "inference_speed", "callId": "speed-call",
                        "provider": "fixture-provider", "model": "fixture-model",
                        "phase": if is_final { "complete" } else { "responding" },
                        "isFinal": is_final, "elapsedMs": 6300,
                        "timeToFirstTokenMs": 1300, "outputTokens": 255,
                        "outputTokensPerSecond": rate, "tokenSource": source
                    }}
                }}
            })
            .to_string(),
        );
        if !is_final {
            live_event = Some(event.clone());
        }
        apply_render_event(&mut app, &event);
        settled += usize::from(is_final);
        assert_eq!(app.turn_acc.inference_speeds.len(), settled);
        for width in [160, 100] {
            let terminal = draw_to_backend_with(&app.view(), &config, width, 18);
            let rendered = terminal.backend().to_string();
            if let Some(label) = label {
                assert!(rendered.contains(label), "{rendered}");
            } else {
                assert!(!rendered.contains("tok/s"), "{rendered}");
            }
        }
        let simplified = config.with_status_line_detail(StatusLineDetail::Simplified);
        let terminal = draw_to_backend_with(&app.view(), &simplified, 160, 18);
        let rendered = terminal.backend().to_string();
        assert!(!rendered.contains("tok/s"), "{rendered}");
    }
    assert_eq!(app.turn_acc.inference_speeds[0].call_id, "speed-call");
    let mut model = app.view();
    model.overlay = Overlay::Stats;
    let terminal = draw_to_backend_with(&model, &config, 200, 30);
    let rendered = terminal.backend().to_string();
    assert!(
        rendered.contains("51 tokens/s, first token 1.3s, 255 tokens"),
        "{rendered}"
    );
    apply_render_event(
        &mut app,
        &live_event.expect("a live measurement was reached"),
    );
    assert!(!app.runtime.inference_speed().expect("live chip").is_final);
    apply_render_event(
        &mut app,
        &burin_tui_protocol::RenderEvent::EngineExited {
            reason: Some("cancelled stream".to_owned()),
        },
    );
    assert!(app.runtime.inference_speed().is_none());
}
