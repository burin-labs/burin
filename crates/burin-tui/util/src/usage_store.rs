//! Durable per-project usage records for the Rust TUI.
//!
//! Interactive `/usage` reads `<project>/.burin/usage.ndjson`. Each line is one
//! JSON usage delta observed at an `iteration_end` event. The file is
//! append-only so writes stay cheap and robust across crashes.

use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const USAGE_SCHEMA_VERSION: u8 = 3;
const DAY_MS: i64 = 24 * 60 * 60 * 1000;

/// Relative path for the per-project durable usage store.
pub const PROJECT_USAGE_STORE_RELATIVE_PATH: &str = ".burin/usage.ndjson";

/// Normalized usage totals: turn-cumulative tokens/cache and
/// session-cumulative cost.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct UsageTotals {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
    /// Harn reported no run total because a call had no price, so `cost_usd`
    /// is only the priced floor.
    pub cost_is_floor: bool,
}

/// One normalized `iteration_end` observation, including the caller's elapsed
/// turn time. Harn's per-call token/cache fields are summed by the shared turn
/// reducer while its session-cumulative cost is retained as a high-water mark.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct UsageCheckpoint {
    pub totals: UsageTotals,
    pub provider: Option<String>,
    pub model: Option<String>,
    pub serving_base_url: Option<String>,
    pub inference_boundary_rule: Option<String>,
    pub cache_supported: Option<bool>,
    pub llm_calls: u64,
    /// Harn's ledger count of physical provider calls so far. It runs ahead of
    /// `llm_calls` by the calls made before the loop opened.
    pub provider_calls: u64,
    pub llm_call_attempts: u64,
    pub tool_calls: u64,
    pub elapsed_ms: u64,
}

/// A USD figure as every surface prints it: four places under a cent, two above.
pub fn format_usd(value: f64) -> String {
    if value != 0.0 && value.abs() < 0.01 {
        format!("${value:.4}")
    } else {
        format!("${value:.2}")
    }
}

/// The run's spend in words, to four places so a live meter moves between
/// calls. An unpriced call makes the priced sum a floor, and a run with no
/// priced call at all has no figure: it reads as unpriced, never as `$0`.
pub fn spend_figure(cost_usd: f64, is_floor: bool) -> String {
    match (is_floor, cost_usd > 0.0) {
        (true, false) => {
            crate::localization::translate("unpriced (no call reported a price)").to_string()
        }
        (true, true) => localized_format!(
            "at least ${cost_usd:.4} (some calls unpriced)",
            cost_usd = cost_usd
        ),
        (false, _) => format!("${cost_usd:.4}"),
    }
}

impl UsageTotals {
    /// The sum of two runs' totals; a floor on either side keeps the sum a floor.
    pub fn plus(self, other: Self) -> Self {
        Self {
            input_tokens: self.input_tokens.saturating_add(other.input_tokens),
            output_tokens: self.output_tokens.saturating_add(other.output_tokens),
            cache_read_tokens: self
                .cache_read_tokens
                .saturating_add(other.cache_read_tokens),
            cache_write_tokens: self
                .cache_write_tokens
                .saturating_add(other.cache_write_tokens),
            cost_usd: self.cost_usd + other.cost_usd,
            cost_is_floor: self.cost_is_floor || other.cost_is_floor,
        }
    }

    /// Return the positive delta from `previous` to `self`.
    pub fn delta_since(self, previous: Self) -> UsageDelta {
        UsageDelta {
            input_tokens: self.input_tokens.saturating_sub(previous.input_tokens),
            output_tokens: self.output_tokens.saturating_sub(previous.output_tokens),
            cache_read_tokens: self
                .cache_read_tokens
                .saturating_sub(previous.cache_read_tokens),
            cache_write_tokens: self
                .cache_write_tokens
                .saturating_sub(previous.cache_write_tokens),
            cost_usd: positive_delta(self.cost_usd, previous.cost_usd),
        }
    }
}

