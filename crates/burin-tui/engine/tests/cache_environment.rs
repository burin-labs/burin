//! The real cache owner must see an explicit bypass through a granted session.

use std::path::Path;
use std::time::Duration;

use burin_tui_engine::declared_session_environment;
use serde_json::{json, Value};

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

#[tokio::test(flavor = "multi_thread")]
async fn cache_bypass_crosses_the_granted_engine_boundary_without_mock_answers() {
    let guard = common::EnvGuard::new(&["BURIN_CACHE_DISABLE", "BURIN_LLM_MOCK_PATH"]);
    guard.set("BURIN_CACHE_DISABLE", "1");
    guard.remove("BURIN_LLM_MOCK_PATH");
    let project = tempfile::tempdir().expect("private project");
    let cache_owner = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/pipelines/lib/runtime/llm-caller.harn")
        .canonicalize()
        .expect("actual pipeline cache owner");
    let source = format!(
        r#"
import {{ cache_disabled }} from {cache_owner}
fn main(harness: Harness) {{
  let result = {{
    switch: harness.env.get("BURIN_CACHE_DISABLE"),
    mock: harness.env.get("BURIN_LLM_MOCK_PATH"),
    disabled: cache_disabled(harness.env),
  }}
  let response = json_stringify(result)
  harness.runtime.emit_response({{text: response}})
  return response
}}
"#,
        cache_owner = serde_json::to_string(&cache_owner).expect("quoted module path"),
    );
    // The unit regression binds the product table to this same declaration
    // owner. Here the policy crosses the real ACP session/new boundary.
    for (names, expected) in [
        (
            vec!["BURIN_CACHE_DISABLE".to_string()],
            json!({"switch": "1", "mock": null, "disabled": true}),
        ),
        (
            vec![],
            json!({"switch": null, "mock": null, "disabled": false}),
        ),
    ] {
        let declaration = declared_session_environment(&names, &[]).expect("declared policy");
        assert_eq!(declaration.policy.kind.as_str(), "granted");
        let (actual, _) = common::run_engine_probe_with_environment(
            project.path().to_str().expect("UTF-8 fixture path"),
            &source,
            Duration::from_secs(60),
            declaration.policy,
        )
        .await;
        assert_ne!(actual, Value::Null, "an absent probe result proves nothing");
        assert_eq!(actual, expected);
    }
}
