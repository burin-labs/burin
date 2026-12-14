//! The account home for launches without `HOME` or `USERPROFILE`: the passwd
//! entry on Unix, `HOMEDRIVE` plus `HOMEPATH` on Windows.

use std::path::PathBuf;

#[cfg(unix)]
pub(super) fn account_home_dir() -> Option<PathBuf> {
    use std::ffi::{CStr, OsStr};
    use std::os::unix::ffi::OsStrExt;

    let mut buffer = vec![0 as libc::c_char; 4096];
    // SAFETY: zeroed passwd is a valid out-parameter for getpwuid_r.
    let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
    let mut result: *mut libc::passwd = std::ptr::null_mut();
    loop {
        // SAFETY: every pointer is valid for the call and `buffer` outlives it.
        let status = unsafe {
            libc::getpwuid_r(
                libc::getuid(),
                &mut entry,
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut result,
            )
        };
        if status == libc::ERANGE && buffer.len() < 1 << 20 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if status != 0 || result.is_null() || entry.pw_dir.is_null() {
            return None;
        }
        break;
    }
    // SAFETY: getpwuid_r succeeded, so pw_dir points to a NUL-terminated
    // string inside `buffer`, which is still alive.
    let dir = unsafe { CStr::from_ptr(entry.pw_dir) }.to_bytes();
    (!dir.is_empty()).then(|| PathBuf::from(OsStr::from_bytes(dir)))
}

#[cfg(windows)]
pub(super) fn account_home_dir() -> Option<PathBuf> {
    let drive = std::env::var_os("HOMEDRIVE").filter(|value| !value.is_empty())?;
    let path = std::env::var_os("HOMEPATH").filter(|value| !value.is_empty())?;
    let mut home = drive;
    home.push(path);
    Some(PathBuf::from(home))
}

#[cfg(not(any(unix, windows)))]
pub(super) fn account_home_dir() -> Option<PathBuf> {
    None
}