/// One appendable per-turn usage delta.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct UsageDelta {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub cost_usd: f64,
}

impl UsageDelta {
    pub fn is_empty(self) -> bool {
        self.input_tokens == 0
            && self.output_tokens == 0
            && self.cache_read_tokens == 0
            && self.cache_write_tokens == 0
            && self.cost_usd <= 0.0
    }
}

/// One line in `<project>/.burin/usage.ndjson`.
#[derive(Clone, Debug, Deserialize, PartialEq, Serialize)]
pub struct UsageRecord {
    pub schema_version: u8,
    pub recorded_at_ms: i64,
    pub session_id: String,
    pub provider: String,
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub serving_base_url: Option<String>,
    /// The privacy rule that admitted the call, such as `inference_boundary.any_hosted`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inference_boundary_rule: Option<String>,
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub cache_read_tokens: Option<u64>,
    pub cache_write_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_supported: Option<bool>,
    pub cost_usd: Option<f64>,
    pub known_cost_usd: f64,
    pub provider_call_count: Option<u64>,
    pub unpriced_calls: Option<u64>,
    pub usage_unknown_calls: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub surface: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion_kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub record_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_hash: Option<String>,
}

impl UsageRecord {
    pub fn new(
        recorded_at_ms: i64,
        session_id: impl Into<String>,
        provider: impl Into<String>,
        model: impl Into<String>,
        delta: UsageDelta,
    ) -> Option<Self> {
        if delta.is_empty() {
            return None;
        }
        Some(Self {
            schema_version: USAGE_SCHEMA_VERSION,
            recorded_at_ms,
            session_id: session_id.into(),
            provider: provider.into(),
            model: model.into(),
            serving_base_url: None,
            inference_boundary_rule: None,
            input_tokens: Some(delta.input_tokens),
            output_tokens: Some(delta.output_tokens),
            cache_read_tokens: Some(delta.cache_read_tokens),
            cache_write_tokens: Some(delta.cache_write_tokens),
            cache_supported: None,
            cost_usd: None,
            known_cost_usd: delta.cost_usd,
            provider_call_count: None,
            unpriced_calls: None,
            usage_unknown_calls: None,
            surface: None,
            event: None,
            completion_kind: None,
            record_id: None,
            context_hash: None,
        })
    }

    /// Attach Harn's sanitized base URL for the provider route that produced
    /// this usage delta. Blank legacy event values remain absent.
    pub fn with_serving_base_url(mut self, serving_base_url: Option<&str>) -> Self {
        self.serving_base_url = serving_base_url
            .filter(|value| !value.trim().is_empty())
            .map(str::to_string);
        self
    }

    pub fn with_inference_boundary_rule(mut self, rule: Option<&str>) -> Self {
        self.inference_boundary_rule = rule
            .filter(|value| !value.trim().is_empty())
            .map(str::to_string);
        self
    }

    pub fn with_cache_supported(mut self, cache_supported: Option<bool>) -> Self {
        self.cache_supported = cache_supported;
        self
    }
}

/// Time windows supported by `/usage`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum UsageWindow {
    Today,
    Last7d,
    Last30d,
    All,
}

impl UsageWindow {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "today" => Some(Self::Today),
            "7d" => Some(Self::Last7d),
            "30d" => Some(Self::Last30d),
            "all" => Some(Self::All),
            _ => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Today => "today",
            Self::Last7d => "7d",
            Self::Last30d => "30d",
            Self::All => "all time",
        }
    }

    pub fn cutoff_ms(self, now_ms: i64) -> Option<i64> {
        match self {
            Self::Today => Some(now_ms - now_ms.rem_euclid(DAY_MS)),
            Self::Last7d => Some(now_ms.saturating_sub(7 * DAY_MS)),
            Self::Last30d => Some(now_ms.saturating_sub(30 * DAY_MS)),
            Self::All => None,
        }
    }
}

