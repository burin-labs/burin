//! A native crash names its frames on stderr and still dies
//! by its own signal.
//!
//! Drives the shipped binary through `main`, because the report is only as
//! good as its installation point: a handler installed after the fault site,
//! or one that swallowed the signal, would pass any in-process test.

#![cfg(any(target_os = "macos", all(target_os = "linux", target_env = "gnu")))]

use std::os::unix::process::ExitStatusExt;

#[test]
fn a_native_fault_reports_its_frames_and_dies_by_the_same_signal() {
    let output = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
        .arg("--version")
        .env("BURIN_DEBUG_FATAL_SIGNAL", "segv")
        .output()
        .expect("spawn burin");
    let stderr = String::from_utf8_lossy(&output.stderr);
    // The kernel's name for a read of a PROT_NONE page.
    let (expected, name) = if cfg!(target_os = "macos") {
        (libc::SIGBUS, "SIGBUS")
    } else {
        (libc::SIGSEGV, "SIGSEGV")
    };

    assert_eq!(
        output.status.signal(),
        Some(expected),
        "the process must still die by {name}, not exit or abort: {}\n{stderr}",
        output.status,
    );
    let report = stderr
        .find(&format!("burin: fatal signal {name};"))
        .map(|start| &stderr[start..])
        .unwrap_or_else(|| panic!("no fatal-signal report on stderr:\n{stderr}"));
    let frames = report
        .lines()
        .skip(1)
        .filter(|line| !line.trim().is_empty())
        .count();
    assert!(
        frames >= 2,
        "the report must carry native frames, got {frames}:\n{report}"
    );
    assert!(output.stdout.is_empty(), "the fault precedes any stdout");

    // The first line names the fault the kernel delivered: a positive si_code
    // and the exact address the trigger touched. A sent signal or a stale
    // address would fail here even with frames present.
    let header = report.lines().next().unwrap_or_default();
    let si_code: i32 = field(header, "si_code=")
        .parse()
        .unwrap_or_else(|_| panic!("no si_code in the report header: {header}"));
    assert!(
        si_code > 0,
        "a kernel fault has a positive si_code: {header}"
    );
    let touched = stderr
        .lines()
        .find_map(|line| line.strip_prefix("burin: debug fault address "))
        .unwrap_or_else(|| panic!("the trigger did not name its address:\n{stderr}"));
    assert_eq!(
        format!("0x{}", field(header, "si_addr=0x")),
        touched.trim(),
        "si_addr must be the address the trigger read: {header}"
    );
}

/// The token after `key` in `line`, up to the next space or `;`.
fn field<'a>(line: &'a str, key: &str) -> &'a str {
    line.split_once(key)
        .map(|(_, rest)| rest.split([' ', ';']).next().unwrap_or_default())
        .unwrap_or_default()
}

/// The negative control: without the request, the same invocation neither
/// faults nor reports, so the test above is measuring the trigger and the
/// handler, not an ambient crash.
#[test]
fn an_ordinary_run_prints_no_fatal_signal_report() {
    let output = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"))
        .arg("--version")
        .env_remove("BURIN_DEBUG_FATAL_SIGNAL")
        .output()
        .expect("spawn burin");
    assert_eq!(
        output.status.signal(),
        None,
        "an ordinary run exits normally"
    );
    assert!(
        !String::from_utf8_lossy(&output.stderr).contains("burin: fatal signal"),
        "no report without a fault"
    );
}
