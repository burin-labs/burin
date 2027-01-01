//! Typed context-window accounting decoded from Harn checkpoints.
//!
//! Harn owns request-token accounting. The protocol layer owns validation of
//! the wire shape, while UI state only retains and renders the decoded value.

use serde::Deserialize;

/// The Harn checkpoint schema decoded into [`ContextTokenBreakdown`].
pub const CONTEXT_TOKEN_BREAKDOWN_SCHEMA: &str = "harn.llm.context_token_breakdown.v1";
pub const CONTEXT_ASSEMBLY_RECEIPT_SCHEMA: &str = "burin.context_assembly_receipt.v1";

/// One file considered for the model's project rules, in resolver order.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct GuidanceFile {
    pub path: String,
    #[serde(default = "workspace_scope")]
    pub scope: String,
    pub chars: usize,
    pub delivered: bool,
    pub truncated: bool,
    /// Why policy, not the budget, kept the file out; empty otherwise.
    #[serde(default)]
    pub skipped: String,
}

fn workspace_scope() -> String {
    "workspace".to_string()
}

/// The guidance portion of the actual prompt assembly receipt.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct GuidanceResolution {
    pub guidance_files_found: usize,
    pub guidance_files: Vec<GuidanceFile>,
}

impl GuidanceResolution {
    pub fn delivered_count(&self) -> usize {
        self.guidance_files
            .iter()
            .filter(|file| file.delivered)
            .count()
    }

    pub fn omitted_count(&self) -> usize {
        self.guidance_files_found
            .saturating_sub(self.delivered_count())
    }
}

/// One named contribution to an assembled model request.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct ContextTokenSegment {
    pub id: String,
    pub label: String,
    pub tokens: u64,
}

/// Projected context-window use for the latest assembled model request.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct ContextTokenBreakdown {
    pub provider: String,
    pub model: String,
    pub call_id: String,
    pub iteration: u64,
    pub tool_format: String,
    pub segments: Vec<ContextTokenSegment>,
    pub input_tokens: u64,
    pub output_budget_tokens: u64,
    pub context_tokens: u64,
    pub message_count: u64,
    pub native_tool_count: u64,
    pub provider_tool_count: u64,
}
