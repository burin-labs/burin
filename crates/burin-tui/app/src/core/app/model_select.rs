//! Choosing a model, policy, and reasoning effort.
//!
//! A selection is local until Harn confirms it, so these methods own the
//! pending/committed distinction and the queued config change.
//!
//! Split out of the former 2434-line `impl App` block; the state itself
//! stays in [`super::App`].

use anyhow::Result;
use burin_tui_engine::AcpClientTransport;
use burin_tui_host::ProviderCredentialStore;
use burin_tui_util::provider_env::DurableCredentialSource;
use burin_tui_util::{model_catalog, model_selection_config, session_catalog};
use serde_json::Value;

// The state, the helper types, and the free functions these methods use
// all live in the parent module.
use super::*;

impl App {
    /// The session has not yet acknowledged a model change. A message sent now
    /// would go to the model the person just left.
    pub(crate) fn model_change_pending(&self) -> bool {
        self.pending_model_config_change.is_some()
    }

    /// Refresh the local image capability from the restored or current model.
    pub(crate) fn refresh_selected_model_image_support(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) {
        if self.pending_model_config_change.is_some() {
            return;
        }
        let selected = self.host_session_controls.selected_model();
        if let Some(supported) = selected
            .harn_selector()
            .and_then(|selector| transport.selected_model_image_support(&selector))
        {
            self.image_input_supported = supported;
        }
    }

    /// Resolve and apply a model selector through the Harn provider catalog.
    ///
    /// The picker and `/model <selector>` update typed selection state. An
    /// active session must acknowledge its model configuration before commit.
    pub fn select_model(
        &mut self,
        transport: &dyn AcpClientTransport,
        selector: &str,
        label: &str,
    ) -> Result<(), String> {
        let resolved = model_catalog::resolve_model(&self.project_root, Some(selector))
            .map_err(|error| error.to_string())?;
        let store = ProviderCredentialStore::default_durable_source();
        model_catalog::preflight_provider_key(
            &self.project_root,
            &resolved.provider,
            store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
        )
        .map_err(|error| error.to_string())?;
        self.apply_resolved_model(transport, &resolved, label, None)
    }

    /// Apply a catalog family cell. Unlike a raw selector, the cell carries an
    /// explicit user-selected effort that must be pinned through the canonical
    /// ACP config option after the model itself is accepted.
    pub fn select_model_policy(
        &mut self,
        transport: &dyn AcpClientTransport,
        selection: &model_catalog::ModelFamilySelection,
        label: &str,
    ) -> Result<(), String> {
        let catalog = model_catalog::ProviderCatalog::load_for_project(&self.project_root)
            .ok_or_else(|| "provider catalog is unavailable".to_string())?;
        let selector = format!("{}:{}", selection.provider, selection.model_id);
        let resolved = model_catalog::resolve_from_catalog(&catalog, &selector)
            .map_err(|error| error.to_string())?;
        let store = ProviderCredentialStore::default_durable_source();
        model_catalog::preflight_provider_key_with_catalog(
            &self.project_root,
            &catalog,
            &resolved.provider,
            store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
        )
        .map_err(|error| error.to_string())?;
        self.apply_resolved_model(
            transport,
            &resolved,
            label,
            selection.reasoning_effort.as_deref(),
        )
    }

