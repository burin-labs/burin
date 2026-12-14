//! bc#5160: standing `/lane` projects `lane_mode` and arms suite baseline flags.

use super::*;
use serde_json::{json, Map};
use tempfile::TempDir;

fn ok(resp: HostResponse) -> Value {
    match resp {
        HostResponse::Ok(v) => v,
        HostResponse::Err { code, message } => {
            panic!("expected Ok, got Err({code}, {message})")
        }
    }
}

fn host_call(r: &BurinHostResponder, name: &str, args: Value) -> Value {
    ok(r.respond("host/call", &json!({ "name": name, "args": args })))
}

#[test]
fn runtime_pipeline_input_projects_lane_mode_and_arms_suite_baseline() {
    let dir = TempDir::new().unwrap();
    let r = BurinHostResponder::new(dir.path().to_path_buf());
    let idle = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(idle["lane_mode"], json!(false));
    assert!(
        idle.pointer("/feature_flag_variants/agent.baseline_verify")
            .is_none(),
        "idle sessions must not product-arm baseline_verify: {idle}"
    );

    r.session_controls().set_lane_mode(true);
    let armed = host_call(&r, "runtime.pipeline_input", json!({}));
    assert_eq!(armed["lane_mode"], json!(true));
    assert_eq!(
        armed["feature_flag_variants"]["agent.baseline_verify"],
        json!("on")
    );
    assert_eq!(
        armed["feature_flag_variants"]["agent.baseline_diff_gate"],
        json!("on")
    );

    let config = HostConfig {
        pipeline_input_overlay: Map::from_iter([(
            "feature_flag_variants".to_string(),
            json!({
                "agent.baseline_verify": "off",
                "agent.baseline_diff_gate": "off",
            }),
        )]),
        ..Default::default()
    };
    let r2 = BurinHostResponder::with_config(dir.path().to_path_buf(), config);
    r2.session_controls().set_lane_mode(true);
    let respect_off = host_call(&r2, "runtime.pipeline_input", json!({}));
    assert_eq!(
        respect_off["feature_flag_variants"]["agent.baseline_verify"],
        json!("off")
    );
    assert_eq!(
        respect_off["feature_flag_variants"]["agent.baseline_diff_gate"],
        json!("off")
    );
}
