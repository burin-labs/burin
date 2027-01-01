use super::*;

use burin_tui_engine::{ChannelTransport, LocalHostResponder, Transport};
use ratatui::crossterm::event::{KeyCode, KeyEvent, KeyModifiers};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};
use tokio::time::timeout;

struct CompletingTransport {
    inner: ChannelTransport,
    frames: UnboundedSender<String>,
}

impl Transport for CompletingTransport {
    fn send(&self, request: Value) -> Result<()> {
        self.inner.send(request.clone())?;
        let delivery = request["params"].get("delivery").is_some();
        if request["method"] == burin_tui_protocol::method::SESSION_PROMPT
            && delivery
            && request["params"]["prompt"][0]["text"] == "Finish the current task."
        {
            // Harn inserts the steer and answers with its id; a row left
            // unanswered would (rightly) stay for a late answer.
            self.frames.send(
                json!({"jsonrpc":"2.0", "id":request["id"], "result": {
                    "messageId": request["params"]["messageId"]
                }})
                .to_string(),
            )?;
            // The response arrives during one queued keyboard burst, before
            // the next prompt's Enter. No task scheduling or sleep decides it.
            self.frames.send(
                json!({"jsonrpc":"2.0", "id":7, "result": {
                    "stopReason":"end_turn", "_meta":{"harn":{"terminal": {
                        "kind":"natural", "reason":"sentinel", "owner":"agent"
                    }}}
                }})
                .to_string(),
            )?;
        } else if request["method"] == burin_tui_protocol::method::SESSION_PROMPT && !delivery {
            self.frames.send(
                json!({"jsonrpc":"2.0", "id":request["id"], "result": {
                    "stopReason":"end_turn", "_meta":{"harn":{"terminal": {
                        "kind":"natural", "reason":"sentinel", "owner":"agent"
                    }}}
                }})
                .to_string(),
            )?;
        } else if request["method"] == "session/save_prompt" {
            self.frames.send(
                json!({"jsonrpc":"2.0", "id":request["id"], "result": {
                    "saved": true, "messageIndex": 1
                }})
                .to_string(),
            )?;
        }
        Ok(())
    }

    fn take_frames(&mut self) -> Option<UnboundedReceiver<String>> {
        None
    }
}

impl AcpClientTransport for CompletingTransport {
    fn next_id(&self) -> u64 {
        self.inner.next_id()
    }
}

#[tokio::test(flavor = "current_thread")]
async fn terminal_response_inside_input_burst_starts_the_next_prompt_instead_of_steering() {
    let (inner, mut requests) = ChannelTransport::for_test();
    let (frames, mut frame_rx) = mpsc::unbounded_channel();
    let transport = CompletingTransport { inner, frames };
    let (keys, key_rx) = mpsc::unbounded_channel();
    let enter = || AppInput::Key(KeyEvent::new(KeyCode::Enter, KeyModifiers::NONE));
    keys.send(AppInput::Paste("Finish the current task.".into()))
        .unwrap();
    keys.send(enter()).unwrap();
    keys.send(AppInput::Paste("Run the recovery control.".into()))
        .unwrap();
    keys.send(enter()).unwrap();
    drop(keys);
    let mut app = App::new();
    app.session_id = Some("session-boundary".into());
    app.active_prompt_id = Some(7);

    let settled = timeout(
        Duration::from_secs(3),
        run_core(
            &mut app,
            &transport,
            key_rx,
            &mut frame_rx,
            &KeyMap::defaults(),
            &LocalHostResponder::new(),
            |_| Ok(()),
        ),
    )
    .await;

    let requests: Vec<Value> = std::iter::from_fn(|| requests.try_recv().ok()).collect();
    assert_eq!(
        requests
            .iter()
            .map(|r| r["method"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            burin_tui_protocol::method::SESSION_PROMPT,
            "session/save_prompt",
            burin_tui_protocol::method::SESSION_PROMPT
        ],
        "the buffered terminal receipt must decide the next input's turn; {requests:#?}"
    );
    assert_eq!(requests[0]["params"]["delivery"], "steer");
    assert!(
        requests[2]["params"].get("delivery").is_none(),
        "the second input starts a turn of its own"
    );
    assert_eq!(
        requests[2]["params"]["prompt"][0]["text"],
        "Run the recovery control."
    );
    assert!(app.pending_steering.is_empty());
    settled
        .expect("both turns settle")
        .expect("runtime succeeds");
}
