//! `resolve-model` — the provider route a model selector actually names.

use anyhow::Result;
use serde_json::{json, Value};

use crate::cli::ResolveModelArgs;

/// `resolve-model` — the route a selector actually names.
///
/// The eval driver runs this before launch so a selector is admitted by the
/// resolver the run will use. Before this existed the driver validated the
/// selector against its own catalog reader, agreed with it, and the binary then
/// disagreed and fell through to the local passthrough provider — the run died
/// on a refused connection to Ollama with zero model calls, and nothing in the
/// verdict named the selector as the cause.
pub fn run_resolve_model(project_root: &str, args: &ResolveModelArgs) -> Result<Value> {
    let requested = args
        .model
        .as_deref()
        .map(str::trim)
        .filter(|m| !m.is_empty());
    let resolved = if args.require_credential {
        crate::model_resolve::resolve_model_route(project_root, requested)
    } else {
        crate::model_resolve::resolve_model(project_root, requested)
    };
    let resolved = resolved.map(|resolved| {
        let refusal = privacy_admission_refusal(
            std::path::Path::new(project_root),
            &resolved.provider,
            &resolved.model_id,
            None,
        );
        (resolved, refusal)
    });
    match resolved {
        Ok((_, Err(invalid))) => Err(invalid),
        Ok((resolved, Ok(Some(refusal)))) => Err(crate::command_error::CommandError::new(
            1,
            json!({
                "error": refusal.message,
                "requested": requested,
                "resolved": {"provider": resolved.provider, "modelId": resolved.model_id},
                "reason": "privacy_refused",
                "governing_rule": refusal.governing_rule,
                "ok": false,
            }),
        )
        .into()),
        Ok((resolved, Ok(None))) => Ok(json!({
            "requested": requested,
            "resolved": {
                "provider": resolved.provider,
                "modelId": resolved.model_id,
                "harnSelector": resolved.harn_selector(),
                "logicalModel": resolved.logical_model,
                "routeSubstitutedFrom": resolved.route_substituted_from,
            },
            "credentialChecked": args.require_credential,
            "ok": true,
        })),
        // A structured failure, not prose: the eval driver lifts `reason`
        // straight into the verdict sidecar's `abort_category`, so the cause
        // survives even when nobody reads the run log.
        Err(error) => Err(crate::command_error::CommandError::new(
            1,
            json!({
                "error": error.to_string(),
                "requested": requested,
                "reason": error.code(),
                "ok": false,
            }),
        )
        .into()),
    }
}

/// A route the saved privacy ceiling refuses: the plain sentence for the
/// reader and Harn's governing rule for scripts.
pub(crate) struct PrivacyRefusal {
    pub message: String,
    pub governing_rule: String,
}