    /// Pin an exact catalog-supported thought level for the active model, or
    /// clear the pin with `auto` so Harn resumes its script/runtime policy.
    pub fn select_reasoning_effort(
        &mut self,
        transport: &dyn AcpClientTransport,
        requested: &str,
    ) -> Result<(), String> {
        if self.pending_session_reset.is_some() {
            return Err("Finish clearing the conversation before changing thinking level.".into());
        }
        if self.pending_model_config_change.is_some() {
            return Err(burin_tui_util::localization::translate(
                "Wait for the current model setting to finish.",
            )
            .to_string());
        }
        let catalog = model_catalog::ProviderCatalog::load_for_project(&self.project_root)
            .ok_or_else(|| "provider catalog is unavailable".to_string())?;
        let current = self.host_session_controls.selected_model();
        let resolved = if current.provider.trim().is_empty() || current.model.trim().is_empty() {
            catalog
                .default_model()
                .ok_or_else(|| "provider catalog has no default model".to_string())
        } else {
            let selector = format!("{}:{}", current.provider, current.model);
            model_catalog::resolve_from_catalog(&catalog, &selector)
                .map_err(|error| error.to_string())
        }?;
        let model = catalog
            .models
            .iter()
            .find(|model| model.provider == resolved.provider && model.id == resolved.model_id)
            .ok_or_else(|| {
                format!(
                    "{}:{} is not present in the provider catalog",
                    resolved.provider, resolved.model_id
                )
            })?;
        let friendly_name = if model.name.is_empty() {
            model.id.clone()
        } else {
            model.name.clone()
        };
        let normalized = requested.trim().to_ascii_lowercase();
        let inherited = matches!(
            normalized.as_str(),
            "auto" | "default" | "inherit" | "@inherit"
        );
        if !inherited
            && !model
                .reasoning
                .effort_levels
                .iter()
                .any(|level| level == &normalized)
        {
            let supported = if model.reasoning.effort_levels.is_empty() {
                "no exact levels".to_string()
            } else {
                model.reasoning.effort_levels.join(", ")
            };
            return Err(burin_tui_util::localized_format!("{friendly_name} supports {supported}; use `/model effort auto` to inherit Harn policy.", friendly_name = friendly_name, supported = supported));
        }

        let reasoning_effort = (!inherited).then_some(normalized);
        if let Some(session_id) = self.session_id.clone() {
            let request_id = transport
                .request(
                    burin_tui_protocol::method::SESSION_SET_CONFIG_OPTION,
                    burin_tui_protocol::session_set_config_option_params(
                        &session_id,
                        "thought_level",
                        reasoning_effort.as_deref().unwrap_or("@inherit"),
                    ),
                )
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "failed to set thinking level in Harn session: {error}",
                        error = error
                    )
                })?;
            self.pending_model_config_change = Some(PendingModelConfigChange::Effort {
                request_id,
                friendly_name,
                reasoning_effort,
            });
            self.set_ui_notice(Some("Changing thinking level…".to_string()));
            return Ok(());
        }
        self.commit_selected_reasoning_effort(&friendly_name, reasoning_effort.as_deref());
        Ok(())
    }

    /// Re-apply the model a resumed conversation actually ran on.
    ///
    /// The canonical session row records the provider/model of the session's
    /// last turn, and the sessions picker already shows that pair on the row
    /// the user just chose. Reading it back here — while the rest of the
    /// snapshot is being adopted, before any prompt of the resumed session can
    /// settle — is what keeps `runtime.pipeline_input` routing to the model the
    /// user picked instead of silently falling back to the ambient startup
    /// default (#6309).
    ///
    /// Best effort by construction. An unreadable store, a row with no recorded
    /// route, an unavailable catalog, or a recorded route this catalog no longer
    /// resolves all leave the live selection exactly as it was; the last case
    /// says so once rather than guessing a different model. This runs during
    /// adoption, so an explicit `/model` choice made after the load overwrites
    /// it through the ordinary selection path.
    pub fn restore_selected_model_for_session(
        &mut self,
        stored: Option<&session_catalog::SessionCatalogEntry>,
    ) {
        let Some(entry) = stored else {
            return;
        };
        let recorded = entry
            .provider
            .as_deref()
            .map(str::trim)
            .filter(|provider| !provider.is_empty())
            .zip(
                entry
                    .model
                    .as_deref()
                    .map(str::trim)
                    .filter(|model| !model.is_empty()),
            );
        let Some((provider, model)) = recorded else {
            return;
        };
        let Some(catalog) = model_catalog::ProviderCatalog::load_for_project(&self.project_root)
        else {
            return;
        };
        // `resolve_from_catalog` passes an unrecognized `provider:model` pair
        // through to the local Ollama provider. That fallback is right for a
        // selector the user just typed and wrong for a recorded route: a
        // conversation saved against a provider this catalog no longer carries
        // must read as unresolvable, not quietly reroute somewhere else.
        let attempt = if catalog
            .providers
            .iter()
            .any(|candidate| candidate.id == provider)
        {
            model_catalog::resolve_from_catalog(&catalog, &format!("{provider}:{model}"))
                .map_err(|error| error.to_string())
        } else {
            Err(burin_tui_util::localized_format!(
                "{provider} is no longer a supported provider.",
                provider = provider
            ))
        };
        let resolved = match attempt {
            Ok(resolved) => resolved,
            Err(reason) => {
                self.set_ui_notice_sticky(Some(format!(
                    "This conversation last ran on {provider}/{model}, which is not available \
                     now: {reason} Staying on the current model; pick another with /model."
                )));
                return;
            }
        };
        let persisted = self
            .settings_config_path
            .as_deref()
            .map(model_selection_config::load_from_path);
        let reasoning_effort = persisted.as_ref().and_then(|selection| {
            selection.reasoning_effort(&resolved.provider, &resolved.model_id)
        });
        self.publish_selected_model_policy(&resolved, reasoning_effort);
    }

    fn apply_resolved_model(
        &mut self,
        transport: &dyn AcpClientTransport,
        resolved: &model_catalog::ResolvedModel,
        label: &str,
        reasoning_effort: Option<&str>,
    ) -> Result<(), String> {
        if self.pending_session_reset.is_some() {
            return Err("Finish clearing the conversation before changing models.".into());
        }
        if self.pending_model_config_change.is_some() {
            return Err(burin_tui_util::localization::translate(
                "Wait for the current model setting to finish.",
            )
            .to_string());
        }
        let harn_selector = resolved.harn_selector();
        let image_input_supported = transport.selected_model_image_support(&harn_selector);
        if let Some(session_id) = self.session_id.clone() {
            let request_id = transport
                .request(
                    burin_tui_protocol::method::SESSION_SET_CONFIG_OPTION,
                    burin_tui_protocol::session_set_config_option_params(
                        &session_id,
                        "model",
                        &harn_selector,
                    ),
                )
                .map_err(|error| {
                    burin_tui_util::localized_format!(
                        "failed to pin model in Harn session: {error}",
                        error = error
                    )
                })?;
            self.pending_model_config_change = Some(PendingModelConfigChange::Model {
                request_id,
                change: Box::new(PendingModelSelection {
                    resolved: resolved.clone(),
                    label: label.to_string(),
                    reasoning_effort: reasoning_effort.map(str::to_string),
                    previous_reasoning_effort: self
                        .host_session_controls
                        .selected_model()
                        .reasoning_effort,
                    image_input_supported,
                }),
            });
            self.set_ui_notice(Some(format!("Changing model to {label}…")));
        } else {
            self.commit_selected_model(resolved, label, reasoning_effort, true);
            if let Some(supported) = image_input_supported {
                self.image_input_supported = supported;
            }
        }
        Ok(())
    }

    fn commit_selected_model(
        &mut self,
        resolved: &model_catalog::ResolvedModel,
        label: &str,
        reasoning_effort: Option<&str>,
        for_new_session: bool,
    ) {
        self.publish_selected_model_policy(resolved, reasoning_effort);
        let scope = if for_new_session {
            " for new sessions"
        } else {
            ""
        };
        let notice = burin_tui_util::localized_format!(
            "Model selected{scope}: {label} ({}/{}{}).",
            resolved.provider,
            resolved.model_id,
            reasoning_effort
                .map(|effort| format!(", thinking {effort}"))
                .unwrap_or_default(),
            label = label,
            scope = scope
        );
        match self.persist_model_selection(&resolved.provider, &resolved.model_id, reasoning_effort)
        {
            Ok(()) => self.set_ui_notice(Some(notice)),
            Err(error) => self.set_ui_notice_sticky(Some(format!(
                "{notice} Could not save this choice for future Burin sessions: {error}"
            ))),
        }
    }

    /// Consume a successful ACP response for the ordered model config state
    /// machine. The model ACK queues (but does not send) the thought-level pin;
    /// the runtime sends it after event reduction returns.
    pub fn handle_model_config_response(&mut self, id: &Value) -> bool {
        let Some(response_id) = id.as_u64() else {
            return false;
        };
        let Some(pending) = self.pending_model_config_change.take() else {
            return false;
        };
        match pending {
            PendingModelConfigChange::Model { request_id, change } if request_id == response_id => {
                if let Some(supported) = change.image_input_supported {
                    self.image_input_supported = supported;
                }
                self.pending_model_config_change =
                    Some(PendingModelConfigChange::ThoughtQueued(change));
                true
            }
            PendingModelConfigChange::Thought { request_id, change }
                if request_id == response_id =>
            {
                self.commit_selected_model(
                    &change.resolved,
                    &change.label,
                    change.reasoning_effort.as_deref(),
                    false,
                );
                true
            }
            PendingModelConfigChange::Effort {
                request_id,
                friendly_name,
                reasoning_effort,
            } if request_id == response_id => {
                self.commit_selected_reasoning_effort(&friendly_name, reasoning_effort.as_deref());
                true
            }
            other => {
                self.pending_model_config_change = Some(other);
                false
            }
        }
    }

    pub fn handle_model_config_error(&mut self, id: &Value, message: &str) -> bool {
        let Some(response_id) = id.as_u64() else {
            return false;
        };
        let Some(pending) = self.pending_model_config_change.take() else {
            return false;
        };
        match pending {
            PendingModelConfigChange::Model {
                request_id, change, ..
            } if request_id == response_id => {
                self.set_ui_notice_sticky(Some(format!(
                    "Could not change model to {}: {message}",
                    change.label
                )));
                true
            }
            PendingModelConfigChange::Thought { request_id, change }
                if request_id == response_id =>
            {
                let previous = (!change.previous_reasoning_effort.is_empty())
                    .then_some(change.previous_reasoning_effort.as_str());
                self.commit_selected_model(&change.resolved, &change.label, previous, false);
                self.set_ui_notice_sticky(Some(format!(
                    "Model changed to {}, but its thinking level was not changed: {message}",
                    change.label
                )));
                true
            }
            PendingModelConfigChange::Effort {
                request_id,
                friendly_name,
                ..
            } if request_id == response_id => {
                self.set_ui_notice_sticky(Some(format!(
                    "Could not change thinking level for {friendly_name}: {message}"
                )));
                true
            }
            other => {
                self.pending_model_config_change = Some(other);
                false
            }
        }
    }

    pub fn request_queued_model_config_change(
        &mut self,
        transport: &dyn AcpClientTransport,
    ) -> Result<(), String> {
        let Some(pending) = self.pending_model_config_change.take() else {
            return Ok(());
        };
        let PendingModelConfigChange::ThoughtQueued(change) = pending else {
            self.pending_model_config_change = Some(pending);
            return Ok(());
        };
        let Some(session_id) = self.session_id.clone() else {
            self.commit_selected_model(
                &change.resolved,
                &change.label,
                change.reasoning_effort.as_deref(),
                true,
            );
            return Ok(());
        };
        let request_id = match transport.request(
            burin_tui_protocol::method::SESSION_SET_CONFIG_OPTION,
            burin_tui_protocol::session_set_config_option_params(
                &session_id,
                "thought_level",
                change.reasoning_effort.as_deref().unwrap_or("@inherit"),
            ),
        ) {
            Ok(request_id) => request_id,
            Err(error) => {
                let previous = (!change.previous_reasoning_effort.is_empty())
                    .then_some(change.previous_reasoning_effort.as_str());
                self.commit_selected_model(&change.resolved, &change.label, previous, false);
                return Err(burin_tui_util::localized_format!("Model changed to {}, but the thinking-level request could not be sent: {error}",
                    change.label, error = error));
            }
        };
        self.pending_model_config_change =
            Some(PendingModelConfigChange::Thought { request_id, change });
        Ok(())
    }

    /// Mirror the resolved model into the shared host-session controls so the
    /// next `runtime.pipeline_input` echoes the new model's context window.
    /// Harn budgets auto-compaction from `selected_model_context_window`; without
    /// this, a 256K->128K switch (or the never-set startup window) leaves a stale
    /// window and risks transcript overflow.
    pub fn publish_selected_model(&mut self, resolved: &model_catalog::ResolvedModel) {
        self.publish_selected_model_policy(resolved, None);
    }

    pub fn publish_selected_model_policy(
        &mut self,
        resolved: &model_catalog::ResolvedModel,
        reasoning_effort: Option<&str>,
    ) {
        let previous = self.host_session_controls.selected_model();
        if previous.provider != resolved.provider || previous.model != resolved.model_id {
            self.runtime.clear_context_token_breakdown();
        }
        self.host_session_controls.set_selected_model_policy(
            resolved.provider.clone(),
            resolved.model_id.clone(),
            resolved.effective_context_window(),
            resolved.tool_format.as_deref(),
            reasoning_effort,
        );
    }

    fn commit_selected_reasoning_effort(
        &mut self,
        friendly_name: &str,
        reasoning_effort: Option<&str>,
    ) {
        self.host_session_controls
            .set_selected_reasoning_effort(reasoning_effort);
        let selected = self.host_session_controls.selected_model();
        let label =
            reasoning_effort.unwrap_or(burin_tui_util::localization::translate("automatic"));
        let notice = burin_tui_util::localized_format!(
            "Thinking level for {friendly_name}: {label}.",
            friendly_name = friendly_name,
            label = label
        );
        match self.persist_model_selection(&selected.provider, &selected.model, reasoning_effort) {
            Ok(()) => self.set_ui_notice(Some(notice)),
            Err(error) => self.set_ui_notice_sticky(Some(format!(
                "{notice} Could not save this choice for future Burin sessions: {error}"
            ))),
        }
    }

    fn persist_model_selection(
        &self,
        provider: &str,
        model_id: &str,
        reasoning_effort: Option<&str>,
    ) -> Result<(), String> {
        let Some(path) = self.settings_config_path.as_deref() else {
            return Ok(());
        };
        let selection = model_selection_config::ModelSelectionConfig::explicit(
            provider,
            model_id,
            reasoning_effort,
        )
        .ok_or_else(|| "the accepted provider or model id was empty".to_string())?;
        model_selection_config::persist_at_path(path, &selection)
            .map(|_| ())
            .map_err(|error| error.to_string())
    }
}

