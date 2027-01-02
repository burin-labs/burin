use burin_tui_host::ProviderCredentialStore;
use burin_tui_render::approval::{
    ApprovalOption, ApprovalRequest, ApprovalState, MODEL_SUGGESTION_REQUEST,
};
use burin_tui_util::model_catalog::{self, ProviderCatalog};
use burin_tui_util::provider_env::DurableCredentialSource;
use serde_json::Value;

use super::{App, ApprovalReplyKind, PendingApproval};

pub(crate) const USE_SUGGESTED_MODEL: &str = "use_suggested_model";
pub(crate) const OPEN_MODEL_SETTINGS: &str = "open_model_settings";

impl App {
    /// Offer the named route after the separate folder and privacy choices.
    /// What follows the session-open card: the GitHub login question, else the
    /// model suggestion. One card at a time.
    pub fn offer_session_open_followups(&mut self) {
        if !self.offer_github_login() {
            self.offer_model_suggestion();
        }
    }

    fn offer_github_login(&mut self) -> bool {
        if !self.github_login_can_be_offered
            || self.card_must_wait()
            || self.restart_harn_requested
            || burin_tui_permissions::workspace_is_untrusted_read_only(&self.project_root)
        {
            return false;
        }
        self.github_login_can_be_offered = false;
        self.approval = Some(PendingApproval {
            request: burin_tui_render::github_login_request(),
            state: ApprovalState::with_selected(burin_tui_render::GITHUB_LOGIN_DEFAULT_OPTION),
            wire_id: serde_json::Value::Null,
            reply_kind: ApprovalReplyKind::AcpPermission,
            program_reply: None,
            grants_workspace_trust: false,
            tool_call_id: None,
            session_command: None,
        });
        true
    }

    pub fn offer_model_suggestion(&mut self) {
        let Some(route_provider) = self
            .model_suggestion
            .as_ref()
            .map(|route| route.provider.clone())
        else {
            return;
        };
        if self.card_must_wait() || self.restart_harn_requested {
            return;
        }
        let provider_ids = self.configured_hosted_provider_ids();
        self.model_suggestion_providers = provider_ids.clone();
        if provider_ids.is_empty() {
            return;
        }
        let has_other_providers = provider_ids.iter().any(|id| *id != route_provider);
        let provider_name = self.provider_display_name(&route_provider);
        self.offer_model_suggestion_to(&provider_name, has_other_providers);
    }

