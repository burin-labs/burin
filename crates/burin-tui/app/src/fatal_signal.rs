//! A native crash names where it happened before the process dies.
//!
//! A Rust panic prints its message and a backtrace. A fault in native code (a
//! linked C library, FFI, a signal race) instead kills the process with a
//! signal and leaves nothing on stderr. One real case: a headless
//! turn died with SIGSEGV and an empty stdout and stderr, so nothing it left
//! behind could name the frame, and it never reproduced in 100 local runs.
//!
//! The handler writes the native frames to stderr, then hands the signal back
//! to the disposition installed before it. The process still dies by the same
//! signal, and the standard library's stack-overflow report still runs when
//! the fault was a guard-page hit.
//!
//! The first line also carries the kernel's `si_code` and `si_addr`. A positive
//! `si_code` is a fault and `si_addr` is the address it touched; zero or below
//! is a signal something sent, for which the address means nothing. That
//! split is what told #9263's corrupted-memory reading apart from a guess.
//!
//! It calls only async-signal-safe functions: `write`, `backtrace`,
//! `backtrace_symbols_fd`, `sigaction` and `raise`. Numbers are formatted into
//! stack buffers, never through the allocator. It does not symbolize, so
//! frames print as `binary(+offset)` and resolve with
//! `addr2line -f -C -e <binary> <offset>` (`atos` on macOS).

use std::os::raw::{c_int, c_void};
use std::sync::OnceLock;

/// The first bytes of the report, for a caller that reads a child's stderr.
pub const FATAL_SIGNAL_MARKER: &str = "burin: fatal signal";

const SIGNALS: [c_int; 4] = [libc::SIGSEGV, libc::SIGBUS, libc::SIGILL, libc::SIGFPE];
const MAX_FRAMES: usize = 128;

static PREVIOUS: OnceLock<[libc::sigaction; SIGNALS.len()]> = OnceLock::new();

/// Install the report for the fault signals. Call once, first thing in `main`.
pub fn install() {
    // glibc loads its unwinder on the first `backtrace` call, which is not
    // safe inside a handler. Warm it here.
    let mut warm = [std::ptr::null_mut::<c_void>(); 1];
    // SAFETY: `warm` is a writable buffer of the length passed.
    unsafe { libc::backtrace(warm.as_mut_ptr(), 1) };

    // Record every prior disposition before installing any handler, so a
    // fault during installation still finds what to hand back to.
    // SAFETY: an all-zero `sigaction` is a valid out-parameter.
    let mut previous: [libc::sigaction; SIGNALS.len()] = unsafe { std::mem::zeroed() };
    for (slot, &signum) in previous.iter_mut().zip(SIGNALS.iter()) {
        // SAFETY: a null new action only reads the current one into `slot`.
        unsafe { libc::sigaction(signum, std::ptr::null(), slot) };
    }
    if PREVIOUS.set(previous).is_err() {
        return;
    }

    // SAFETY: an all-zero `sigaction` is a valid starting value.
    let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
    let handler: extern "C" fn(c_int, *mut libc::siginfo_t, *mut c_void) = report;
    action.sa_sigaction = handler as libc::sighandler_t;
    // On the alternate stack the standard library gives each Rust thread, so
    // a stack overflow can still report.
    action.sa_flags = libc::SA_SIGINFO | libc::SA_ONSTACK;
    // SAFETY: `action.sa_mask` is a valid signal set to initialise.
    unsafe { libc::sigemptyset(&mut action.sa_mask) };
    for &signum in &SIGNALS {
        // SAFETY: `action` is fully initialised and `report` has the
        // `SA_SIGINFO` handler signature.
        unsafe { libc::sigaction(signum, &action, std::ptr::null_mut()) };
    }
}