/// The refusal when Harn would not admit this route, from
/// Harn's admission preview. One owner, so `resolve-model` never reports `ok`
/// for a route `agent` then refuses. `config` overrides the machine profile
/// for tests.
pub(crate) fn privacy_admission_refusal(
    project_root: &std::path::Path,
    provider: &str,
    model: &str,
    config: Option<&std::path::Path>,
) -> Result<Option<PrivacyRefusal>> {
    burin_tui_engine::validate_provider_endpoint(project_root, provider)?;
    let preview = burin_tui_engine::data_controls_preview(provider, model, config)
        .map_err(|invalid| super::selfcontained::usage_err(&invalid.to_string()))?;
    let cause = if preview.refused_by_posture {
        burin_tui_session_core::InferenceRefusalCause::DataPosture
    } else {
        burin_tui_session_core::InferenceRefusalCause::PrivacyBoundary
    };
    Ok(preview
        .admission_refusal_rule
        .map(|governing_rule| PrivacyRefusal {
            message: burin_tui_session_core::inference_route_refusal_summary(
                Some(&format!("{provider}/{model}")),
                burin_tui_session_core::PolicyStopSurface::Headless,
                cause,
            ),
            governing_rule,
        }))
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use burin_tui_util::model_selection_config;
    use burin_tui_util::test_env::EnvGuard;
    use serde_json::json;

    use super::*;

    const KEYS: &[&str] = &[
        "BURIN_HOME",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
        "ZAI_REGION",
        "ZAI_BASE_URL",
        "OLLAMA_HOST",
    ];

    /// One local default route and one hosted route, so the catalog default and
    /// a saved hosted choice can never be confused for each other.
    fn write_catalog(root: &Path) {
        burin_tui_util::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &burin_tui_util::paths::project_provider_catalog_path(root),
            &json!({
                "providers": [
                    { "id": "ollama", "classification": "local", "auth": { "required": false, "env": [] } },
                    { "id": "openai", "classification": "hosted", "auth": { "required": false, "env": [] } }
                ],
                "models": [
                    { "id": "devstral-small-2:24b", "provider": "ollama" },
                    { "id": "gpt-5.6-luna", "provider": "openai" }
                ],
                "aliases": [
                    { "name": "devstral-small-2", "model_id": "devstral-small-2:24b", "provider": "ollama" }
                ],
                "qc_defaults": { "ollama": "devstral-small-2:24b" }
            })
            .to_string(),
        );
    }

    /// Write the saved explicit user choice the IDE and TUI both persist.
    fn write_saved_choice(home: &Path) {
        std::fs::write(
            home.join("config.json"),
            json!({
                "modelSelection": {
                    "provider": "openai",
                    "modelId": "gpt-5.6-luna",
                    "preference": "user"
                },
                "privacy": { "inferenceReach": "anyHosted", "allowTrainingDiscounts": false }
            })
            .to_string(),
        )
        .unwrap();
    }

    fn args(model: Option<&str>) -> ResolveModelArgs {
        ResolveModelArgs {
            model: model.map(str::to_string),
            require_credential: false,
        }
    }

    /// The defect this guards: `resolve-model` with no flag answered the
    /// catalog default while the run it was clearing used the saved choice, so
    /// an eval measured a different model than the probe reported.
    #[test]
    fn omitted_model_reports_the_saved_user_choice() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        write_catalog(project.path());
        write_saved_choice(home.path());
        guard.set("BURIN_HOME", home.path());
        // The host applies the saved choice before dispatch, exactly as
        // `runner::run` does.
        model_selection_config::apply_persisted_process_environment();

        let value =
            run_resolve_model(&project.path().to_string_lossy(), &args(None)).expect("resolves");

        assert_eq!(value["resolved"]["provider"], json!("openai"));
        assert_eq!(value["resolved"]["modelId"], json!("gpt-5.6-luna"));
    }

    #[test]
    fn an_explicit_selector_still_wins_over_the_saved_choice() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        write_catalog(project.path());
        write_saved_choice(home.path());
        guard.set("BURIN_HOME", home.path());
        model_selection_config::apply_persisted_process_environment();

        let value = run_resolve_model(
            &project.path().to_string_lossy(),
            &args(Some("devstral-small-2")),
        )
        .expect("resolves");

        assert_eq!(value["resolved"]["provider"], json!("ollama"));
        assert_eq!(value["resolved"]["modelId"], json!("devstral-small-2:24b"));
    }

    #[test]
    fn an_environment_pin_still_wins_over_the_saved_choice() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        write_catalog(project.path());
        write_saved_choice(home.path());
        guard.set("BURIN_HOME", home.path());
        guard.set("HARN_LLM_PROVIDER", "ollama");
        guard.set("HARN_LLM_MODEL", "devstral-small-2:24b");
        model_selection_config::apply_persisted_process_environment();

        let value =
            run_resolve_model(&project.path().to_string_lossy(), &args(None)).expect("resolves");

        assert_eq!(value["resolved"]["provider"], json!("ollama"));
        assert_eq!(value["resolved"]["modelId"], json!("devstral-small-2:24b"));
    }

    #[test]
    fn no_saved_choice_reports_when_the_catalog_default_is_unavailable() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        write_catalog(project.path());
        guard.set("BURIN_HOME", home.path());
        guard.set("OLLAMA_HOST", "http://127.0.0.1:0");
        model_selection_config::apply_persisted_process_environment();

        let error = run_resolve_model(&project.path().to_string_lossy(), &args(None)).unwrap_err();
        assert!(error.to_string().contains("No automatic model is ready"));
    }

    #[test]
    fn a_route_the_privacy_ceiling_refuses_is_refused_with_a_plain_next_step() {
        let temp = tempfile::tempdir().unwrap();
        let unsaved = temp.path().join("unsaved.json");
        let any_hosted = temp.path().join("any-hosted.json");
        std::fs::write(
            &any_hosted,
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false}}"#,
        )
        .unwrap();
        let (provider, model) = ("fireworks", "accounts/fireworks/models/gpt-oss-120b");

        let refusal = privacy_admission_refusal(temp.path(), provider, model, Some(&unsaved))
            .unwrap()
            .expect("an unsaved profile keeps inference on this device");
        assert_eq!(refusal.governing_rule, "inference_boundary.local_only");
        let message = refusal.message;
        assert!(message.starts_with("Nothing was sent"), "{message}");
        assert!(
            message.contains(&format!("`{provider}/{model}`")),
            "{message}"
        );
        assert!(message.contains("privacy.inferenceReach"), "{message}");

        assert!(
            privacy_admission_refusal(temp.path(), provider, model, Some(&any_hosted))
                .unwrap()
                .is_none(),
            "a saved anyHosted ceiling admits a hosted route"
        );
    }

    /// The defect this guards: `resolve-model` answered `ok: true` for a route
    /// the run then refused, so the eval driver admitted a run that sent nothing.
    #[test]
    fn resolve_model_refuses_a_hosted_route_the_privacy_setting_forbids() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        write_catalog(project.path());
        burin_tui_util::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
        guard.set("BURIN_HOME", home.path());
        model_selection_config::apply_persisted_process_environment();
        let hosted = Some("openai/gpt-5.6-luna");

        let refusal = run_resolve_model(&project.path().to_string_lossy(), &args(hosted))
            .expect_err("an unsaved privacy setting keeps inference on this device");
        let refusal = refusal
            .downcast_ref::<crate::command_error::CommandError>()
            .expect("the refusal is a structured result");
        assert_eq!(refusal.value["ok"], json!(false));
        assert_eq!(refusal.value["reason"], json!("privacy_refused"));
        std::fs::write(
            home.path().join("config.json"),
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":true}}"#,
        )
        .unwrap();
        let allowed = run_resolve_model(&project.path().to_string_lossy(), &args(hosted))
            .expect("the same route resolves when hosted inference is allowed");
        assert_eq!(allowed["resolved"]["provider"], json!("openai"));
        assert_eq!(allowed["resolved"]["modelId"], json!("gpt-5.6-luna"));
    }

    #[test]
    fn resolve_model_refuses_a_route_with_unknown_training_policy() {
        let guard = EnvGuard::new(KEYS);
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        guard.set("BURIN_HOME", home.path());
        guard.set("ZAI_REGION", "cn");
        std::fs::write(
            home.path().join("config.json"),
            r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":false}}"#,
        )
        .unwrap();
        model_selection_config::apply_persisted_process_environment();
        let refusal = run_resolve_model(
            &project.path().to_string_lossy(),
            &args(Some("zai/glm-5.3")),
        )
        .expect_err("unknown training policy cannot satisfy the no-training ceiling");
        let refusal = refusal
            .downcast_ref::<crate::command_error::CommandError>()
            .unwrap();
        assert_eq!(refusal.value["reason"], json!("privacy_refused"));
        assert_eq!(
            refusal.value["governing_rule"],
            json!("inference_boundary.training_unknown")
        );
    }
}
