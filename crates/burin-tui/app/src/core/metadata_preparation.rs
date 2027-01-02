//! Bounded background dispatch for the engine's server->client host requests.
//!
//! Answering a host request means running host code — a directory walk, a
//! credential read, a network probe — and the loop that answers it is the same
//! loop that polls the keyboard and repaints. Doing that work inline freezes
//! input and rendering for exactly as long as the host call takes, which is why
//! every host request this module accepts is dispatched on a worker and replied
//! to through the loop's reply channel instead.

use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::{Arc, OnceLock};

use burin_tui_engine::{HostResponder, HostResponse, RenderEvent};
use serde_json::Value;
use tokio::sync::mpsc::UnboundedSender;
use tokio::sync::Semaphore;

const HOST_DISPATCH_CONCURRENCY: usize = 4;

/// A dispatched host request's wire id, its response, and the pipeline's
/// `runtime.set_result` slot as read immediately after the dispatch that could
/// have filled it. The slot travels with the reply so the loop still applies it
/// before answering the engine, exactly as the inline path did.
pub(super) type DeferredHostReply = (Value, HostResponse, Option<Value>);

fn host_dispatch_limit() -> Arc<Semaphore> {
    static LIMIT: OnceLock<Arc<Semaphore>> = OnceLock::new();
    Arc::clone(LIMIT.get_or_init(|| Arc::new(Semaphore::new(HOST_DISPATCH_CONCURRENCY))))
}

fn host_call_name(params: &Value) -> &str {
    params.get("name").and_then(Value::as_str).unwrap_or("")
}

/// Whether the interactive loop answers this host request itself rather than
/// through the responder.
///
/// These are questions the loop puts on a card, or asks it about its cards, so they
/// are decided on the loop by construction and never reach a worker. Every
/// other host request is host *work*, and host work does not belong on the
/// input/render thread.
fn loop_owned_request(interactive: bool, method: &str, params: &Value) -> bool {
    if !interactive {
        return false;
    }
    method == burin_tui_protocol::method::SESSION_REQUEST_PERMISSION
        || (method == "host/call"
            && matches!(
                host_call_name(params),
                "permission.request" | "permission.shows_card" | "interaction.ask"
            ))
}

/// Dispatch one host request without holding the input/render loop.
///
/// Returns `true` when the request was taken over, in which case the caller
/// must not dispatch it itself. Harn serializes host calls within a session,
/// while the process-wide semaphore bounds workers across independently running
/// sessions. The response returns through the loop so the transport remains
/// single-owned.
pub(super) fn defer_host_request<H>(
    event: &RenderEvent,
    responder: &Arc<H>,
    replies: &UnboundedSender<DeferredHostReply>,
    interactive: bool,
) -> bool
where
    H: HostResponder + Send + Sync + 'static,
{
    let RenderEvent::HostRequest { id, method, params } = event else {
        return false;
    };
    if loop_owned_request(interactive, method, params) {
        return false;
    }

    let id = id.clone();
    let method = method.clone();
    let params = params.clone();
    let responder = Arc::clone(responder);
    let replies = replies.clone();
    let limit = host_dispatch_limit();
    tokio::spawn(async move {
        let Ok(_permit) = limit.acquire_owned().await else {
            return;
        };
        let (response, result_slot) = tokio::task::spawn_blocking(move || {
            let response = catch_unwind(AssertUnwindSafe(|| responder.respond(&method, &params)))
                .unwrap_or_else(|_| HostResponse::Err {
                    code: -32603,
                    message: format!("host request '{method}' failed"),
                });
            // Read the `runtime.set_result` slot on the worker, right after the
            // dispatch that may have filled it, so the capture stays attached to
            // the request that produced it.
            (response, responder.take_result())
        })
        .await
        .unwrap_or_else(|_| {
            (
                HostResponse::Err {
                    code: -32603,
                    message: "host request worker stopped".to_string(),
                },
                None,
            )
        });
        let _ = replies.send((id, response, result_slot));
    });
    true
}

#[cfg(test)]
mod tests {
    use std::sync::{Condvar, Mutex};

    use burin_tui_engine::{ChannelTransport, HostResponder, HostResponse};
    use burin_tui_input::KeyMap;
    use serde_json::{json, Value};
    use tokio::sync::{mpsc, Notify};
    use tokio::time::{timeout, Duration};

    use super::*;
    use crate::core::{run_core_with_mode, App, AppInput};

    /// How long a held host call waits before it reports the loop as stuck.
    const STUCK_LOOP_LIMIT: Duration = Duration::from_secs(5);

    struct BlockingHostProbe {
        started: Notify,
        released: Mutex<bool>,
        release_ready: Condvar,
    }

    impl BlockingHostProbe {
        fn new() -> Self {
            Self {
                started: Notify::new(),
                released: Mutex::new(false),
                release_ready: Condvar::new(),
            }
        }

