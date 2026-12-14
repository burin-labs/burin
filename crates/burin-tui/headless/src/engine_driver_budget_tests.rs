//! bc#8376: the delegated-pipeline surface must arm the one resolved ceiling.
//!
//! Its own file because `engine_driver_tests.rs` is at the Rust file-length
//! cap.

use super::pipeline_budget;

/// bc#8376 falsifier for the delegated-pipeline surface.
///
/// Every non-agent pipeline the headless binary runs in-process, the pr-monitor
/// among them, must start under the ceiling the user resolved. Revert
/// [`pipeline_budget`] to the process-environment-only budget this path used to
/// read and this goes red, because that entry point ignores
/// `~/.burin/config.json` entirely.
///
/// It asks the budget seam directly rather than building an engine
/// configuration. The wider construction runs a sandbox preflight, so a runner
/// that cannot install a confinement failed this before it reached the
/// assertion, on a question that has nothing to do with spend.
#[test]
fn a_delegated_pipeline_runs_under_the_users_resolved_ceiling() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_SPEND_LIMIT_USD",
        "BURIN_SPEND_LIMIT_TOKENS",
    ]);
    let home = tempfile::TempDir::new().expect("temp burin home");
    std::fs::write(
        home.path().join("config.json"),
        r#"{"agent":{"spendingLimits":{"maxCostUsd":3.25}}}"#,
    )
    .expect("write config");
    guard.set("BURIN_HOME", home.path());

    assert_eq!(
        pipeline_budget().expect("resolve budget").max_cost_usd,
        Some(3.25),
        "the delegated-pipeline path must arm the resolved ceiling, not a process-env-only budget"
    );
}
