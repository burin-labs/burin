use serde::Serialize;

/// Client-observed session cleanup, independent of the agent turn's outcome.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum SessionCloseOutcome {
    Closed,
    Failed {
        reason: String,
    },
    #[default]
    Skipped,
}
