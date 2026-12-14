//! Process supervision for the Workbench portal (`portal.rs`): spawn a
//! detached `pnpm` child, track it through a PID file under `~/.burin/`, probe
//! its health endpoint over raw TCP, and stop it cross-platform. The PID
//! filename, the health path, and the noun used in "could not stop …" errors
//! are parameters here.

use std::fs;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use crate::http_endpoint::parse_http_endpoint;
use burin_tui_util::paths;

/// Probe `<base_url><health_path>` with a single raw-TCP HTTP/1.1 GET, treating
/// any `2xx` status line as healthy. Used to tell whether a supervised service
/// is already serving before we try to (re)spawn it.
pub(crate) fn http_health_ok(base_url: &str, health_path: &str, timeout: Duration) -> bool {
    let Some(endpoint) = parse_http_endpoint(base_url) else {
        return false;
    };
    let Ok(addrs) = (endpoint.host.as_str(), endpoint.port).to_socket_addrs() else {
        return false;
    };
    let request = format!(
        "GET {health_path} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n",
        endpoint.host_header
    );
    for addr in addrs {
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, timeout) else {
            continue;
        };
        let _ = stream.set_read_timeout(Some(timeout));
        let _ = stream.set_write_timeout(Some(timeout));
        if stream.write_all(request.as_bytes()).is_err() {
            continue;
        }
        let mut response = String::new();
        if stream.read_to_string(&mut response).is_ok()
            && (response.starts_with("HTTP/1.1 2") || response.starts_with("HTTP/1.0 2"))
        {
            return true;
        }
    }
    false
}

/// Resolve `~/.burin/<file_name>`; `None` when the Burin home cannot be found.
fn pid_path(file_name: &str) -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join(file_name))
}

/// Read the PID file, returning the value only when it is safe-shaped. Callers
/// still confirm liveness with [`pid_alive`] before acting on it.
pub(crate) fn read_pid(file_name: &str) -> Option<u32> {
    let pid = read_pid_value(file_name)?;
    pid_is_safe(pid).then_some(pid)
}

pub(crate) fn read_pid_value(file_name: &str) -> Option<u32> {
    let raw = fs::read_to_string(pid_path(file_name)?).ok()?;
    raw.trim().parse::<u32>().ok()
}

pub(crate) fn pid_is_safe(pid: u32) -> bool {
    // The Unix `kill` CLI ultimately parses into a signed pid_t. Values outside
    // that range can wrap into process-group/all-process selectors on some
    // platforms, so a corrupt PID file must be treated as stale, never killed.
    pid > 0 && pid <= i32::MAX as u32
}

pub(crate) fn write_pid(file_name: &str, pid: u32) -> std::io::Result<()> {
    let Some(path) = pid_path(file_name) else {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "could not resolve Burin home",
        ));
    };
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    write_pid_file(&path, &format!("{pid}\n"))
}

pub(crate) fn clear_pid(file_name: &str) -> std::io::Result<()> {
    let Some(path) = pid_path(file_name) else {
        return Ok(());
    };
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

#[cfg(unix)]
fn write_pid_file(path: &Path, text: &str) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;

    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o644)
        .open(path)?;
    file.write_all(text.as_bytes())
}

#[cfg(not(unix))]
fn write_pid_file(path: &Path, text: &str) -> std::io::Result<()> {
    fs::write(path, text)
}

// Burin's portal (burin-portal/) is a pnpm package (its scripts shell out to
// `pnpm`), and the repo pins
// `packageManager: pnpm`. Launch them with pnpm so the package manager is
// consistent end-to-end rather than relying on npm + pnpm both being present.
#[cfg(windows)]
pub(crate) fn pnpm_command() -> &'static str {
    "pnpm.cmd"
}

#[cfg(not(windows))]
pub(crate) fn pnpm_command() -> &'static str {
    "pnpm"
}

#[cfg(unix)]
pub(crate) fn configure_detached(command: &mut Command) {
    use std::os::unix::process::CommandExt;
    command.process_group(0);
}

#[cfg(windows)]
pub(crate) fn configure_detached(command: &mut Command) {
    use std::os::windows::process::CommandExt;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    command.creation_flags(CREATE_NEW_PROCESS_GROUP);
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn configure_detached(_command: &mut Command) {}

#[cfg(unix)]
pub(crate) fn pid_alive(pid: u32) -> bool {
    Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

#[cfg(windows)]
pub(crate) fn pid_alive(pid: u32) -> bool {
    Command::new("tasklist")
        .args(["/FI", &format!("PID eq {pid}")])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .is_ok_and(|output| String::from_utf8_lossy(&output.stdout).contains(&pid.to_string()))
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn pid_alive(_pid: u32) -> bool {
    false
}

/// Stop `pid`. `service` names the supervised process ("backend"/"portal") and
/// is interpolated into the error returned when the kill command cannot run.
#[cfg(unix)]
pub(crate) fn terminate_pid(pid: u32, service: &str) -> Result<bool, String> {
    Command::new("kill")
        .arg(pid.to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not stop {service} process {pid}: {error}",
                error = error,
                pid = pid,
                service = service
            )
        })
}

#[cfg(windows)]
pub(crate) fn terminate_pid(pid: u32, service: &str) -> Result<bool, String> {
    Command::new("taskkill")
        .args(["/PID", &pid.to_string(), "/T"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not stop {service} process {pid}: {error}",
                error = error,
                pid = pid,
                service = service
            )
        })
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn terminate_pid(_pid: u32, _service: &str) -> Result<bool, String> {
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pid_safety_rejects_zero_and_overflow() {
        assert!(!pid_is_safe(0));
        assert!(pid_is_safe(1234));
        assert!(!pid_is_safe(u32::MAX));
    }
}
