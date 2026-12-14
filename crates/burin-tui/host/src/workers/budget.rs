//! One ceiling shared by every worker the pool started: making room for a
//! start by lowering running workers' live caps, and handing a finished
//! worker's refund back to the workers that made room.
//!
//! The bound holds by ordering. A running worker's cap is lowered over its
//! control socket, and only once the worker acknowledges the new ceiling does
//! the pool count the difference as free; a raise is counted before it is
//! sent, so a raise that is lost or late leaves the pool believing a worker
//! holds more than it does, never less. The caps the pool counts therefore
//! never sum past what the ceiling allows, whichever controls arrive.

use std::sync::{Arc, PoisonError};
use std::time::{Duration, Instant};

use burin_tui_protocol::method;
use serde_json::{json, Value};

use super::{
    PoolInner, Worker, WorkerPool, CONTROL_TIMEOUT, DEFAULT_WORKER_SHARES,
    MIN_WORKER_RESERVATION_USD, POOL_BUDGET_EXHAUSTED,
};
use crate::control_client;

/// How long making room waits for a just-started worker to open its session.
/// A coordinator starts its workers back to back, so a start that needs room
/// usually finds the others still starting; refusing it then is what kept
/// every pass-6 start past the third waiting.
const SESSION_WAIT: Duration = Duration::from_secs(60);

