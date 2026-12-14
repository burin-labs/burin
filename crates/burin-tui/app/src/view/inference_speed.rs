//! Harn's typed speed update projected onto the label host-core words for
//! both hosts.

use burin_host_core::inference_speed::{
    inference_speed_label, InferenceSpeedFacts, InferenceSpeedLabel,
};
use burin_tui_state::InferenceSpeedSample;

pub(crate) fn speed_label(sample: &InferenceSpeedSample) -> Option<InferenceSpeedLabel> {
    inference_speed_label(&InferenceSpeedFacts {
        phase: sample.phase.clone(),
        is_final: sample.is_final,
        time_to_first_token_ms: sample.time_to_first_token_ms,
        output_tokens: sample.output_tokens,
        output_tokens_per_second: sample
            .output_tokens_per_second
            .as_ref()
            .and_then(serde_json::Number::as_f64),
        token_source: sample.token_source.clone(),
    })
}

pub(super) fn speed_summary(sample: Option<&InferenceSpeedSample>) -> String {
    sample
        .and_then(speed_label)
        .map(|label| label.detail)
        .unwrap_or_else(|| "not measured yet".to_owned())
}
