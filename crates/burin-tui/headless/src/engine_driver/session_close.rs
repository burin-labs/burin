use super::*;

pub(super) async fn close_owned_session(
    session_id: Option<&str>,
    transport: &dyn AcpClientTransport,
    frames: &mut tokio::sync::mpsc::UnboundedReceiver<String>,
    responder: &dyn burin_tui_engine::HostResponder,
) -> SessionCloseOutcome {
    let Some(session_id) = session_id else {
        return SessionCloseOutcome::Skipped;
    };
    let close = async {
        let id = transport.request(
            "session/close",
            serde_json::json!({"sessionId": session_id}),
        )?;
        burin_tui_engine::await_response(frames, transport, responder, id, Duration::from_secs(30))
            .await?;
        Ok::<(), anyhow::Error>(())
    }
    .await;
    match close {
        Ok(()) => SessionCloseOutcome::Closed,
        Err(error) => SessionCloseOutcome::Failed {
            reason: format!(
                "Could not close the agent session; its commands may still be running: {error:#}"
            ),
        },
    }
}

pub(super) fn record_close_outcome(result: &mut Result<AgentTurn>, outcome: SessionCloseOutcome) {
    if let SessionCloseOutcome::Failed { reason } = &outcome {
        eprintln!("warning: {reason}");
    }
    match result {
        Ok(turn) => turn.session_close = outcome,
        Err(error) => {
            if let Some(error) = error.downcast_mut::<PromptResponseError>() {
                if let Some(turn) = error.partial_turn.as_deref_mut() {
                    turn.session_close = outcome;
                }
            }
        }
    }
}

pub(crate) fn session_close_outcome(result: &Result<AgentTurn>) -> Option<&SessionCloseOutcome> {
    match result {
        Ok(turn) => Some(&turn.session_close),
        Err(error) => error
            .downcast_ref::<PromptResponseError>()?
            .partial_turn
            .as_deref()
            .map(|turn| &turn.session_close),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_refused_close_preserves_a_non_studio_turn_and_its_evidence() {
        let (transport, mut requests) = ChannelTransport::for_test();
        let (responses, mut frames) = tokio::sync::mpsc::unbounded_channel();
        let reply = async {
            let request = requests.recv().await.unwrap();
            assert_eq!(request["method"], "session/close");
            assert_eq!(request["params"]["sessionId"], "owned-session");
            responses
                .send(
                    serde_json::json!({
                        "jsonrpc": "2.0", "id": request["id"],
                        "error": {"code": -32000, "message": "fixture close refused"}
                    })
                    .to_string(),
                )
                .unwrap();
        };
        let (closed, ()) = tokio::join!(
            close_owned_session(
                Some("owned-session"),
                &transport,
                &mut frames,
                &burin_tui_engine::LocalHostResponder,
            ),
            reply
        );
        let mut result = Ok(AgentTurn {
            completed: true,
            assistant_text: "kept answer".to_string(),
            tool_calls: vec!["read".to_string()],
            ..Default::default()
        });
        record_close_outcome(&mut result, closed);
        let turn = result.expect("cleanup must not discard the completed turn");
        assert!(turn.completed);
        assert_eq!(turn.assistant_text, "kept answer");
        assert_eq!(turn.tool_calls, ["read"]);
        let evidence = agent_turn_to_value(&turn, "task");
        assert_eq!(evidence["completed"], true);
        assert_eq!(evidence["session_close"]["status"], "failed");
        assert!(evidence["session_close"]["reason"]
            .as_str()
            .unwrap()
            .contains("fixture close refused"));
    }

    #[test]
    fn a_prompt_failure_keeps_its_error_and_the_close_outcome() {
        let mut result = Err(PromptResponseError::with_partial_turn(
            -32000,
            "original prompt error",
            None,
            AgentTurn {
                assistant_text: "partial answer".to_string(),
                ..Default::default()
            },
        )
        .into());
        record_close_outcome(
            &mut result,
            SessionCloseOutcome::Failed {
                reason: "close refused".to_string(),
            },
        );
        assert!(result
            .as_ref()
            .unwrap_err()
            .to_string()
            .contains("original prompt error"));
        assert_eq!(
            session_close_outcome(&result),
            Some(&SessionCloseOutcome::Failed {
                reason: "close refused".to_string()
            })
        );
        let error = result
            .unwrap_err()
            .downcast::<PromptResponseError>()
            .unwrap();
        assert_eq!(error.partial_turn.unwrap().assistant_text, "partial answer");
    }
}
