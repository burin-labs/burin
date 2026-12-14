//! Admission and isolation for embedded Harn VM test lanes.

mod common;

use std::path::Path;
use std::sync::Mutex;

use common::{
    acquire_headless_process_lane, configured_headless_test_lanes, HEADLESS_LANE_COUNT_ENV,
    HEADLESS_LANE_DIR_ENV,
};

static LANE_ENV_LOCK: Mutex<()> = Mutex::new(());

fn with_lane_env(lanes: &str, dir: &Path, body: impl FnOnce()) {
    let _guard = LANE_ENV_LOCK.lock().expect("lane env lock");
    let previous_lanes = std::env::var_os(HEADLESS_LANE_COUNT_ENV);
    let previous_dir = std::env::var_os(HEADLESS_LANE_DIR_ENV);
    std::env::set_var(HEADLESS_LANE_COUNT_ENV, lanes);
    std::env::set_var(HEADLESS_LANE_DIR_ENV, dir);
    body();
    match previous_lanes {
        Some(value) => std::env::set_var(HEADLESS_LANE_COUNT_ENV, value),
        None => std::env::remove_var(HEADLESS_LANE_COUNT_ENV),
    }
    match previous_dir {
        Some(value) => std::env::set_var(HEADLESS_LANE_DIR_ENV, value),
        None => std::env::remove_var(HEADLESS_LANE_DIR_ENV),
    }
}

#[test]
fn unset_and_invalid_lane_counts_fail_closed_to_one() {
    let dir = tempfile::tempdir().expect("lane dir");
    with_lane_env("0", dir.path(), || {
        assert_eq!(configured_headless_test_lanes(), 1);
    });
    with_lane_env("17", dir.path(), || {
        assert_eq!(configured_headless_test_lanes(), 1);
    });
    with_lane_env("nope", dir.path(), || {
        assert_eq!(configured_headless_test_lanes(), 1);
    });
}

#[test]
fn two_lanes_admit_two_callers_and_isolate_tmpdirs() {
    let dir = tempfile::tempdir().expect("lane dir");
    with_lane_env("2", dir.path(), || {
        let first = acquire_headless_process_lane();
        let second = acquire_headless_process_lane();
        assert_ne!(first.id, second.id);
        assert_ne!(first.tmpdir, second.tmpdir);
        assert!(first.tmpdir.starts_with(dir.path()));
        assert!(second.tmpdir.starts_with(dir.path()));
        let mut cmd = std::process::Command::new("true");
        first.apply_isolation(&mut cmd);
        assert!(first.tmpdir.join("xdg-cache").is_dir());
        assert!(first.tmpdir.join("xdg-runtime").is_dir());
    });
}