#[cfg(test)]
mod image_capability_tests {
    use super::*;
    use burin_tui_engine::Transport;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct TestTransport {
        next: AtomicU64,
        image_support: Option<bool>,
    }

    impl Transport for TestTransport {
        fn send(&self, _request: Value) -> anyhow::Result<()> {
            Ok(())
        }
        fn take_frames(&mut self) -> Option<tokio::sync::mpsc::UnboundedReceiver<String>> {
            None
        }
    }

    impl AcpClientTransport for TestTransport {
        fn next_id(&self) -> u64 {
            self.next.fetch_add(1, Ordering::Relaxed)
        }
        fn selected_model_image_support(&self, _selector: &str) -> Option<bool> {
            self.image_support
        }
    }

    #[test]
    fn model_ack_updates_image_support_but_refusal_and_remote_leave_it_unchanged() {
        let selected = model_catalog::ResolvedModel {
            provider: "fixture".into(),
            model_id: "fixture".into(),
            ..Default::default()
        };
        for (initial, support, accepted, expected) in [
            (true, Some(false), true, false),
            (false, Some(true), true, true),
            (true, Some(false), false, true),
            (true, None, true, true),
        ] {
            let transport = TestTransport {
                next: AtomicU64::new(1),
                image_support: support,
            };
            let mut app = App::new_with_project_root("/tmp");
            app.session_id = Some("session".into());
            app.image_input_supported = initial;
            app.host_session_controls
                .set_selected_model("fixture", "old", 128_000, None);
            app.apply_resolved_model(&transport, &selected, "fixture", None)
                .unwrap();
            app.refresh_selected_model_image_support(&transport);
            assert_eq!(
                app.image_input_supported, initial,
                "the old capability remains until the model is acknowledged"
            );
            if accepted {
                assert!(app.handle_model_config_response(&serde_json::json!(1)));
            } else {
                assert!(app.handle_model_config_error(&serde_json::json!(1), "refused"));
            }
            assert_eq!(app.image_input_supported, expected);
        }
        let remote = TestTransport {
            next: AtomicU64::new(1),
            image_support: None,
        };
        let mut app = App::new_with_project_root("/tmp");
        app.host_session_controls
            .set_selected_model("fixture", "old", 128_000, None);
        app.image_input_supported = true;
        app.refresh_selected_model_image_support(&remote);
        assert!(
            app.image_input_supported,
            "an attached server retains its own advertisement"
        );
    }
}
