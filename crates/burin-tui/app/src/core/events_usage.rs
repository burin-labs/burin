//! Attributing one provider iteration: whose tokens, which model, which server.
//!
//! Split out of `events.rs`, which sits at the file-length cap. These belong
//! together because they project the shared usage reduction into session state.

use super::*;

pub(super) fn apply_iteration_usage(app: &mut App, params: &Value) {
    let totals = app.turn_acc.usage_totals;
    append_usage_delta(app, params, totals);
    app.runtime.sync_usage_totals_from_turn(
        totals.input_tokens,
        totals.output_tokens,
        totals.cache_read_tokens,
        totals.cache_write_tokens,
        totals.cost_usd,
    );
    app.runtime.set_cost_is_floor(totals.cost_is_floor);
    let attempts = app.turn_acc.usage_llm_call_attempts();
    app.runtime
        .sync_llm_counts_from_turn(app.turn_acc.llm_call_count, attempts);
}

pub(super) fn apply_live_spend(app: &mut App) {
    if let Some(checkpoint) = app.turn_acc.live_spend_checkpoint() {
        // Preparation and final review calls settle outside loop iterations.
        let totals = checkpoint.totals;
        app.runtime
            .sync_live_spend_from_turn(burin_tui_state::Spent {
                usd: totals.cost_usd,
                is_floor: totals.cost_is_floor,
            });
    }
}

/// Persist the delta between adjacent normalized checkpoints in this turn.
pub(super) fn append_usage_delta(app: &mut App, params: &Value, current: UsageTotals) {
    let previous_turn = app
        .turn_acc
        .usage_checkpoints
        .iter()
        .rev()
        .nth(1)
        .map(|checkpoint| checkpoint.totals)
        .unwrap_or_default();
    let turn_delta = current.delta_since(previous_turn);
    let Some(record) = UsageRecord::new(
        current_epoch_ms(),
        usage_session_id(app, params),
        usage_provider(app, params),
        usage_model(app, params),
        turn_delta,
    )
    .map(|record| {
        record
            .with_serving_base_url(usage_serving_base_url(params))
            .with_inference_boundary_rule(string_path(
                params,
                &["iterationInfo", "inference_boundary_rule"],
            ))
            .with_cache_supported(cache_supported_from_event(params))
    }) else {
        return;
    };
    let path = project_usage_store_path(&app.project_root);
    if let Err(error) = append_project_record(&app.project_root, &record) {
        // Startup named the linked folder; repeating it every turn adds nothing.
        if burin_tui_util::burin_dir::linked_folder(&app.project_root, "").is_some() {
            return;
        }
        app.set_ui_notice_sticky(Some(format!(
            "Could not write usage record to {}: {error}",
            path.display()
        )));
    }
}

fn usage_session_id(app: &App, params: &Value) -> String {
    string_path(params, &["sessionId"])
        .or(app.session_id.as_deref())
        .unwrap_or("unknown")
        .to_string()
}

/// The provider the frame names, else the session's own selection.
///
/// The fallback reads typed session state so concurrent sessions cannot change
/// the provider attributed to this usage record.
fn usage_provider(app: &App, params: &Value) -> String {
    if let Some(provider) = string_path(params, &["iterationInfo", "provider"])
        .or_else(|| string_path(params, &["provider"]))
    {
        return provider.to_string();
    }
    non_empty(app.host_session_controls.selected_model().provider)
        .unwrap_or_else(|| "unknown".to_string())
}

/// The model the frame names, else the session's own selection. See
/// [`usage_provider`] for why the fallback is not `HARN_LLM_MODEL`.
fn usage_model(app: &App, params: &Value) -> String {
    if let Some(model) = string_path(params, &["iterationInfo", "model"])
        .or_else(|| string_path(params, &["iterationInfo", "model_id"]))
        .or_else(|| string_path(params, &["model"]))
        .or_else(|| string_path(params, &["modelId"]))
    {
        return model.to_string();
    }
    non_empty(app.host_session_controls.selected_model().model)
        .unwrap_or_else(|| "unknown".to_string())
}

fn usage_serving_base_url(params: &Value) -> Option<&str> {
    string_path(params, &["iterationInfo", "serving_base_url"])
}

fn non_empty(value: String) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_string())
}