        fn block_until_released(&self) {
            self.started.notify_one();
            let released = self.released.lock().expect("host probe mutex poisoned");
            let (released, wait) = self
                .release_ready
                .wait_timeout_while(released, STUCK_LOOP_LIMIT, |released| !*released)
                .expect("host probe mutex poisoned");
            drop(released);
            assert!(
                !wait.timed_out(),
                "the host call held the input and render loop"
            );
        }

        async fn wait_until_started(&self) {
            self.started.notified().await;
        }

        fn release(&self) {
            *self.released.lock().expect("host probe mutex poisoned") = true;
            self.release_ready.notify_all();
        }
    }

    struct BlockingHostResponder {
        probe: Arc<BlockingHostProbe>,
        blocking_call: &'static str,
    }

    impl HostResponder for BlockingHostResponder {
        fn respond(&self, method: &str, params: &Value) -> HostResponse {
            if method == "host/call" && host_call_name(params) == self.blocking_call {
                self.probe.block_until_released();
                return HostResponse::Ok(json!({"ok": true}));
            }
            HostResponse::Ok(Value::Null)
        }
    }

    /// A host call that takes a long time must not take the keyboard and the
    /// screen with it, in the terminal app or in a run without a keyboard.
    ///
    /// `project.skills` (a walk over skill folders) stands in for every host
    /// call that is not the one snapshot request the loop used to special-case.
    async fn blocking_host_call_does_not_hold_the_input_render_loop(blocking_call: &'static str) {
        for interactive in [true, false] {
            drive_during_blocked_host_call(blocking_call, interactive).await;
        }
    }

    /// The probe blocks inside `respond` until this test releases it. If the
    /// loop answers the request inline, the `Resize` input below is never read
    /// and no frame is drawn, so the probe is never released and fails the test.
    async fn drive_during_blocked_host_call(blocking_call: &'static str, interactive: bool) {
        let (transport, mut request_rx) = ChannelTransport::for_test();
        let probe = Arc::new(BlockingHostProbe::new());
        let responder = BlockingHostResponder {
            probe: Arc::clone(&probe),
            blocking_call,
        };
        let keymap = KeyMap::defaults();
        let (key_tx, mut key_rx) = mpsc::unbounded_channel();
        let (frame_tx, mut frame_rx) = mpsc::unbounded_channel();
        let (render_tx, mut render_rx) = mpsc::unbounded_channel();
        let mut app = App::new();
        app.active_prompt_id = Some(7);

        let drive = async move {
            render_rx.recv().await.expect("initial render");
            frame_tx
                .send(
                    json!({
                        "jsonrpc": "2.0",
                        "id": 91,
                        "method": "host/call",
                        "params": {
                            "name": blocking_call,
                            "args": {"dir": ""}
                        }
                    })
                    .to_string(),
                )
                .expect("host request frame");
            probe.wait_until_started().await;

            // This receive is unreachable if the host call holds the loop.
            key_tx.send(AppInput::Resize).expect("resize input");
            render_rx.recv().await.expect("render during host call");
            probe.release();

            let reply = request_rx.recv().await.expect("host reply");
            assert_eq!(reply.get("id").and_then(Value::as_i64), Some(91));

            frame_tx
                .send(json!({"jsonrpc": "2.0", "id": 7, "result": {}}).to_string())
                .expect("terminal response");
            drop(frame_tx);
            drop(key_tx);
        };

        let run = run_core_with_mode(
            &mut app,
            &transport,
            &mut key_rx,
            &mut frame_rx,
            &keymap,
            Arc::new(responder),
            interactive,
            |_| {
                let _ = render_tx.send(());
                Ok(())
            },
        );
        let (result, ()) = timeout(Duration::from_secs(2), async { tokio::join!(run, drive) })
            .await
            .expect("barrier-based liveness proof completed");
        result.expect("run core");
    }

    #[tokio::test(flavor = "current_thread")]
    async fn delayed_snapshot_does_not_hold_the_input_render_loop() {
        blocking_host_call_does_not_hold_the_input_render_loop("project.metadata_get").await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_slow_skill_scan_does_not_hold_the_input_render_loop() {
        blocking_host_call_does_not_hold_the_input_render_loop("project.skills").await;
    }

    #[tokio::test(flavor = "current_thread")]
    async fn a_slow_credential_read_does_not_hold_the_input_render_loop() {
        blocking_host_call_does_not_hold_the_input_render_loop("credentials.get").await;
    }

    #[test]
    fn the_loop_keeps_the_consent_questions_it_answers_with_a_modal() {
        let permission = RenderEvent::HostRequest {
            id: json!(1),
            method: burin_tui_protocol::method::SESSION_REQUEST_PERMISSION.to_string(),
            params: json!({}),
        };
        let consent = RenderEvent::HostRequest {
            id: json!(2),
            method: "host/call".to_string(),
            params: json!({"name": "permission.request"}),
        };
        for event in [&permission, &consent] {
            let RenderEvent::HostRequest { method, params, .. } = event else {
                unreachable!("host request");
            };
            assert!(
                loop_owned_request(true, method, params),
                "{method} must stay on the loop so it can become an approval modal"
            );
            // Headless answers both through the responder's policy instead.
            assert!(!loop_owned_request(false, method, params));
        }
    }
}