/// Aggregate row for one provider/model pair.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct UsageRollupRow {
    pub surface: Option<String>,
    pub provider: String,
    pub model: String,
    pub records: u64,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub known_cost_usd: f64,
    /// Sum of reported complete costs. Use `complete_cost_usd` to check coverage.
    pub reported_cost_usd: f64,
    pub unpriced_calls: u64,
    pub usage_unknown_calls: u64,
    pub unreported_cost_records: u64,
    pub unreported_usage_records: u64,
}

impl UsageRollupRow {
    pub fn complete_cost_usd(&self) -> Option<f64> {
        (self.unreported_cost_records == 0
            && self.unreported_usage_records == 0
            && self.unpriced_calls == 0
            && self.usage_unknown_calls == 0)
            .then_some(self.reported_cost_usd)
    }

    pub fn total_tokens(&self) -> u64 {
        self.input_tokens.saturating_add(self.output_tokens)
    }
}

pub fn project_usage_store_path(project_root: impl AsRef<Path>) -> PathBuf {
    project_root
        .as_ref()
        .join(PROJECT_USAGE_STORE_RELATIVE_PATH)
}

/// Append to `<project_root>/.burin/usage.ndjson`, ensuring the project-local
/// `.burin/` exists and is self-ignoring. Prefer this over building the path
/// and calling [`append_record`] directly.
pub fn append_project_record(project_root: impl AsRef<Path>, record: &UsageRecord) -> Result<()> {
    let project_root = project_root.as_ref();
    crate::burin_dir::ensure_project_burin_dir(project_root)
        .with_context(|| format!("create {}/.burin", project_root.display()))?;
    append_record(project_usage_store_path(project_root), record)
}

pub fn append_record(path: impl AsRef<Path>, record: &UsageRecord) -> Result<()> {
    let path = path.as_ref();
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("create usage store directory {}", parent.display()))?;
    }
    let mut file = crate::private_state::open_private_append(path)
        .with_context(|| format!("open usage store {}", path.display()))?;
    let mut line = serde_json::to_string(record).context("serialize usage record")?;
    line.push('\n');
    file.write_all(line.as_bytes())
        .context("write usage record")?;
    Ok(())
}

pub fn read_records(path: impl AsRef<Path>) -> Result<Vec<UsageRecord>> {
    let path = path.as_ref();
    let file = match OpenOptions::new().read(true).open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(error).with_context(|| format!("open usage store {}", path.display()));
        }
    };
    let reader = BufReader::new(file);
    let mut records = Vec::new();
    for (index, line) in reader.lines().enumerate() {
        let line = line.with_context(|| format!("read usage store {}", path.display()))?;
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let record: UsageRecord = serde_json::from_str(trimmed)
            .with_context(|| format!("decode usage store {} line {}", path.display(), index + 1))?;
        anyhow::ensure!(
            record.schema_version == USAGE_SCHEMA_VERSION,
            "unsupported usage schema {} in {} line {}",
            record.schema_version,
            path.display(),
            index + 1
        );
        anyhow::ensure!(
            record.known_cost_usd.is_finite()
                && record.known_cost_usd >= 0.0
                && record
                    .cost_usd
                    .is_none_or(|cost| cost.is_finite() && cost >= 0.0),
            "invalid usage cost in {} line {}",
            path.display(),
            index + 1
        );
        anyhow::ensure!(
            record.cost_usd.is_none()
                || (record.provider_call_count.is_some()
                    && record.input_tokens.is_some()
                    && record.output_tokens.is_some()
                    && record.cache_read_tokens.is_some()
                    && record.cache_write_tokens.is_some()
                    && record.unpriced_calls == Some(0)
                    && record.usage_unknown_calls == Some(0)),
            "complete usage cost lacks complete accounting in {} line {}",
            path.display(),
            index + 1
        );
        records.push(record);
    }
    Ok(records)
}

