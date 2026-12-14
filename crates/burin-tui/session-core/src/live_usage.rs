use std::collections::HashSet;

use super::{TurnAccumulator, UsageCheckpoint, UsageTotals};

#[derive(Clone, Debug, PartialEq)]
pub struct LiveUsageSnapshot {
    pub checkpoint: UsageCheckpoint,
    /// Absent when a counter or the contributing lineage was not reported.
    pub usage_unknown_calls: Option<u64>,
}

#[derive(Clone, Copy)]
enum Scope {
    Direct,
    WithChildren,
}

impl TurnAccumulator {
    /// Physical requests witnessed by the provider ledger or a live dispatch.
    /// Empty telemetry cannot establish a measured zero.
    pub fn observed_provider_requests(&self) -> Option<u64> {
        observed_provider_requests(
            self.live_usage_snapshot().as_ref(),
            self.first_provider_dispatch.is_some(),
        )
    }

    /// Latest physical spend across the parent and its delegated sessions.
    pub fn live_spend_checkpoint(&self) -> Option<UsageCheckpoint> {
        self.live_usage_snapshot().map(|usage| usage.checkpoint)
    }

    pub fn live_usage_snapshot(&self) -> Option<LiveUsageSnapshot> {
        self.project_live_usage(Scope::WithChildren)
    }

    /// Direct usage across all parent runs, excluding delegated sessions.
    pub fn live_direct_usage_snapshot(&self) -> Option<LiveUsageSnapshot> {
        self.project_live_usage(Scope::Direct)
    }

    fn project_live_usage(&self, scope: Scope) -> Option<LiveUsageSnapshot> {
        let selected: Vec<_> = self
            .live_usage_runs
            .iter()
            .filter(|(_, usage)| {
                matches!(scope, Scope::WithChildren) || usage.parent_session_id.is_empty()
            })
            .collect();
        if selected.is_empty() {
            return None;
        }
        let (mut totals, provider_calls) = selected.iter().fold(
            (UsageTotals::default(), 0u64),
            |(totals, calls), (_, usage)| {
                (
                    totals.plus(usage.totals),
                    calls.saturating_add(usage.provider_calls),
                )
            },
        );
        let observed_sessions: HashSet<_> = selected
            .iter()
            .map(|((session_id, _), usage)| (session_id.as_str(), usage.generation))
            .collect();
        let lineage_unknown = self.unattributed_provider_usage
            || selected.iter().any(|(_, usage)| {
                !usage.lineage_known
                    || (matches!(scope, Scope::WithChildren)
                        && !usage.parent_session_id.is_empty()
                        && !observed_sessions
                            .contains(&(usage.parent_session_id.as_str(), usage.generation)))
            });
        totals.cost_is_floor |= lineage_unknown;
        let usage_unknown_calls = selected.iter().try_fold(0u64, |total, (_, usage)| {
            usage
                .usage_unknown_calls
                .map(|calls| total.saturating_add(calls))
        });
        Some(LiveUsageSnapshot {
            checkpoint: UsageCheckpoint {
                totals,
                provider_calls,
                ..Default::default()
            },
            usage_unknown_calls: usage_unknown_calls.filter(|_| !lineage_unknown),
        })
    }
}

pub fn observed_provider_requests(
    usage: Option<&LiveUsageSnapshot>,
    dispatch_observed: bool,
) -> Option<u64> {
    let settled = usage
        .filter(|usage| usage.checkpoint.provider_calls > 0 || usage.usage_unknown_calls.is_some())
        .map(|usage| usage.checkpoint.provider_calls);
    if dispatch_observed {
        Some(settled.unwrap_or(0).max(1))
    } else {
        settled
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_partial_zero_is_unknown_but_a_positive_lower_bound_proves_contact() {
        let mut usage = LiveUsageSnapshot {
            checkpoint: UsageCheckpoint::default(),
            usage_unknown_calls: None,
        };
        assert_eq!(observed_provider_requests(Some(&usage), false), None);
        assert_eq!(observed_provider_requests(Some(&usage), true), Some(1));
        usage.usage_unknown_calls = Some(0);
        assert_eq!(observed_provider_requests(Some(&usage), false), Some(0));
        usage.usage_unknown_calls = None;
        usage.checkpoint.provider_calls = 1;
        assert_eq!(observed_provider_requests(Some(&usage), false), Some(1));
    }
}
