//! `runtime.*` builtins: the per-turn `pipeline_input` assembly, the
//! result / resolved-flags / feature-audit capture slots, and bundled pipeline
//! resource reads.
//!
//! Split out of `lib.rs` (#6591) so the responder stays a dispatch table and
//! the input-assembly policy has one file to read.

use burin_tui_permissions::permission_policy::ApprovalResolver;
use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};
use burin_tui_util::paths;
use serde_json::{json, Map, Value};

use super::{approval_policy, tool_surface, unsupported_host_call, BurinHostResponder};

/// Flags the standing `/lane` product path arms so Harn records a known-red
/// suite baseline and can exempt matching pre-existing failures (bc#5160).
const LANE_SUITE_BASELINE_FLAGS: &[&str] = &["agent.baseline_verify", "agent.baseline_diff_gate"];

/// Merge lane suite-baseline flag variants into `pipeline_input` without
/// clobbering an explicit local `"off"` override already present in the map.
fn arm_lane_suite_baseline_flags(payload: &mut Map<String, Value>) {
    let needs_object = !payload
        .get("feature_flag_variants")
        .is_some_and(Value::is_object);
    if needs_object {
        payload.insert(
            "feature_flag_variants".to_string(),
            Value::Object(Map::new()),
        );
    }
    let Some(map) = payload
        .get_mut("feature_flag_variants")
        .and_then(Value::as_object_mut)
    else {
        return;
    };
    for key in LANE_SUITE_BASELINE_FLAGS {
        match map.get(*key).and_then(Value::as_str) {
            Some("off") | Some("false") | Some("disabled") => {}
            _ => {
                map.insert((*key).to_string(), Value::String("on".to_string()));
            }
        }
    }
}