/// What a running worker has spent so far, from its live status, once it has
/// a session to lower. Waits up to `SESSION_WAIT` for a worker that is still
/// starting. `None` when it finishes, never answers, or never opens a session
/// in that time: such a worker is left as it is.
fn live_spend(worker: &Worker) -> Option<f64> {
    let deadline = Instant::now() + SESSION_WAIT;
    loop {
        if let Ok(status) = control_client::call(
            &worker.socket,
            CONTROL_TIMEOUT,
            method::SESSION_LIST,
            json!({}),
        ) {
            if status.get("sessionId").and_then(Value::as_str).is_some() {
                return Some(
                    status
                        .pointer("/spend/knownCostUsd")
                        .and_then(Value::as_f64)
                        .unwrap_or(0.0),
                );
            }
        }
        let finished = worker
            .finished
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_some();
        if finished || Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn arm(worker: &Worker, usd: f64) -> Result<(), String> {
    control_client::call(
        &worker.socket,
        CONTROL_TIMEOUT,
        method::SESSION_SET_BUDGET,
        json!({ "llm_cost_usd": usd }),
    )
    .map(|_| ())
}

fn running(pool: &PoolInner) -> Vec<Arc<Worker>> {
    let state = pool.state.lock().unwrap_or_else(PoisonError::into_inner);
    state
        .workers
        .values()
        .filter(|worker| {
            worker
                .finished
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .is_none()
        })
        .cloned()
        .collect()
}

/// Free budget for one more worker by re-dividing the running workers'
/// unspent budget equally with it. Returns what was freed, or `None` when an
/// equal split would leave the newcomer less than a quarter `share`, in which
/// case nothing is lowered.
pub(super) fn make_room(pool: &PoolInner, share: f64) -> Option<f64> {
    let measured: Vec<(Arc<Worker>, f64, f64)> = running(pool)
        .into_iter()
        .filter_map(|worker| {
            let spent = live_spend(&worker)?;
            let cap = worker.cap_usd();
            Some((worker, cap, spent))
        })
        .collect();
    if measured.is_empty() {
        return None;
    }
    let headroom: f64 = measured
        .iter()
        .map(|(_, cap, spent)| (cap - spent).max(0.0))
        .sum();
    #[allow(clippy::cast_precision_loss)]
    let target = headroom / (measured.len() + 1) as f64;
    if target < share / 4.0 - 1e-9 {
        return None;
    }
    let mut freed = 0.0;
    for (worker, cap, spent) in measured {
        let lowered = spent + target;
        if lowered >= cap - 1e-9 || arm(&worker, lowered).is_err() {
            continue;
        }
        let mut held = worker
            .cap_usd
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let released = *held - lowered;
        *held = lowered;
        drop(held);
        pool.state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .reserved_usd -= released;
        freed += released;
    }
    (freed > 0.0).then_some(freed)
}

/// Hand `refund` back to running workers that made room, each up to the cap
/// it started with, equally. What no such worker takes stays free.
pub(super) fn give_back(pool: &PoolInner, refund: f64) {
    let owed: Vec<Arc<Worker>> = running(pool)
        .into_iter()
        .filter(|worker| worker.cap_usd() < worker.wanted_usd - 1e-9)
        .collect();
    if owed.is_empty() || refund <= 0.0 {
        return;
    }
    #[allow(clippy::cast_precision_loss)]
    let each = refund / owed.len() as f64;
    for worker in owed {
        // Counted before it is sent: a lost raise leaves the count high.
        let raised = {
            let mut held = worker
                .cap_usd
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let raised = (*held + each).min(worker.wanted_usd);
            let added = raised - *held;
            *held = raised;
            pool.state
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .reserved_usd += added;
            raised
        };
        let _ = arm(&worker, raised);
    }
}

impl WorkerPool {
    /// Admit a start against the pool: name it, and reserve its clamped cap.
    /// What remains is the ceiling less the owning run's own spend and every
    /// worker's reservation.
    /// The share of the ceiling an uncapped worker starts on; zero with no ceiling.
    pub(super) fn share(&self) -> f64 {
        self.inner
            .config
            .pool_ceiling_usd
            .map_or(0.0, |ceiling| ceiling / (DEFAULT_WORKER_SHARES + 1.0))
    }

    /// `room` is the budget [`budget::make_room`] freed for this start: with
    /// it, the start takes what is left down to a quarter share instead of
    /// waiting for a full one.
    pub(super) fn reserve(
        &self,
        args: &Value,
        parent_spent_usd: f64,
        room: Option<f64>,
    ) -> Result<(String, f64, f64, bool), String> {
        let mut state = self.inner.state.lock().expect("worker pool poisoned");
        if state.stopped {
            return Err("the worker pool was stopped; it starts no new workers".into());
        }
        let Some(ceiling) = self.inner.config.pool_ceiling_usd else {
            return Err(
                "the worker pool has no spend ceiling; give this run one (--max-spend-usd) \
                 before starting workers"
                    .into(),
            );
        };
        // The coordinator keeps one share of headroom above what it has spent
        // that no reservation may take: ending its session would stop every
        // worker it started, so a start that starved it lost their work too.
        let share = ceiling / (DEFAULT_WORKER_SHARES + 1.0);
        let remaining = ceiling - parent_spent_usd.max(0.0) - share - state.reserved_usd;
        let requested = args.get("spend_cap_usd").and_then(Value::as_f64);
        if requested.is_some_and(|cap| !cap.is_finite() || cap <= 0.0) {
            return Err("spend_cap_usd must be a positive number".into());
        }
        // Workers running or still launching: each will return budget.
        let running = state.starting
            + state
                .workers
                .values()
                .filter(|worker| {
                    worker
                        .finished
                        .lock()
                        .expect("worker result poisoned")
                        .is_none()
                })
                .count();
        // A cap the coordinator named is clamped to what remains. An uncapped
        // start gets a full share while any worker could still free one: a
        // default worker on a scrap of the ceiling runs out mid-unit, as the
        // fifth of five did on $0.60. With none running nothing will come
        // back, so it takes what is left rather than wait forever.
        let wanted = requested.unwrap_or(share);
        let cap = match room {
            Some(room) => wanted.min(room).min(remaining),
            None => wanted.min(remaining),
        };
        let underfunded = cap < MIN_WORKER_RESERVATION_USD
            || (room.is_some() && cap < share / 4.0 - 1e-9)
            || (room.is_none() && requested.is_none() && running > 0 && cap < share - 1e-9);
        if underfunded {
            return Err(format!(
                "{POOL_BUDGET_EXHAUSTED}: {running} running, ${reserved:.2} reserved of the \
                 ${ceiling:.2} ceiling; the ceiling is fully reserved for a worker of ${need:.2}. \
                 A running worker returns its unspent budget when it finishes, and you are \
                 woken when it does: start this one again then.",
                need = if requested.is_some() {
                    MIN_WORKER_RESERVATION_USD
                } else {
                    share.max(MIN_WORKER_RESERVATION_USD)
                },
                reserved = state.reserved_usd,
            ));
        }
        state.seq += 1;
        let seq = state.seq;
        let id = match args.get("id").and_then(Value::as_str) {
            Some(id) => {
                let valid = !id.is_empty()
                    && id.len() <= 48
                    && id
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
                    && !id.starts_with('.');
                if !valid {
                    return Err(format!(
                        "worker id {id:?} must be 1-48 letters, digits, '-', '_' or '.'"
                    ));
                }
                id.to_string()
            }
            None => format!("w{seq}-{}", self.inner.token),
        };
        if state.workers.contains_key(&id) {
            return Err(format!("worker {id} already exists in this pool"));
        }
        state.reserved_usd += cap;
        state.starting += 1;
        Ok((id, cap, wanted, requested.is_some_and(|asked| asked > cap)))
    }
}