extern "C" fn report(signum: c_int, info: *mut libc::siginfo_t, _context: *mut c_void) {
    write_stderr(FATAL_SIGNAL_MARKER.as_bytes());
    write_stderr(b" ");
    write_stderr(signal_name(signum));
    if !info.is_null() {
        // SAFETY: a non-null `info` is the kernel's siginfo for this delivery.
        let (code, addr) = unsafe { ((*info).si_code, (*info).si_addr() as usize) };
        let mut digits = [0u8; 20];
        write_stderr(b"; si_code=");
        write_stderr(format_decimal(code, &mut digits));
        write_stderr(b" si_addr=0x");
        write_stderr(format_hex(addr, &mut digits));
    }
    write_stderr(
        b"; native frames follow (resolve with addr2line -f -C -e <binary> <offset>, or atos on macOS):\n",
    );
    let mut frames = [std::ptr::null_mut::<c_void>(); MAX_FRAMES];
    // SAFETY: `frames` is a writable buffer of the length passed, and the
    // unwinder was loaded by `install`.
    let count = unsafe { libc::backtrace(frames.as_mut_ptr(), MAX_FRAMES as c_int) };
    // SAFETY: the first `count` entries of `frames` were written above.
    unsafe { libc::backtrace_symbols_fd(frames.as_ptr(), count, libc::STDERR_FILENO) };

    let index = SIGNALS.iter().position(|&candidate| candidate == signum);
    match (PREVIOUS.get(), index) {
        // SAFETY: restoring a disposition this process read at install time.
        (Some(previous), Some(index)) => unsafe {
            libc::sigaction(signum, &previous[index], std::ptr::null_mut());
        },
        // SAFETY: `SIG_DFL` is always a valid disposition.
        _ => unsafe {
            libc::signal(signum, libc::SIG_DFL);
        },
    }
    // A fault re-executes the faulting instruction on return and meets the
    // restored disposition. A signal something sent (si_code <= 0) does not
    // recur, so send it again; it stays pending until this handler returns.
    // SAFETY: `info` is the kernel's siginfo for this delivery, or null.
    let sent = info.is_null() || unsafe { (*info).si_code } <= 0;
    if sent {
        // SAFETY: raising a signal is async-signal-safe.
        unsafe { libc::raise(signum) };
    }
}

fn write_stderr(bytes: &[u8]) {
    // SAFETY: `bytes` is valid for its length; a short or failed write loses
    // report text and nothing else.
    unsafe { libc::write(libc::STDERR_FILENO, bytes.as_ptr().cast(), bytes.len()) };
}

/// Format `value` in base 10 into the tail of `buf` without allocating.
fn format_decimal(value: c_int, buf: &mut [u8; 20]) -> &[u8] {
    let mut magnitude = i64::from(value).unsigned_abs();
    let mut start = buf.len();
    loop {
        start -= 1;
        buf[start] = b'0' + (magnitude % 10) as u8;
        magnitude /= 10;
        if magnitude == 0 {
            break;
        }
    }
    if value < 0 {
        start -= 1;
        buf[start] = b'-';
    }
    &buf[start..]
}

/// Format `value` in lowercase base 16 into the tail of `buf` without
/// allocating.
fn format_hex(mut value: usize, buf: &mut [u8; 20]) -> &[u8] {
    let mut start = buf.len();
    loop {
        start -= 1;
        buf[start] = b"0123456789abcdef"[value & 0xf];
        value >>= 4;
        if value == 0 {
            break;
        }
    }
    &buf[start..]
}

fn signal_name(signum: c_int) -> &'static [u8] {
    match signum {
        libc::SIGSEGV => b"SIGSEGV",
        libc::SIGBUS => b"SIGBUS",
        libc::SIGILL => b"SIGILL",
        libc::SIGFPE => b"SIGFPE",
        _ => b"(unknown)",
    }
}

/// Fault on purpose when `BURIN_DEBUG_FATAL_SIGNAL=segv`, so a test can prove
/// the report reaches stderr from the shipped entry point. Debug builds only.
#[cfg(debug_assertions)]
pub fn fault_if_requested() {
    if std::env::var_os("BURIN_DEBUG_FATAL_SIGNAL").as_deref() != Some("segv".as_ref()) {
        return;
    }
    // A page with no access rights: reading it is a genuine SIGSEGV from the
    // kernel, not a signal something sent.
    // SAFETY: an anonymous PROT_NONE mapping owns no memory the program uses.
    let page = unsafe {
        libc::mmap(
            std::ptr::null_mut(),
            4096,
            libc::PROT_NONE,
            libc::MAP_PRIVATE | libc::MAP_ANON,
            -1,
            0,
        )
    };
    assert_ne!(page, libc::MAP_FAILED, "map a PROT_NONE page");
    // The test compares this with the report's `si_addr`.
    eprintln!("burin: debug fault address {:#x}", page as usize);
    // SAFETY: deliberately faults; the read never completes.
    unsafe { std::ptr::read_volatile(page.cast::<u8>()) };
}

#[cfg(test)]
mod tests {
    use super::{format_decimal, format_hex};

    #[test]
    fn formats_signal_codes_and_addresses_without_allocating() {
        let mut buf = [0u8; 20];
        assert_eq!(format_decimal(0, &mut buf), b"0");
        assert_eq!(format_decimal(2, &mut buf), b"2");
        assert_eq!(format_decimal(-6, &mut buf), b"-6");
        assert_eq!(format_decimal(i32::MIN, &mut buf), b"-2147483648");
        assert_eq!(format_hex(0, &mut buf), b"0");
        assert_eq!(format_hex(0x7f3a_0000_1000, &mut buf), b"7f3a00001000");
        assert_eq!(format_hex(usize::MAX, &mut buf), b"ffffffffffffffff");
    }
}