impl BurinHostResponder {
    pub(super) fn dispatch_runtime(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "pipeline_input" => {
                let task = self.controls.turn_task();
                // Read the live model selection fresh every turn so a
                // mid-session `/model` switch re-budgets compaction against the
                // new model's context window on the very next prompt.
                let selection = self.controls.selected_model();
                let mut payload = self.config.pipeline_input_overlay.clone();
                let report = self
                    .controls
                    .connected_services()
                    .or_else(|| self.config.connected_service_report.clone());
                if report.is_some() || payload.contains_key("connected_services") {
                    let (enabled, services, unavailable) =
                        burin_tui_util::connected_services::project_report(report.as_ref());
                    payload.insert("connected_services".to_string(), json!({"enabled": enabled, "services": services, "unavailable": unavailable}));
                }
                payload.remove("user_state_root");
                if let Some(root) = paths::burin_user_state_root() {
                    payload.insert(
                        "user_state_root".to_string(),
                        Value::String(root.to_string_lossy().into_owned()),
                    );
                }
                payload.remove("user_language");
                if let Some(language) = self.controls.user_language() {
                    payload.insert(
                        "user_language".to_string(),
                        json!({"code": language.code, "name": language.prompt_name}),
                    );
                }
                if self.config.consented_folders {
                    if let Some(workspace) =
                        payload.get_mut("workspace").and_then(Value::as_object_mut)
                    {
                        burin_tui_util::workspace_mode::project_consented_roots(
                            workspace,
                            &self.mounted_folders(),
                        );
                    }
                }
                payload.insert("task".to_string(), Value::String(task));
                payload.remove("task_message_id");
                if let Some(mode) = self.controls.turn_mode() {
                    payload.insert("chat_mode".to_string(), Value::String(mode.to_string()));
                }
                if let Some(message_id) = self.controls.turn_message_id() {
                    payload.insert("task_message_id".to_string(), Value::String(message_id));
                }
                payload.insert(
                    "project_root".to_string(),
                    Value::String(self.project_root.to_string_lossy().into_owned()),
                );
                // The run's ONE stable identity. Concurrent-agent coordination keys
                // its presence lease and peer mailbox on this; deriving it inside
                // the pipeline yields a different value per call context.
                if let Some(agent_session_id) = self.controls.agent_session_id() {
                    payload.insert(
                        "agent_session_id".to_string(),
                        Value::String(agent_session_id),
                    );
                }
                payload.insert(
                    "selected_provider".to_string(),
                    Value::String(selection.provider),
                );
                payload.insert("selected_model".to_string(), Value::String(selection.model));
                if !selection.reasoning_effort.is_empty() {
                    payload.insert(
                        "selected_reasoning_effort".to_string(),
                        Value::String(selection.reasoning_effort),
                    );
                }
                if !selection.tool_format.is_empty() {
                    payload.insert(
                        "selected_tool_format".to_string(),
                        Value::String(selection.tool_format),
                    );
                }
                if let Some(context_window) = selection.context_window {
                    payload.insert(
                        "selected_model_context_window".to_string(),
                        Value::Number(context_window.into()),
                    );
                }
                payload.insert("dry_run".to_string(), Value::Bool(self.config.dry_run));
                payload.insert(
                    "hermetic_context".to_string(),
                    Value::Bool(self.config.hermetic_context),
                );
                payload.insert(
                    "interactive_user_present".to_string(),
                    Value::Bool(self.config.interactive_user_present),
                );
                // This surface shows `interaction.ask` and waits for the answer.
                payload.insert(
                    "question_ui_available".to_string(),
                    Value::Bool(self.config.interactive_user_present),
                );
                // Session-stable bootstrap invalidation token (bc#5379). Read
                // fresh per turn so a watcher-driven bump re-walks next turn;
                // absent a watcher it stays 0 (served session-stable).
                payload.insert(
                    "project_config_seq".to_string(),
                    Value::Number(self.controls.project_config_seq().into()),
                );
                let lane_mode = self.controls.lane_mode();
                payload.insert("lane_mode".to_string(), Value::Bool(lane_mode));
                if lane_mode {
                    // Product-arm suite baseline for standing lanes (bc#5160).
                    // Overlay-only: do not mutate ~/.burin/flags*.json.
                    arm_lane_suite_baseline_flags(&mut payload);
                }
                payload.insert(
                    "host_unavailable_tools".to_string(),
                    Value::Array(
                        self.host_unavailable_agent_tools()
                            .into_iter()
                            .map(Value::String)
                            .collect(),
                    ),
                );
                // Who answers an `ask`. Separate key, separate question: the
                // policy document above says which calls reach `ask` at all.
                payload.insert(
                    "approval_resolver".to_string(),
                    Value::String(self.controls.approval_resolver().as_str().to_string()),
                );
                payload.insert(
                    "approval_policy".to_string(),
                    approval_policy::projected_approval_policy(
                        &self.project_root.to_string_lossy(),
                        self.controls.approval_mode(),
                        self.config.explicit_workspace_trust,
                        self.config.external_path_authority,
                        &self.config.external_read_roots,
                        // Whether the untrusted-workspace refusal can be put to
                        // someone as a question. Both halves are required: a
                        // person has to be at a terminal, and the resolver must
                        // not be a blanket yes (bc#8953). The reviewer qualifies:
                        // it never answers the trust question (#12386).
                        self.config.interactive_user_present
                            && self.controls.approval_resolver() != ApprovalResolver::AllowAll,
                    ),
                );
                HostResponse::Ok(Value::Object(payload))
            }
            "set_result" => {
                let Some(text) = args.get("text").and_then(Value::as_str) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "runtime.set_result requires string parameter `text`".to_string(),
                    };
                };
                *self.result.lock().expect("result mutex poisoned") =
                    Some(Value::String(text.to_string()));
                HostResponse::Ok(Value::Bool(true))
            }
            "set_resolved_flags" => {
                // The pipeline reports the RESOLVED flag map (flag key -> resolved
                // variant string) it actually applied this run. Captured verbatim
                // as a JSON object so the eval harness can assert the armed flags
                // were genuinely reachable; a non-object payload is rejected so a
                // malformed report never masquerades as a valid snapshot.
                let Some(flags) = args.get("flags").filter(|value| value.is_object()) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "runtime.set_resolved_flags requires object parameter `flags`"
                            .to_string(),
                    };
                };
                *self
                    .resolved_flags
                    .lock()
                    .expect("resolved flags mutex poisoned") = Some(flags.clone());
                HostResponse::Ok(Value::Bool(true))
            }
            "set_feature_audit" => {
                // The pipeline reports the RUN FEATURE AUDIT TRAIL source (the
                // flag-eval records + expected-active manifest) it built this run when
                // `agent.feature_audit_trail` was ON. Captured verbatim as a JSON
                // object; a non-object payload is rejected so a malformed report never
                // masquerades as a valid audit source.
                let Some(source) = args.get("source").filter(|value| value.is_object()) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "runtime.set_feature_audit requires object parameter `source`"
                            .to_string(),
                    };
                };
                *self
                    .feature_audit
                    .lock()
                    .expect("feature audit mutex poisoned") = Some(source.clone());
                HostResponse::Ok(Value::Bool(true))
            }
            "set_completion_receipt" => {
                // The pipeline forwards the PRODUCT-WRITTEN COMPLETION RECEIPT:
                // what ended the run and what closed each acceptance row, as
                // decided by the completion gate itself. Burin only carries it
                // to a surface a reader sees; it must never synthesize one,
                // because a synthesized receipt is exactly the reconstruction
                // this channel exists to retire. A non-object payload is
                // rejected so a malformed report cannot masquerade as a
                // decision.
                let Some(receipt) = args.get("receipt").filter(|value| value.is_object()) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message:
                            "runtime.set_completion_receipt requires object parameter `receipt`"
                                .to_string(),
                    };
                };
                self.controls.set_completion_receipt(Some(receipt.clone()));
                HostResponse::Ok(Value::Bool(true))
            }
            "set_context_assembly" => {
                // The pipeline forwards the CONTEXT-ASSEMBLY RECEIPT for the
                // turn: which guidance files, layers, and tools reached the
                // model, and at what size. Burin only carries it to a surface a
                // reader sees; it must never synthesize one, because a
                // reconstructed census is exactly the false zero this channel
                // exists to retire. A non-object payload is rejected so a
                // malformed report cannot masquerade as a census.
                let Some(receipt) = args.get("receipt").filter(|value| value.is_object()) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "runtime.set_context_assembly requires object parameter `receipt`"
                            .to_string(),
                    };
                };
                self.controls.set_context_assembly(Some(receipt.clone()));
                HostResponse::Ok(Value::Bool(true))
            }
            "set_abandonment" => {
                // The pipeline forwards Harn's ABANDONMENT RECORD for a run the
                // terminal policy convicted of not doing the work (harn#7915).
                // Harn decides it; Burin only carries it to a surface a person
                // reads, because the terminal kind alone says `completion
                // unverified` and never why. Captured verbatim as a JSON object;
                // a non-object payload is rejected so a malformed report never
                // masquerades as a conviction.
                let Some(record) = args.get("record").filter(|value| value.is_object()) else {
                    return HostResponse::Err {
                        code: JSONRPC_INVALID_PARAMS,
                        message: "runtime.set_abandonment requires object parameter `record`"
                            .to_string(),
                    };
                };
                self.controls.set_abandonment(Some(record.clone()));
                HostResponse::Ok(Value::Bool(true))
            }
            // The pipeline reports the concurrent-agent START-GATE decision it
            // reached this run.
            "set_peer_coordination" => self.peer_coordination.capture(args),
            "read_resource" => {
                let path = args.get("path").and_then(Value::as_str).unwrap_or("");
                HostResponse::Ok(read_pipeline_resource(path))
            }
            _ => unsupported_host_call(&format!("runtime.{op}")),
        }
    }

    fn host_unavailable_agent_tools(&self) -> Vec<String> {
        // Agent tools this host advertises but cannot serve — reported to the
        // pipeline's `without_host_unavailable_tools` filter so they never reach
        // the model (bc#5111 row 3); derived in `tool_surface`.
        tool_surface::unavailable_dashboard_tools(&self.capabilities())
    }
}