    /// Trusting a folder can make its keys readable. Answer again what startup
    /// decided without them: where requests may run, and which model to offer.
    pub fn adopt_trusted_folder_keys(&mut self) {
        let asks = self.first_run_asks_destination && !self.first_run_hosted_credential;
        if !self.project_programs_allowed() || !(asks || self.awaits_folder_keys) {
            return;
        }
        let awaited = std::mem::take(&mut self.awaits_folder_keys);
        if self.configured_hosted_provider_ids().is_empty() {
            if awaited {
                self.tell_how_to_get_a_working_model();
            }
            return;
        }
        if asks {
            self.first_run_hosted_credential = true;
            self.workspace_trust_prompted = false;
        }
        if awaited {
            let store = ProviderCredentialStore::default_durable_source();
            let durable = store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource);
            use crate::first_run::{configure, LocalStartup};
            if let Ok((_, LocalStartup::Suggest { route })) =
                configure(&self.project_root, durable, true)
            {
                self.model_suggestion = Some(route);
            }
        }
    }

    /// The name a person knows a provider by: the catalog's, else its id.
    pub(crate) fn provider_display_name(&self, provider_id: &str) -> String {
        ProviderCatalog::load_for_project(&self.project_root)
            .and_then(|catalog| {
                catalog
                    .providers
                    .iter()
                    .find(|provider| provider.id == provider_id)
                    .map(|provider| provider.display_name.clone())
            })
            .unwrap_or_else(|| provider_id.to_string())
    }

    /// Whether the saved privacy choice already allows online AI. Only then may
    /// Enter pick an online model: nothing Enter does can widen that choice.
    fn online_already_allowed(&self) -> bool {
        use burin_tui_util::privacy_profile::{self, InferenceReach};
        let saved = self
            .settings_config_path
            .as_deref()
            .map(privacy_profile::load_from_path)
            .unwrap_or_else(privacy_profile::load);
        matches!(saved, Ok(Some(profile)) if profile.inference_reach == InferenceReach::AnyHosted)
    }

    /// The local model is unavailable, so keeping it answers nothing. Say what to do.
    pub(crate) fn tell_how_to_get_a_working_model(&mut self) {
        self.set_ui_notice_sticky(Some(
            "The current model can't answer until a local model is running. Start one, or choose another with `/model`."
                .to_string(),
        ));
    }

    pub(crate) fn configured_hosted_provider_ids(&self) -> Vec<String> {
        let Some(catalog) = ProviderCatalog::load_for_project(&self.project_root) else {
            return Vec::new();
        };
        let store = ProviderCredentialStore::default_durable_source();
        let mut providers = model_catalog::configured_hosted_providers(
            &self.project_root,
            &catalog,
            store
                .as_ref()
                .map(|store| store as &dyn DurableCredentialSource),
        );
        providers.sort();
        providers.dedup();
        providers
    }

    pub(in crate::core) fn offer_model_suggestion_to(
        &mut self,
        provider_name: &str,
        has_other_providers: bool,
    ) {
        let online_allowed = self.online_already_allowed();
        let Some(route) = self.model_suggestion.as_ref() else {
            return;
        };
        let disclosure = burin_host_core::first_run::suggested_model_disclosure_line(
            provider_name,
            has_other_providers,
        );
        let request = ApprovalRequest {
            request_id: MODEL_SUGGESTION_REQUEST.into(),
            tool_name: "Local model unavailable".into(),
            action_summary: String::new(),
            diff_preview: None,
            execution_context: Vec::new(),
            detail: Some(if online_allowed {
                disclosure
            } else {
                format!(
                    "{disclosure} The current model can't answer until a local model is running."
                )
            }),
            options: vec![
                ApprovalOption::approve(
                    USE_SUGGESTED_MODEL,
                    burin_tui_util::localized_format!(
                        "Use {} / {}",
                        route.provider,
                        route.model_id
                    ),
                )
                .with_accelerator('y'),
                ApprovalOption::deny(
                    "keep_current_model",
                    burin_tui_util::localization::translate("Keep the current model"),
                ),
                ApprovalOption::deny(
                    OPEN_MODEL_SETTINGS,
                    burin_tui_util::localization::translate("Open settings"),
                )
                .with_accelerator('s'),
            ],
            locations: Vec::new(),
            tool_description: None,
            tool_schema_changed: false,
            risk_reason: None,
            person_only: false,
            workspace_trust_note: None,
        };
        self.approval = Some(PendingApproval {
            request,
            state: ApprovalState::with_selected(if online_allowed { 0 } else { 1 }),
            wire_id: Value::Null,
            reply_kind: ApprovalReplyKind::AcpPermission,
            program_reply: None,
            grants_workspace_trust: false,
            session_command: None,
            tool_call_id: None,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn suggested_model_is_named_and_not_selected_by_default() {
        let mut app = App::new_with_project_root("/tmp");
        app.model_suggestion = Some(burin_host_core::ModelRoute {
            provider: "openai".into(),
            model_id: "catalog-default".into(),
            alias: None,
            tool_format: None,
            context_window: None,
            runtime_context_window: None,
            logical_model: None,
            route_substituted_from: None,
        });
        let before = app.host_session_controls.selected_model();
        app.offer_model_suggestion_to("OpenAI", true);
        let pending = app.approval.as_ref().expect("suggestion presented");
        assert_eq!(
            pending.request.detail.as_deref(),
            Some(
                "Prompts go to OpenAI. Automatic may use other providers you set up. \
                 The current model can't answer until a local model is running."
            )
        );
        assert_eq!(
            pending.state.selected_option(&pending.request).unwrap().id,
            "keep_current_model"
        );
        assert!(pending
            .request
            .options
            .iter()
            .any(|option| option.id == USE_SUGGESTED_MODEL
                && option.label.contains("openai / catalog-default")
                && option.accelerator == Some('y')));
        let after = app.host_session_controls.selected_model();
        assert_eq!(
            (before.provider, before.model),
            (after.provider, after.model)
        );
    }

    #[test]
    fn enter_picks_the_working_model_once_online_ai_is_already_allowed() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("config.json");
        std::fs::write(
            &path,
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false}}"#,
        )
        .unwrap();
        let mut app = App::new_with_project_root("/tmp");
        app.settings_config_path = Some(path);
        app.model_suggestion = Some(burin_host_core::ModelRoute {
            provider: "openai".into(),
            model_id: "catalog-default".into(),
            alias: None,
            tool_format: None,
            context_window: None,
            runtime_context_window: None,
            logical_model: None,
            route_substituted_from: None,
        });
        app.offer_model_suggestion_to("OpenAI", false);
        let pending = app.approval.as_ref().expect("suggestion presented");
        assert_eq!(
            pending.state.selected_option(&pending.request).unwrap().id,
            USE_SUGGESTED_MODEL
        );
        assert_eq!(
            pending.request.detail.as_deref(),
            Some("Prompts go to OpenAI.")
        );
    }
}
