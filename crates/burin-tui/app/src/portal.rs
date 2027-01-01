use crate::process_supervisor as supervisor;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

const DEFAULT_PORTAL_BASE_URL: &str = "http://127.0.0.1:4175";
const PORTAL_HEALTH_PATH: &str = "/api/health";
const PORTAL_ENTRY: &str = "src/server/index.ts";
const PID_FILE: &str = "portal.pid";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PortalLaunchSource {
    Health,
    Spawned,
    Noop,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PortalLaunchResult {
    pub url: String,
    pub pid: Option<u32>,
    pub already_running: bool,
    pub source: PortalLaunchSource,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PortalStatus {
    pub running: bool,
    pub pid: Option<u32>,
    pub url: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PortalStopResult {
    pub stopped: bool,
}

pub fn portal_base_url() -> String {
    std::env::var("BURIN_PORTAL_URL")
        .ok()
        .map(|value| value.trim().trim_end_matches('/').to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_PORTAL_BASE_URL.to_string())
}

pub fn portal_status() -> PortalStatus {
    PortalStatus {
        running: portal_is_running(Duration::from_millis(1_500)),
        pid: supervisor::read_pid(PID_FILE),
        url: portal_base_url(),
    }
}

pub fn ensure_portal_running(project_root: &str) -> Result<PortalLaunchResult, String> {
    let url = portal_base_url();
    if portal_is_running(Duration::from_millis(1_500)) {
        return Ok(PortalLaunchResult {
            url,
            pid: None,
            already_running: true,
            source: PortalLaunchSource::Health,
        });
    }

    if supervisor::read_pid_value(PID_FILE)
        .is_some_and(|pid| !supervisor::pid_is_safe(pid) || !supervisor::pid_alive(pid))
    {
        supervisor::clear_pid(PID_FILE).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not clear stale portal PID file: {error}",
                error = error
            )
        })?;
    }

    let Some(portal_root) = resolve_portal_root(project_root) else {
        return Ok(PortalLaunchResult {
            url,
            pid: None,
            already_running: false,
            source: PortalLaunchSource::Noop,
        });
    };
    if !portal_root.join(PORTAL_ENTRY).is_file() {
        return Ok(PortalLaunchResult {
            url,
            pid: None,
            already_running: false,
            source: PortalLaunchSource::Noop,
        });
    }

    let pid = spawn_portal(&portal_root)?;
    if let Some(pid) = pid {
        supervisor::write_pid(PID_FILE, pid).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not write portal PID file: {error}",
                error = error
            )
        })?;
    }

    for _ in 0..40 {
        std::thread::sleep(Duration::from_millis(200));
        if portal_is_running(Duration::from_millis(500)) {
            return Ok(PortalLaunchResult {
                url,
                pid,
                already_running: false,
                source: PortalLaunchSource::Spawned,
            });
        }
    }

    Ok(PortalLaunchResult {
        url,
        pid,
        already_running: false,
        source: PortalLaunchSource::Spawned,
    })
}

pub fn stop_portal() -> Result<PortalStopResult, String> {
    let Some(pid) = supervisor::read_pid_value(PID_FILE) else {
        return Ok(PortalStopResult { stopped: false });
    };
    if !supervisor::pid_is_safe(pid) || !supervisor::pid_alive(pid) {
        supervisor::clear_pid(PID_FILE).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not clear stale portal PID file: {error}",
                error = error
            )
        })?;
        return Ok(PortalStopResult { stopped: false });
    }
    let stopped = supervisor::terminate_pid(pid, "portal")?;
    supervisor::clear_pid(PID_FILE).map_err(|error| {
        burin_tui_util::localized_format!("Could not clear portal PID file: {error}", error = error)
    })?;
    Ok(PortalStopResult { stopped })
}

pub fn session_breakdown_url(project: &str, session_id: &str) -> String {
    format!(
        "{}/sessions/{}/{}",
        portal_base_url(),
        encode_path_segment(project),
        encode_path_segment(session_id)
    )
}

pub fn sessions_url() -> String {
    format!("{}/sessions", portal_base_url())
}

fn portal_is_running(timeout: Duration) -> bool {
    supervisor::http_health_ok(&portal_base_url(), PORTAL_HEALTH_PATH, timeout)
}

fn resolve_portal_root(project_root: &str) -> Option<PathBuf> {
    if let Some(path) = non_empty_env_path("BURIN_PORTAL_ROOT") {
        return Some(path);
    }

    let project_root = Path::new(project_root);
    let candidates = [
        project_root.to_path_buf(),
        project_root.join("burin-portal"),
    ];
    if burin_tui_util::workspace_trust::allows_project_programs(project_root) {
        if let Some(root) = candidates
            .into_iter()
            .find(|path| looks_like_portal_root(path))
        {
            return Some(root);
        }
    }

    if let Some(exe) = burin_tui_util::paths::current_exe_path() {
        if let Some(root) = exe.parent().and_then(find_portal_root_above) {
            return Some(root);
        }
    }
    if let Some(dir) = option_env!("CARGO_MANIFEST_DIR") {
        if let Some(root) = find_portal_root_above(Path::new(dir)) {
            return Some(root);
        }
    }
    let cwd = std::env::current_dir().ok()?;
    find_portal_root_above(&cwd).filter(|root| {
        root.parent()
            .is_some_and(burin_tui_util::workspace_trust::allows_project_programs)
    })
}

fn non_empty_env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn find_portal_root_above(start: &Path) -> Option<PathBuf> {
    let mut dir = start;
    loop {
        let candidate = dir.join("burin-portal");
        if looks_like_portal_root(&candidate) {
            return Some(candidate);
        }
        dir = dir.parent()?;
    }
}

fn looks_like_portal_root(path: &Path) -> bool {
    path.join(PORTAL_ENTRY).is_file()
}

fn spawn_portal(portal_root: &Path) -> Result<Option<u32>, String> {
    let mut command = burin_tui_util::repo_command::repo_command(supervisor::pnpm_command());
    command
        .args(["exec", "--", "tsx", PORTAL_ENTRY])
        .current_dir(portal_root)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    supervisor::configure_detached(&mut command);
    command
        .spawn()
        .map(|child| {
            burin_tui_util::started_programs::leave_alone(child.id());
            Some(child.id())
        })
        .map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not start the Burin Workbench portal: {error}",
                error = error
            )
        })
}

fn encode_path_segment(raw: &str) -> String {
    let mut encoded = String::new();
    for byte in raw.as_bytes() {
        match *byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                encoded.push(*byte as char);
            }
            _ => {
                encoded.push_str(&format!("%{byte:02X}"));
            }
        }
    }
    encoded
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_path_segment_escapes_reserved_bytes() {
        assert_eq!(encode_path_segment("burin code"), "burin%20code");
        assert_eq!(encode_path_segment("abc/def"), "abc%2Fdef");
    }
}
