//! Client-side access to captured runtime ownership and shutdown.

use std::sync::atomic::Ordering;

use anyhow::{anyhow, Result};

use super::{
    wait_for_thread_finish, ChannelTransport, WebSocketTransport,
    CHANNEL_TRANSPORT_SHUTDOWN_JOIN_GRACE,
};
use crate::AcpClientTransport;

impl AcpClientTransport for ChannelTransport {
    fn selected_model_image_support(&self, selector: &str) -> Option<bool> {
        self.engine_control.as_ref()?;
        let selected = harn_vm::llm_config::resolve_model_info(selector);
        Some(
            harn_vm::llm::managed_supply::logical_route(&selected.provider, &selected.id)
                .map(|(provider, model)| {
                    let caps = harn_vm::llm::capabilities::lookup(&provider, &model);
                    caps.vision_supported
                })
                .unwrap_or(false),
        )
    }

    fn accepts_private_inputs(&self) -> bool {
        true
    }
    fn session_environment_policy(&self) -> crate::AcpSessionEnvironmentConfig {
        self.session_policy
            .clone()
            .unwrap_or_else(crate::inherited_session_environment)
    }
    fn github_login_can_be_offered(&self) -> bool {
        self.github_login_can_be_offered
    }
    fn session_run_record_projection(&self) -> Option<crate::SessionRunRecordProjection> {
        self.engine_control.as_ref()?.session_projection.clone()
    }

    fn stop_for_reconfiguration(&mut self) -> Result<()> {
        let stop_started = std::time::Instant::now();
        if let Some(control) = self.engine_control.as_ref() {
            control.shutdown();
        }
        self.request_tx.take();
        if let Some(control) = self.engine_control.as_ref() {
            control.settle_model_children(CHANNEL_TRANSPORT_SHUTDOWN_JOIN_GRACE)?;
        }
        let handle = self
            .engine_thread
            .as_ref()
            .ok_or_else(|| anyhow!("no owned engine thread is available to confirm shutdown"))?;
        if !wait_for_thread_finish(
            handle,
            CHANNEL_TRANSPORT_SHUTDOWN_JOIN_GRACE.saturating_sub(stop_started.elapsed()),
        ) {
            // Retain custody so a later attempt can observe completion. An
            // ordinary bounded Drop may detach; changing authority may not.
            return Err(anyhow!("the previous runtime has not stopped"));
        }
        let handle = self.engine_thread.take().expect("observed engine thread");
        if !matches!(handle.join(), Ok(Ok(()))) {
            // Joining proves quiescence even when the retired engine failed.
            // Report that outcome without leaking its potentially secret text
            // or misclassifying a measured stop as a pending engine forever.
            eprintln!("warning: the retired runtime ended with an error; its thread has stopped");
        }
        Ok(())
    }

    fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }
}

impl AcpClientTransport for WebSocketTransport {
    fn accepts_private_inputs(&self) -> bool {
        self.private_inputs_allowed
    }
    fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }
}
