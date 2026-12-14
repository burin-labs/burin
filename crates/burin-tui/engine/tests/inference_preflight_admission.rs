//! A separate process keeps Harn's provider-config cache independent of the transport fixture.

#[test]
fn preflight_exposes_a_route_denied_by_the_requested_data_posture() {
    let _env = burin_tui_util::test_env::EnvGuard::new(&[
        "HARN_INFERENCE_BOUNDARY_JSON",
        "HARN_PROVIDERS_CONFIG",
        "HARN_HOST_PROVIDERS_CONFIG",
    ]);
    let temp = tempfile::tempdir().unwrap();
    let config = temp.path().join("config.json");
    std::fs::write(
        &config,
        r#"{"privacy":{"inferenceReach":"anyHosted","allowTrainingDiscounts":true}}"#,
    )
    .unwrap();
    let mut overlay = harn_vm::llm_config::ProvidersConfig::default();
    overlay.data_controls_policy.default_posture =
        harn_vm::llm_config::DataPosture::StrictestAvailable;
    harn_vm::llm_config::set_user_overrides(Some(overlay));
    let preview = burin_tui_engine::data_controls_preview(
        "meta",
        "muse-spark-1.3-contributor",
        Some(&config),
    )
    .unwrap();
    assert!(
        preview.refused_by_posture,
        "the route must reach the posture refusal"
    );
    assert_eq!(
        preview.admission_refusal_rule.as_deref(),
        Some("data_controls.training_refused")
    );
}