pub fn rollup_records(
    records: &[UsageRecord],
    window: UsageWindow,
    now_ms: i64,
) -> Vec<UsageRollupRow> {
    let cutoff = window.cutoff_ms(now_ms);
    let mut rows: BTreeMap<(Option<String>, String, String), UsageRollupRow> = BTreeMap::new();
    for record in records {
        if cutoff.is_some_and(|cutoff| record.recorded_at_ms < cutoff) {
            continue;
        }
        let surface = record
            .surface
            .as_deref()
            .map(non_empty_or_unknown)
            .filter(|value| value != "unknown");
        let provider = non_empty_or_unknown(&record.provider);
        let model = non_empty_or_unknown(&record.model);
        let row = rows
            .entry((surface.clone(), provider.clone(), model.clone()))
            .or_insert_with(|| UsageRollupRow {
                surface,
                provider,
                model,
                ..UsageRollupRow::default()
            });
        row.records = row.records.saturating_add(1);
        row.input_tokens = row
            .input_tokens
            .saturating_add(record.input_tokens.unwrap_or(0));
        row.output_tokens = row
            .output_tokens
            .saturating_add(record.output_tokens.unwrap_or(0));
        row.cache_read_tokens = row
            .cache_read_tokens
            .saturating_add(record.cache_read_tokens.unwrap_or(0));
        row.cache_write_tokens = row
            .cache_write_tokens
            .saturating_add(record.cache_write_tokens.unwrap_or(0));
        row.known_cost_usd += record.known_cost_usd;
        row.reported_cost_usd += record.cost_usd.unwrap_or(0.0);
        row.unpriced_calls = row
            .unpriced_calls
            .saturating_add(record.unpriced_calls.unwrap_or(0));
        row.usage_unknown_calls = row
            .usage_unknown_calls
            .saturating_add(record.usage_unknown_calls.unwrap_or(0));
        row.unreported_cost_records = row
            .unreported_cost_records
            .saturating_add(u64::from(record.cost_usd.is_none()));
        row.unreported_usage_records = row.unreported_usage_records.saturating_add(u64::from(
            record.input_tokens.is_none()
                || record.output_tokens.is_none()
                || record.cache_read_tokens.is_none()
                || record.cache_write_tokens.is_none()
                || record.provider_call_count.is_none()
                || record.unpriced_calls.is_none()
                || record.usage_unknown_calls.is_none()
                || record.usage_unknown_calls != Some(0),
        ));
    }
    let mut rows: Vec<_> = rows.into_values().collect();
    rows.sort_by(|left, right| {
        right
            .known_cost_usd
            .total_cmp(&left.known_cost_usd)
            .then_with(|| right.total_tokens().cmp(&left.total_tokens()))
            .then_with(|| left.provider.cmp(&right.provider))
            .then_with(|| left.model.cmp(&right.model))
    });
    rows
}

/// Combine model rows while retaining their cost and usage coverage.
pub fn usage_rollup_totals(rows: &[UsageRollupRow]) -> UsageRollupRow {
    rows.iter()
        .fold(UsageRollupRow::default(), |mut total, row| {
            total.records = total.records.saturating_add(row.records);
            total.input_tokens = total.input_tokens.saturating_add(row.input_tokens);
            total.output_tokens = total.output_tokens.saturating_add(row.output_tokens);
            total.cache_read_tokens = total
                .cache_read_tokens
                .saturating_add(row.cache_read_tokens);
            total.cache_write_tokens = total
                .cache_write_tokens
                .saturating_add(row.cache_write_tokens);
            total.known_cost_usd += row.known_cost_usd;
            total.reported_cost_usd += row.reported_cost_usd;
            total.unpriced_calls = total.unpriced_calls.saturating_add(row.unpriced_calls);
            total.usage_unknown_calls = total
                .usage_unknown_calls
                .saturating_add(row.usage_unknown_calls);
            total.unreported_cost_records = total
                .unreported_cost_records
                .saturating_add(row.unreported_cost_records);
            total.unreported_usage_records = total
                .unreported_usage_records
                .saturating_add(row.unreported_usage_records);
            total
        })
}

