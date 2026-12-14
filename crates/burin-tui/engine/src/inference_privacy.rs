//! The engine's projections of the machine's saved inference privacy ceiling.
//!
//! Missing consent permits local inference only. A damaged profile refuses.

use anyhow::{Context, Result};

/// The mandatory host floor for an embedded ACP server.
pub(crate) fn host_boundary() -> Result<harn_vm::llm::api::InferenceBoundary> {
    boundary_of(&load()?)
}

fn boundary_of(
    profile: &burin_tui_util::privacy_profile::PrivacyProfile,
) -> Result<harn_vm::llm::api::InferenceBoundary> {
    serde_json::from_str(&profile.host_boundary_json())
        .context("could not project inference privacy authority")
}

/// The ceiling as the child-process environment value Harn reads.
pub(crate) fn host_boundary_json() -> Result<String> {
    Ok(load()?.host_boundary_json())
}

/// The in-process literal grant carrying the effective ceiling.
pub(crate) fn session_grant() -> Result<harn_vm::security::GrantSpec> {
    Ok(harn_vm::security::GrantSpec {
        name: "burin-inference-boundary".to_string(),
        source: harn_vm::security::GrantSourceSpec::Literal {
            value: host_boundary_json()?,
        },
        expose_as_env: Some(burin_tui_util::privacy_profile::HOST_BOUNDARY_ENV.to_string()),
        for_command: None,
        expose_to: harn_vm::security::GrantAudience::InProcess,
    })
}

/// What a model request on the selected route carries for data handling, as
/// Harn resolves it. Burin renders these facts; it decides none of them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DataControlsPreview {
    /// Inference sends the strictest available posture rather than leaving the
    /// provider's own default in place.
    pub strictest_posture: bool,
    /// The route's training declaration (`trains`, `does_not_train`,
    /// `unspecified`): its model row's when it has one, else its provider's.
    /// `None` when neither level has been researched.
    pub training_default: Option<String>,
    /// The route's own handling note, else its provider's.
    pub note: Option<String>,
    /// The posture in force refuses this route outright.
    pub refused_by_posture: bool,
    /// Harn's governing rule when the route is not admitted, so inference
    /// would send nothing. An unsaved profile is the local-only ceiling.
    pub admission_refusal_rule: Option<String>,
    /// Harn resolved this route in its catalog. When it did not, the route
    /// facts above are absent rather than defaulted.
    pub route_resolved: bool,
}

/// Harn's admission preview for the selected route under the ceiling saved at
/// `config` (the machine profile when `None`). A damaged profile is an error,
/// because inference refuses it rather than sending provider defaults.
pub fn data_controls_preview(
    provider: &str,
    model: &str,
    config: Option<&std::path::Path>,
) -> Result<DataControlsPreview, burin_tui_util::privacy_profile::InvalidPrivacyProfile> {
    use burin_tui_util::privacy_profile::{self, InvalidPrivacyProfile};
    let profile = match config {
        Some(path) => privacy_profile::load_from_path(path),
        None => privacy_profile::load(),
    }?
    .unwrap_or_default();
    let boundary = boundary_of(&profile).map_err(|_| InvalidPrivacyProfile)?;
    let snapshot = harn_vm::llm::api::preview_inference_admission(
        &harn_vm::llm::api::InferenceAdmissionRequest {
            provider: provider.to_string(),
            model: model.to_string(),
            boundary: Some(boundary),
            data_controls: None,
        },
    );
    Ok(DataControlsPreview {
        strictest_posture: snapshot.data_posture
            == harn_vm::llm_config::DataPosture::StrictestAvailable,
        training_default: snapshot.training_default,
        note: snapshot.data_controls_note,
        refused_by_posture: snapshot.data_controls_refusal
            == Some(harn_vm::llm::api::DataControlsRefusal::TrainingWithoutControl),
        admission_refusal_rule: (snapshot.status
            != harn_vm::llm::api::InferenceAdmissionStatus::Admitted)
            .then(|| {
                snapshot
                    .governing_rule
                    .unwrap_or_else(|| "inference_boundary".to_string())
            }),
        route_resolved: snapshot.data_controls_outcome.is_some(),
    })
}

fn load() -> Result<burin_tui_util::privacy_profile::PrivacyProfile> {
    Ok(burin_tui_util::privacy_profile::load()
        .context("could not prepare inference privacy authority")?
        .unwrap_or_default())
}
