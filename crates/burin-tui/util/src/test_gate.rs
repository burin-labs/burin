//! Ordering proof for bounded-wait claims, shared across the workspace.
//!
//! A test that writes `assert!(started.elapsed() < BOUND)` cannot separate "the
//! caller honored its short bound" from "this machine was not busy". A real
//! regression and ordinary scheduling noise produce the same red, and the same
//! green, so the instrument teaches readers to re-run rather than read it.
//!
//! Every such assertion in this workspace was reaching for the same underlying
//! claim: the caller came back while the work it was waiting on was still
//! unfinished. [`BlockedWork`] answers that question directly. Its verdict is an
//! ordering fact, not a duration, so it does not move when the machine is
//! loaded.
//!
//! ```ignore
//! let work = BlockedWork::new();
//! let worker = work.clone();
//! std::thread::spawn(move || worker.enter_and_block());
//! work.await_entry();
//!
//! let error = call_with_a_short_bound().unwrap_err();
//!
//! work.assert_unfinished("the short bound must not wait for the operation");
//! work.release();
//! ```

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

/// How long [`BlockedWork::await_entry`] waits before declaring the worker
/// thread hung.
///
/// This is not a verdict on speed: entry happens in microseconds on any
/// machine, and the only outcome this bound distinguishes is "the worker never
/// arrived at all" from "the worker arrived". Nothing a busy machine does
/// approaches it.
const ENTRY_HANG_CEILING: Duration = Duration::from_secs(60);

/// A unit of work that parks inside a caller's wait and reports whether it ever
/// finished.
#[derive(Debug, Default)]
pub struct BlockedWork {
    entered: Mutex<bool>,
    entry_signal: Condvar,
    released: Mutex<bool>,
    release_signal: Condvar,
    finished: AtomicBool,
}

impl BlockedWork {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Run on the worker: announce arrival, park until [`Self::release`], then
    /// record completion. Anything a caller observes before the release must
    /// have been decided without this work finishing.
    pub fn enter_and_block(&self) {
        {
            let mut entered = self.lock_entered();
            *entered = true;
        }
        self.entry_signal.notify_all();

        let mut released = self
            .released
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        while !*released {
            released = self
                .release_signal
                .wait(released)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
        }
        drop(released);

        self.finished.store(true, Ordering::SeqCst);
    }

    /// Block until the worker is parked, so the caller under test is measured
    /// against genuine contention rather than a race it happened to win.
    ///
    /// # Panics
    ///
    /// If the worker never arrives, which means the test never reached the
    /// contended path it claims to exercise.
    pub fn await_entry(&self) {
        let entered = self.lock_entered();
        let (entered, timeout) = self
            .entry_signal
            .wait_timeout_while(entered, ENTRY_HANG_CEILING, |entered| !*entered)
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        assert!(
            !timeout.timed_out() && *entered,
            "the blocked work never started, so the test never reached the contended path"
        );
    }

    /// Whether the work ran to completion.
    pub fn is_finished(&self) -> bool {
        self.finished.load(Ordering::SeqCst)
    }

    /// The ordering assertion: the caller returned without the blocked work
    /// completing.
    ///
    /// # Panics
    ///
    /// If the work finished, which means the caller waited it out instead of
    /// honoring its own bound.
    pub fn assert_unfinished(&self, claim: &str) {
        assert!(
            !self.is_finished(),
            "{claim}: the caller waited for the blocked work to finish instead of returning on its own bound"
        );
    }

    /// Let the worker complete, so the test's threads and temporary
    /// directories tear down instead of leaking.
    pub fn release(&self) {
        {
            let mut released = self
                .released
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *released = true;
        }
        self.release_signal.notify_all();
    }

    fn lock_entered(&self) -> std::sync::MutexGuard<'_, bool> {
        self.entered
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn work_parked_in_a_wait_reports_unfinished() {
        let work = BlockedWork::new();
        let worker = Arc::clone(&work);
        let handle = std::thread::spawn(move || worker.enter_and_block());

        work.await_entry();
        assert!(!work.is_finished());
        work.assert_unfinished("parked work must read as unfinished");

        work.release();
        handle.join().unwrap();
        assert!(work.is_finished());
    }

    #[test]
    #[should_panic(expected = "waited for the blocked work to finish")]
    fn completed_work_fails_the_ordering_assertion() {
        let work = BlockedWork::new();
        let worker = Arc::clone(&work);
        let handle = std::thread::spawn(move || worker.enter_and_block());
        work.await_entry();
        work.release();
        handle.join().unwrap();

        work.assert_unfinished("a caller that waited it out must be caught");
    }

    #[test]
    fn release_before_entry_does_not_deadlock() {
        let work = BlockedWork::new();
        work.release();
        work.enter_and_block();
        assert!(work.is_finished());
    }
}
