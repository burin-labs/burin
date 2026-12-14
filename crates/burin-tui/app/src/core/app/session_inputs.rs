use anyhow::Result;
use burin_tui_engine::{decode_frame, AcpClientTransport, RenderEvent};
use serde_json::Value;
use tokio::sync::mpsc::UnboundedReceiver;
use zeroize::Zeroizing;

use super::{App, PendingCredentialTarget};

#[derive(Default)]
pub struct SessionInputSync {
    acknowledged: Option<(String, u64)>,
    pending: Option<(u64, String, u64)>,
    failed: bool,
}

pub fn now_ms() -> u64 {
    u64::try_from(burin_tui_util::usage_store::current_epoch_ms()).unwrap_or_default()
}

impl App {
    pub fn session_inputs_ready(&self) -> bool {
        let revision = self.session_inputs.revision(now_ms());
        revision == 0
            || self.session_id.as_ref().is_some_and(|id| {
                self.session_input_sync.acknowledged.as_ref() == Some(&(id.clone(), revision))
            })
    }

    pub fn sync_session_inputs(&mut self, transport: &dyn AcpClientTransport) -> Result<()> {
        if self.session_inputs_ready() || self.session_input_sync.pending.is_some() {
            return Ok(());
        }
        let Some(session) = self.session_id.clone() else {
            return Ok(());
        };
        self.session_input_sync.failed = true;
        let frames = self
            .session_inputs
            .private_control_frames(&session, now_ms())?;
        if frames.is_empty() {
            self.session_input_sync.acknowledged =
                Some((session, self.session_inputs.revision(now_ms())));
            self.session_input_sync.failed = false;
            return Ok(());
        }
        for frame in frames {
            let frame = Zeroizing::new(frame);
            let params: Value = serde_json::from_str(&frame)?;
            let revision = params
                .pointer("/command/snapshot/revision")
                .and_then(Value::as_u64)
                .ok_or_else(|| anyhow::anyhow!("The input transfer has no revision."))?;
            let request_id = transport.send_private_inputs(params)?;
            self.session_input_sync.pending = Some((request_id, session.clone(), revision));
            self.session_input_sync.failed = false;
        }
        Ok(())
    }

    pub fn input_sync_pending_or_failed(&self) -> bool {
        self.session_input_sync.pending.is_some() || self.session_input_sync.failed
    }

    pub fn close_session_inputs(&mut self, transport: &dyn AcpClientTransport) -> Result<()> {
        if self.pending_credential_entry.take().is_some() {
            self.composer.clear();
        }
        self.session_inputs.close();
        // A higher empty snapshot supersedes an addition still in flight.
        self.session_input_sync.pending = None;
        self.sync_session_inputs(transport)
    }

    /// The caller owns the exit timeout and force-quit control.
    pub async fn wait_for_session_input_sync(
        &mut self,
        frames: &mut UnboundedReceiver<String>,
    ) -> Result<()> {
        if self.session_id.is_none() && self.session_input_sync.pending.is_none() {
            return Ok(());
        }
        while self.session_input_sync.pending.is_some() {
            let frame = frames.recv().await.ok_or_else(|| {
                anyhow::anyhow!("The agent disconnected before removing the secrets.")
            })?;
            self.handle_session_input_event(&decode_frame(&frame));
        }
        anyhow::ensure!(
            !self.session_input_sync.failed && self.session_inputs_ready(),
            "The agent did not confirm that the secrets were removed."
        );
        Ok(())
    }

    pub fn handle_session_input_event(&mut self, event: &RenderEvent) -> bool {
        let (id, succeeded) = match event {
            RenderEvent::Response { id, result } => (
                id.as_u64(),
                result.get("applied").and_then(Value::as_bool).is_some(),
            ),
            RenderEvent::Error { id, .. } => (id.as_u64(), false),
            _ => return false,
        };
        let Some((expected, _, _)) = self.session_input_sync.pending.as_ref() else {
            return false;
        };
        if id != Some(*expected) {
            return false;
        }
        let (_, session, revision) = self.session_input_sync.pending.take().unwrap();
        if self.session_id.as_deref() != Some(session.as_str()) {
            return true;
        }
        if succeeded {
            self.session_input_sync.acknowledged = Some((session, revision));
            if self.session_inputs_ready() {
                self.set_ui_notice(Some("Secrets and variables are ready.".into()));
            }
        } else {
            self.session_input_sync.failed = true;
            self.set_ui_notice_sticky(Some("Could not share the inputs with this run. Your message is still queued. Use /secrets retry or cancel it with Esc.".into()));
        }
        true
    }

    pub fn reset_session_inputs(&mut self) {
        if matches!(
            self.pending_credential_entry
                .as_ref()
                .map(|entry| &entry.target),
            Some(PendingCredentialTarget::SessionInput { .. })
        ) {
            self.pending_credential_entry = None;
            self.composer.clear();
        }
        self.session_inputs.reset();
        self.session_input_sync = SessionInputSync::default();
    }
}
