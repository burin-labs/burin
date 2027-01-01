//! Temporary: what the follower costs on Linux. Removed before the merge.
#![cfg(target_os = "linux")]

use std::io::Write as _;
use std::time::Duration;

fn follower_nanoseconds() -> u64 {
    for task in std::fs::read_dir("/proc/self/task").unwrap().flatten() {
        let name = std::fs::read_to_string(task.path().join("comm")).unwrap_or_default();
        if name.starts_with("burin-started") {
            let stat = std::fs::read_to_string(task.path().join("schedstat")).unwrap();
            return stat.split(' ').next().unwrap().parse().unwrap();
        }
    }
    panic!("the follower does not run");
}

#[test]
fn idle_cost() {
    use burin_tui_util::started_programs::{follow, follow_closely};
    // As many threads as the terminal app has, and a tool server and a language
    // server that run all the time.
    for _ in 0..30 {
        std::thread::spawn(std::thread::park);
    }
    use std::os::unix::process::CommandExt;
    let mut servers = [false, true].map(|own_group| {
        let mut command = std::process::Command::new("sleep");
        command.arg("600");
        if own_group {
            command.process_group(0);
        }
        command.spawn().unwrap()
    });
    follow();
    for closely in [true, false] {
        follow_closely(closely);
        std::thread::sleep(Duration::from_secs(1));
        let before = follower_nanoseconds();
        std::thread::sleep(Duration::from_secs(60));
        let used = follower_nanoseconds() - before;
        // Straight to stderr, which the test runner does not hold back.
        writeln!(
            std::io::stderr(),
            "\nIDLE COST closely={closely}: {:.3} ms in 60 s, {:.3}% of a core",
            used as f64 / 1e6,
            used as f64 / 6e8
        )
        .unwrap();
    }
    for server in &mut servers {
        server.kill().unwrap();
        server.wait().unwrap();
    }
}