pub fn current_epoch_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

pub fn headless_usage_store_enabled() -> bool {
    std::env::var("BURIN_HEADLESS_USAGE_STORE")
        .ok()
        .is_some_and(|value| {
            matches!(
                value.trim().to_ascii_lowercase().as_str(),
                "1" | "true" | "yes" | "on"
            )
        })
}

fn positive_delta(current: f64, previous: f64) -> f64 {
    if !current.is_finite() || !previous.is_finite() || current <= previous {
        0.0
    } else {
        current - previous
    }
}

fn non_empty_or_unknown(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        "unknown".to_string()
    } else {
        trimmed.to_string()
    }
}

pub fn cache_supported_from_event(params: &Value) -> Option<bool> {
    bool_path(params, &["iterationInfo", "cache_supported"])
        .or_else(|| bool_path(params, &["iterationInfo", "cacheSupported"]))
}

fn bool_path(value: &Value, path: &[&str]) -> Option<bool> {
    let mut cursor = value;
    for key in path {
        cursor = cursor.get(*key)?;
    }
    cursor.as_bool()
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_764_676_800_000; // 2025-12-02T12:00:00Z

    fn record(
        recorded_at_ms: i64,
        provider: &str,
        model: &str,
        input_tokens: u64,
        output_tokens: u64,
        cost_usd: f64,
    ) -> UsageRecord {
        UsageRecord {
            schema_version: USAGE_SCHEMA_VERSION,
            recorded_at_ms,
            session_id: "sess".to_string(),
            provider: provider.to_string(),
            model: model.to_string(),
            serving_base_url: None,
            inference_boundary_rule: None,
            input_tokens: Some(input_tokens),
            output_tokens: Some(output_tokens),
            cache_read_tokens: Some(0),
            cache_write_tokens: Some(0),
            cache_supported: None,
            cost_usd: Some(cost_usd),
            known_cost_usd: cost_usd,
            provider_call_count: Some(1),
            unpriced_calls: Some(0),
            usage_unknown_calls: Some(0),
            surface: None,
            event: None,
            completion_kind: None,
            record_id: None,
            context_hash: None,
        }
    }

    #[test]
    fn reader_and_rollup_preserve_reported_complete_cost_separately() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        let mut first = record(NOW, "provider", "model", 10, 5, 0.3);
        first.known_cost_usd = 0.2;
        let mut second = record(NOW, "provider", "model", 20, 10, 0.4);
        second.known_cost_usd = 0.1;
        append_record(&path, &first).expect("append first complete record");
        append_record(&path, &second).expect("append second complete record");

        let records = read_records(&path).expect("read reported complete costs");
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(rows.len(), 1);
        assert!((rows[0].known_cost_usd - 0.3).abs() < 1e-9);
        assert!((rows[0].complete_cost_usd().expect("complete cost") - 0.7).abs() < 1e-9);
        let total = usage_rollup_totals(&rows);
        assert!((total.known_cost_usd - 0.3).abs() < 1e-9);
        assert!((total.complete_cost_usd().expect("complete total") - 0.7).abs() < 1e-9);

        let mut other = record(NOW, "provider", "other-model", 30, 15, 0.6);
        other.known_cost_usd = 0.4;
        append_record(&path, &other).expect("append second model");
        let records = read_records(&path).expect("read both model populations");
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(rows.len(), 2);
        let total = usage_rollup_totals(&rows);
        assert_eq!(total.records, 3);
        assert!((total.known_cost_usd - 0.7).abs() < 1e-9);
        assert!((total.complete_cost_usd().expect("complete total") - 1.3).abs() < 1e-9);

        let mut missing = record(NOW, "provider", "model", 0, 0, 0.0);
        missing.cost_usd = None;
        missing.known_cost_usd = 0.05;
        missing.unpriced_calls = Some(1);
        append_record(&path, &missing).expect("append incomplete cost");
        let mut unknown = record(NOW, "provider", "model", 0, 0, 0.0);
        unknown.cost_usd = None;
        unknown.input_tokens = None;
        unknown.provider_call_count = None;
        unknown.usage_unknown_calls = None;
        append_record(&path, &unknown).expect("append unknown accounting");

        let records = read_records(&path).expect("read mixed certainty records");
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(rows.len(), 2);
        let mixed = rows
            .iter()
            .find(|row| row.model == "model")
            .expect("mixed model");
        assert_eq!(mixed.records, 4);
        assert!((mixed.known_cost_usd - 0.35).abs() < 1e-9);
        assert_eq!(mixed.complete_cost_usd(), None);
        assert_eq!(mixed.unreported_cost_records, 2);
        assert_eq!(mixed.unreported_usage_records, 1);
        assert_eq!(mixed.unpriced_calls, 1);
        let total = usage_rollup_totals(&rows);
        assert_eq!(total.records, 5);
        assert!((total.known_cost_usd - 0.75).abs() < 1e-9);
        assert_eq!(total.complete_cost_usd(), None);
        assert_eq!(total.unreported_cost_records, 2);
        assert_eq!(total.unreported_usage_records, 1);
    }

    #[test]
    fn swift_completion_wire_rows_keep_known_cost_and_unreported_attempt() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        fs::write(
            &path,
            include_str!("../tests/fixtures/inline-completion-usage.ndjson"),
        )
        .expect("write Swift native completion receipt");
        let records = read_records(&path).expect("read both Swift-written rows");
        assert_eq!(records.len(), 2);
        assert_eq!(records[0].cost_usd, Some(0.0001449));
        assert_eq!(records[0].provider_call_count, Some(1));
        assert_eq!(records[1].cost_usd, None);
        assert_eq!(records[1].input_tokens, None);
        assert_eq!(records[1].provider_call_count, None);
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].records, 2);
        assert_eq!(rows[0].known_cost_usd, 0.0001449);
        assert_eq!(rows[0].total_tokens(), 1004);
        assert_eq!(rows[0].cache_read_tokens, 100);
        assert_eq!(rows[0].unreported_cost_records, 1);
        assert_eq!(rows[0].unreported_usage_records, 1);
        assert_eq!(rows[0].complete_cost_usd(), None);
    }

    #[test]
    fn cumulative_totals_produce_positive_deltas_only() {
        let previous = UsageTotals {
            input_tokens: 100,
            output_tokens: 50,
            cache_read_tokens: 10,
            cache_write_tokens: 5,
            cost_usd: 0.25,
            ..Default::default()
        };
        let current = UsageTotals {
            input_tokens: 175,
            output_tokens: 65,
            cache_read_tokens: 30,
            cache_write_tokens: 7,
            cost_usd: 0.40,
            ..Default::default()
        };

        let delta = current.delta_since(previous);
        assert_eq!(delta.input_tokens, 75);
        assert_eq!(delta.output_tokens, 15);
        assert_eq!(delta.cache_read_tokens, 20);
        assert_eq!(delta.cache_write_tokens, 2);
        assert!((delta.cost_usd - 0.15).abs() < 1e-9);

        let reverse = previous.delta_since(current);
        assert_eq!(reverse.input_tokens, 0);
        assert_eq!(reverse.output_tokens, 0);
        assert_eq!(reverse.cache_read_tokens, 0);
        assert_eq!(reverse.cache_write_tokens, 0);
        assert_eq!(reverse.cost_usd, 0.0);
    }

    #[test]
    fn rollup_groups_by_provider_and_model() {
        let records = vec![
            record(NOW - DAY_MS, "openrouter", "qwen", 10, 5, 0.01),
            record(NOW - DAY_MS + 1, "openrouter", "qwen", 20, 10, 0.02),
            record(NOW - DAY_MS + 2, "anthropic", "sonnet", 100, 50, 0.20),
        ];

        let rows = rollup_records(&records, UsageWindow::Last7d, NOW);

        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].provider, "anthropic");
        assert_eq!(rows[0].model, "sonnet");
        assert_eq!(rows[0].records, 1);
        assert_eq!(rows[0].input_tokens, 100);
        assert_eq!(rows[0].output_tokens, 50);
        assert!((rows[0].known_cost_usd - 0.20).abs() < 1e-9);
        assert_eq!(rows[1].provider, "openrouter");
        assert_eq!(rows[1].model, "qwen");
        assert_eq!(rows[1].records, 2);
        assert_eq!(rows[1].input_tokens, 30);
        assert_eq!(rows[1].output_tokens, 15);
        assert!((rows[1].known_cost_usd - 0.03).abs() < 1e-9);
    }

    #[test]
    fn delta_without_call_certainty_keeps_only_known_subtotal() {
        let record = UsageRecord::new(
            NOW,
            "session",
            "provider",
            "model",
            UsageDelta {
                input_tokens: 10,
                cost_usd: 0.02,
                ..UsageDelta::default()
            },
        )
        .expect("nonempty delta");
        assert_eq!(record.known_cost_usd, 0.02);
        assert_eq!(record.cost_usd, None);
        assert_eq!(record.provider_call_count, None);
        let rows = rollup_records(&[record], UsageWindow::All, NOW);
        assert_eq!(rows[0].known_cost_usd, 0.02);
        assert_eq!(rows[0].unreported_cost_records, 1);
    }

    #[test]
    fn rollup_keeps_completion_surface_separate() {
        let mut completion = record(NOW, "ollama", "qwen", 100, 10, 0.0);
        completion.surface = Some("completion".to_string());
        let records = vec![record(NOW, "ollama", "qwen", 10, 5, 0.01), completion];

        let rows = rollup_records(&records, UsageWindow::All, NOW);

        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].surface.as_deref(), None);
        assert_eq!(rows[1].surface.as_deref(), Some("completion"));
    }

    #[test]
    fn rollup_filters_windows_against_supplied_now() {
        let records = vec![
            record(NOW - 2 * DAY_MS, "p", "old", 1, 1, 0.01),
            record(NOW - 1_000, "p", "today", 2, 2, 0.02),
            record(NOW - 8 * DAY_MS, "p", "eight-days", 3, 3, 0.03),
            record(NOW - 31 * DAY_MS, "p", "thirty-one-days", 4, 4, 0.04),
        ];

        let today = rollup_records(&records, UsageWindow::Today, NOW);
        assert_eq!(
            today
                .iter()
                .map(|row| row.model.as_str())
                .collect::<Vec<_>>(),
            vec!["today"]
        );

        let last_7d = rollup_records(&records, UsageWindow::Last7d, NOW);
        assert_eq!(
            last_7d
                .iter()
                .map(|row| row.model.as_str())
                .collect::<Vec<_>>(),
            vec!["today", "old"]
        );

        let last_30d = rollup_records(&records, UsageWindow::Last30d, NOW);
        assert_eq!(last_30d.len(), 3);

        let all = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(all.len(), 4);
    }

    #[test]
    fn ndjson_reader_refuses_partial_reads() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        fs::write(
            &path,
            format!(
                "{}\nnot-json\n\n{}\n",
                serde_json::to_string(&record(NOW, "p", "m", 1, 2, 0.01)).unwrap(),
                serde_json::to_string(&record(NOW + 1, "p", "m", 3, 4, 0.02)).unwrap(),
            ),
        )
        .expect("write fixture");

        let error = read_records(&path).expect_err("malformed row must not disappear");
        assert!(error.to_string().contains("line 2"));
    }

    #[test]
    fn append_record_creates_project_burin_directory() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = project_usage_store_path(dir.path());
        let usage = record(NOW, "p", "m", 1, 2, 0.01)
            .with_serving_base_url(Some("http://127.0.0.1:8080/v1"));

        append_record(&path, &usage).expect("append");
        append_record(&path, &usage).expect("append again");

        let records = read_records(path).expect("read back");
        assert_eq!(records.len(), 2);
        assert_eq!(records[0].schema_version, 3);
        assert_eq!(
            records[0].serving_base_url.as_deref(),
            Some("http://127.0.0.1:8080/v1")
        );
    }

    #[test]
    fn current_usage_records_allow_absent_serving_endpoint() {
        let record: UsageRecord = serde_json::from_value(serde_json::json!({
            "schema_version": 3,
            "recorded_at_ms": NOW,
            "session_id": "legacy",
            "provider": "ollama",
            "model": "qwen",
            "input_tokens": 1,
            "output_tokens": 1,
            "cache_read_tokens": 0,
            "cache_write_tokens": 0,
            "cost_usd": 0.0,
            "known_cost_usd": 0.0,
            "provider_call_count": 1,
            "unpriced_calls": 0,
            "usage_unknown_calls": 0
        }))
        .expect("current usage record");
        assert_eq!(record.serving_base_url, None);
    }

    #[test]
    fn unknown_cost_rows_survive_reading_and_rollups() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        let mut partial = record(NOW, "openai", "model", 1000, 4, 0.0001449);
        partial.cost_usd = None;
        partial.unpriced_calls = Some(1);
        partial.usage_unknown_calls = Some(1);
        partial.cache_read_tokens = Some(100);
        let zero = record(NOW, "local", "model", 10, 2, 0.0);
        append_record(&path, &partial).expect("append partial");
        append_record(&path, &zero).expect("append measured zero");
        let records = read_records(&path).expect("read both rows");
        assert_eq!(records.len(), 2);
        assert_eq!(records[0].cost_usd, None);
        assert_eq!(records[1].cost_usd, Some(0.0));
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        let partial = rows.iter().find(|row| row.provider == "openai").unwrap();
        assert_eq!(partial.known_cost_usd, 0.0001449);
        assert_eq!(partial.unpriced_calls, 1);
        assert_eq!(partial.usage_unknown_calls, 1);
        assert_eq!(partial.unreported_cost_records, 1);
        assert_eq!(partial.unreported_usage_records, 1);
        assert_eq!(partial.total_tokens(), 1004);
        let zero = rows.iter().find(|row| row.provider == "local").unwrap();
        assert_eq!(zero.known_cost_usd, 0.0);
        assert_eq!(zero.unreported_cost_records, 0);
    }

    #[test]
    fn unobserved_completion_attempt_keeps_absent_token_and_call_facts() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        fs::write(
            &path,
            serde_json::to_string(&serde_json::json!({
                "schema_version": 3, "recorded_at_ms": NOW, "session_id": "swift-session",
                "provider": "openai", "model": "model", "known_cost_usd": 0.0,
                "surface": "completion", "event": "unreported"
            }))
            .unwrap(),
        )
        .expect("write Swift-shaped unavailable record");
        let records = read_records(path).expect("read unavailable attempt");
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].input_tokens, None);
        assert_eq!(records[0].output_tokens, None);
        assert_eq!(records[0].provider_call_count, None);
        assert_eq!(records[0].unpriced_calls, None);
        assert_eq!(records[0].usage_unknown_calls, None);
        let rows = rollup_records(&records, UsageWindow::All, NOW);
        assert_eq!(rows[0].records, 1);
        assert_eq!(rows[0].known_cost_usd, 0.0);
        assert_eq!(rows[0].complete_cost_usd(), None);
        assert_eq!(rows[0].unreported_cost_records, 1);
        assert_eq!(rows[0].unreported_usage_records, 1);
    }

    #[test]
    fn reader_refuses_complete_cost_without_a_call_census() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("usage.ndjson");
        let mut unknown = record(NOW, "provider", "model", 100, 2, 0.01);
        unknown.provider_call_count = None;
        append_record(&path, &unknown).expect("append inconsistent fixture");
        let error = read_records(path).expect_err("unknown census cannot certify a complete cost");
        assert!(error.to_string().contains("lacks complete accounting"));
    }
}
