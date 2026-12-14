//! Process-wide open-file headroom established before any Burin runtime starts.

use std::io;

/// Raise the process soft descriptor limit to the largest value its inherited
/// hard limit and platform permit.
///
/// A macOS login session may report an unbounded hard limit even though the
/// kernel enforces `kern.maxfilesperproc`. In that case the kernel ceiling is
/// the real target; passing `RLIM_INFINITY` to `setrlimit` would only fail and
/// leave the inherited 256-descriptor soft limit in place.
pub(super) fn raise_soft_limit() -> io::Result<()> {
    let mut current = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // SAFETY: `current` points to a writable `rlimit` for the duration of the
    // call, and this runs before Burin starts any threads.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut current) } != 0 {
        return Err(io::Error::last_os_error());
    }

    let Some(target) = target_soft_limit(
        current.rlim_cur,
        current.rlim_max,
        unbounded_platform_ceiling(),
    ) else {
        return Ok(());
    };
    let raised = libc::rlimit {
        rlim_cur: target,
        rlim_max: current.rlim_max,
    };
    // SAFETY: `raised` is a valid `rlimit`; `target_soft_limit` never raises
    // the hard limit and caps an unbounded macOS limit at the kernel ceiling.
    if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &raised) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn target_soft_limit(
    soft: libc::rlim_t,
    hard: libc::rlim_t,
    unbounded_ceiling: Option<libc::rlim_t>,
) -> Option<libc::rlim_t> {
    let target = if hard == libc::RLIM_INFINITY {
        unbounded_ceiling?
    } else {
        hard
    };
    (target > soft).then_some(target)
}

#[cfg(target_os = "macos")]
fn unbounded_platform_ceiling() -> Option<libc::rlim_t> {
    let name = c"kern.maxfilesperproc";
    let mut value: libc::c_int = 0;
    let mut size = std::mem::size_of::<libc::c_int>();
    // SAFETY: `name` is NUL-terminated; `value` and `size` describe a writable
    // integer buffer; the final two null arguments make this a read-only query.
    let result = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            (&mut value as *mut libc::c_int).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    (result == 0 && value > 0).then_some(value as libc::rlim_t)
}

#[cfg(not(target_os = "macos"))]
fn unbounded_platform_ceiling() -> Option<libc::rlim_t> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finite_hard_limit_is_the_target() {
        assert_eq!(target_soft_limit(256, 10_240, None), Some(10_240));
    }

    #[test]
    fn unbounded_limit_uses_the_platform_ceiling() {
        assert_eq!(
            target_soft_limit(256, libc::RLIM_INFINITY, Some(184_320)),
            Some(184_320)
        );
        assert_eq!(target_soft_limit(256, libc::RLIM_INFINITY, None), None);
    }

    #[test]
    fn an_already_sufficient_limit_is_not_lowered_or_reset() {
        assert_eq!(target_soft_limit(10_240, 10_240, None), None);
        assert_eq!(
            target_soft_limit(1_048_575, libc::RLIM_INFINITY, Some(184_320)),
            None
        );
    }
}