/// Serve `runtime.read_resource` from the resolved pipelines root.
///
/// The pipeline's `host_read_resource` wrapper reads bundled pipeline data
/// (e.g. `data/language-catalog.json`) through this capability. Before #2238
/// this op was unimplemented here, so the wrapper got `null` on the headless
/// eval surface AND the interactive TUI; combined with a project root that is
/// not the burin-code checkout, every fallback in `host_read_text_best_effort`
/// missed and `language_catalog()` silently memoized `[]` — which made
/// `ast_add_import` splice imports at line 1 (above `<?php`, above Kotlin's
/// `package`), corrupting files. Same class as #129/#2213: a bundled resource
/// unreachable from a foreign/headless binary. Resolution anchors at
/// [`burin_tui_util::paths::resolve_pipelines_root`], which honors
/// `BURIN_PIPELINE_DIR`/`BURIN_PIPELINE` first — the read serves the SAME
/// pipelines tree that is actually executing.
///
/// The response envelope mirrors the Swift IDE host
/// (`handleRuntimeReadResource`): `{ content }` on success,
/// `{ content: null, error, is_error: true }` on failure.
fn read_pipeline_resource(raw_path: &str) -> Value {
    let trimmed = raw_path.trim();
    if trimmed.is_empty() {
        return resource_error("missing path");
    }
    // Accept both the bundle-relative form (`data/...`) and the repo-relative
    // form (`Sources/BurinCore/Resources/pipelines/data/...`) the pipeline's
    // fallback chain probes, matching the Swift host's normalization.
    let normalized = trimmed
        .strip_prefix("Sources/BurinCore/Resources/pipelines/")
        .or_else(|| trimmed.strip_prefix("./"))
        .unwrap_or(trimmed);
    let Some(root) = burin_tui_util::paths::resolve_pipelines_root() else {
        return resource_error("pipeline resource root unavailable");
    };
    // Canonicalize before the containment check so `..` segments cannot
    // escape the pipelines root (the root itself is already canonical).
    let resolved = match std::fs::canonicalize(root.join(normalized)) {
        Ok(path) => path,
        Err(error) => {
            return resource_error(format!("resource not readable: {trimmed} ({error})"));
        }
    };
    if !resolved.starts_with(&root) {
        return resource_error(format!("resource path escapes pipeline root: {trimmed}"));
    }
    match std::fs::read_to_string(&resolved) {
        Ok(content) => json!({ "content": content }),
        Err(error) => resource_error(format!("resource not readable: {trimmed} ({error})")),
    }
}

fn resource_error(message: impl Into<String>) -> Value {
    json!({ "content": Value::Null, "error": message.into(), "is_error": true })
}
