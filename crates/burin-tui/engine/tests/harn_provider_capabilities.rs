//! The capabilities the embedded runtime resolves are the capabilities the
//! provider catalog advertises.
//!
//! The catalog that the model picker, headless resolution and evals read is
//! exported with Burin's `harn.toml` `[capabilities]` overlay. Every embedded
//! server (TUI, headless, eval, and the IDE's `burin acp-serve`) is built by
//! one engine config builder, which installs `burin_capability_overlay()`.
//! When those two drifted, the catalog said fenced JSON for the default
//! Fireworks GPT-OSS route while the runtime resolved Harn's built-in heredoc
//! row and steered every request back to text (bc#9374).

use std::path::Path;

use burin_tui_engine::burin_capability_overlay;
use burin_tui_util::model_catalog::ProviderCatalog;
use harn_vm::llm::capabilities::{clear_user_overrides, lookup, set_user_overrides};

fn generated_catalog() -> ProviderCatalog {
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .canonicalize()
        .expect("repo root");
    ProviderCatalog::load_for_project(&repo_root.to_string_lossy())
        .expect("generated provider catalog loads")
}

#[test]
fn every_catalog_route_resolves_the_catalogs_tool_contract_at_runtime() {
    let catalog = generated_catalog();
    set_user_overrides(burin_capability_overlay());
    let mut checked = 0;
    let mut drift = Vec::new();
    for model in &catalog.models {
        let caps = lookup(&model.provider, &model.id);
        let advertised = &model.tool_support;
        if advertised.preferred_format.is_some()
            && caps.preferred_tool_format != advertised.preferred_format
        {
            drift.push(format!(
                "{}:{} preferred_format catalog={:?} runtime={:?}",
                model.provider, model.id, advertised.preferred_format, caps.preferred_tool_format
            ));
        }
        if advertised.parity.is_some() && caps.tool_mode_parity != advertised.parity {
            drift.push(format!(
                "{}:{} parity catalog={:?} runtime={:?}",
                model.provider, model.id, advertised.parity, caps.tool_mode_parity
            ));
        }
        checked += 1;
    }
    clear_user_overrides();
    assert!(checked > 0, "the generated catalog lists no models");
    assert!(
        drift.is_empty(),
        "the runtime resolves a different tool contract than the catalog advertises:\n{}",
        drift.join("\n")
    );
}

#[test]
fn the_default_route_keeps_the_tool_format_the_catalog_selects() {
    let catalog = generated_catalog();
    let default = catalog
        .default_model()
        .expect("the catalog names a default");
    let selected = default
        .tool_format
        .clone()
        .expect("the default route selects a tool format");

    set_user_overrides(burin_capability_overlay());
    let caps = lookup(&default.provider, &default.model_id);
    clear_user_overrides();

    // Harn steers a `json` request back to `text` when the route prefers `text`.
    assert_eq!(
        caps.preferred_tool_format.as_deref(),
        Some(selected.as_str()),
        "{}:{} must resolve the catalog-selected `{selected}` contract, not be steered",
        default.provider,
        default.model_id,
    );
}

#[test]
fn llamacpp_qwen_q4_uses_measured_fallback_and_preserves_builtin_capabilities() {
    set_user_overrides(burin_capability_overlay());

    let caps = lookup("llamacpp", "qwen3.6-35b-a3b-ud-q4-k-xl");
    let q5 = lookup("llamacpp", "qwen3.6-35b-a3b-ud-q5-k-xl");
    clear_user_overrides();

    assert!(caps.honors_chat_template_kwargs);
    assert!(caps.reserved_tool_call_token);
    assert!(!caps.supports_assistant_prefill);
    assert!(caps.native_tools);
    assert_eq!(caps.preferred_tool_format.as_deref(), Some("text"));
    assert_eq!(caps.tool_mode_parity.as_deref(), Some("native_unreliable"));
    assert_eq!(q5.preferred_tool_format.as_deref(), Some("native"));
    assert_eq!(q5.tool_mode_parity.as_deref(), Some("interchangeable"));
}
