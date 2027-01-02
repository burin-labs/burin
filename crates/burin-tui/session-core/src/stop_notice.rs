//! Product recovery copy projected from the shared notice registry.

use crate::stop_notices_generated::{self, NoticeTemplate};
use burin_tui_protocol::HarnAgentTerminalClass;
use burin_tui_util::localization::translate;

pub struct TurnStopNotice {
    pub transcript: String,
    pub status: String,
    pub show_route: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyRejectionProvider {
    pub id: String,
    pub display_name: String,
}

/// Surfaces supply their controls; the registry owns the explanation and remedy.
#[must_use]
pub fn turn_stop_notice(
    class: &HarnAgentTerminalClass,
    model_selector: Option<&str>,
    source_message: Option<&str>,
) -> TurnStopNotice {
    let mut notice = render(
        stop_notices_generated::template(class.as_str()),
        model_selector,
        source_message,
        None,
    );
    if model_selector.is_some() && *class == HarnAgentTerminalClass::ContextOverflow {
        notice.transcript = with_other_model(&notice.transcript);
    }
    notice
}

/// Name the way to another model after an ending that another model may get past.
/// Only the interactive app has `/model`, so the shared sentences leave it out.
#[must_use]
pub fn with_other_model(text: &str) -> String {
    format!("{text} {}", translate("To use another model, type /model."))
}

#[must_use]
pub fn connection_failure_notice(model_selector: Option<&str>) -> TurnStopNotice {
    render(
        stop_notices_generated::connection_failure(),
        model_selector,
        None,
        None,
    )
}

/// Keep the provider's command identifier distinct from its display name.
#[must_use]
pub fn key_rejected_notice(
    provider: Option<&KeyRejectionProvider>,
    model_selector: Option<&str>,
) -> TurnStopNotice {
    render(
        stop_notices_generated::key_rejected(),
        model_selector,
        None,
        provider,
    )
}

#[must_use]
pub fn runtime_exit_notice(model_selector: Option<&str>) -> TurnStopNotice {
    render(
        stop_notices_generated::runtime_exit(),
        model_selector,
        None,
        None,
    )
}

/// Which ceiling a `budget_exhausted` event named.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BudgetCeiling {
    Iteration,
    Spend,
    Tokens,
    Time,
    UnpricedCall,
    VerifyFailed,
    Unknown,
}

/// The typed facts of a `budget_exhausted` event that a person is told.
#[derive(Debug, Clone, Default)]
pub struct BudgetCeilingFacts {
    pub kind: Option<String>,
    pub max_iterations: Option<u64>,
    pub limit_value: Option<f64>,
    pub spent_usd: Option<f64>,
    pub wall_clock_ms: Option<u64>,
}

impl BudgetCeilingFacts {
    #[must_use]
    pub fn ceiling(&self) -> BudgetCeiling {
        let kind = self.kind.as_deref().unwrap_or_default();
        let named = stop_notices_generated::BUDGET_CEILING_KINDS
            .iter()
            .find(|(candidate, _)| *candidate == kind)
            .map(|(_, ceiling)| *ceiling);
        match named {
            Some("iteration") => BudgetCeiling::Iteration,
            Some("spend") => BudgetCeiling::Spend,
            Some("tokens") => BudgetCeiling::Tokens,
            Some("time") => BudgetCeiling::Time,
            Some("unpriced_call") => BudgetCeiling::UnpricedCall,
            Some("verify_failed") => BudgetCeiling::VerifyFailed,
            _ => BudgetCeiling::Unknown,
        }
    }

    /// The one plain sentence naming the ceiling that ended the run.
    #[must_use]
    pub fn sentence(&self) -> String {
        let usd = |value: f64| format!("${value:.2}");
        match (self.ceiling(), self.limit_value, self.spent_usd) {
            (BudgetCeiling::Iteration, ..) => {
                match self.max_iterations.filter(|steps| *steps > 0) {
                    Some(steps) => ceiling_text("iteration").replace("{steps}", &steps.to_string()),
                    None => ceiling_text("unknown"),
                }
            }
            (BudgetCeiling::Spend, Some(limit), Some(spent)) => ceiling_text("spend")
                .replace("{limit}", &usd(limit))
                .replace("{spent}", &usd(spent)),
            (BudgetCeiling::Spend, None, Some(spent)) => {
                ceiling_text("spend_no_limit").replace("{spent}", &usd(spent))
            }
            (BudgetCeiling::Tokens, Some(limit), _) => {
                ceiling_text("tokens").replace("{limit}", &group_thousands(limit))
            }
            (BudgetCeiling::Tokens, None, _) => ceiling_text("tokens_no_limit"),
            (BudgetCeiling::Time, ..) => match self.wall_clock_ms {
                None => ceiling_text("time_no_limit"),
                Some(ms) if ms < 90_000 => ceiling_text("time_one_minute"),
                Some(ms) => {
                    ceiling_text("time").replace("{minutes}", &((ms + 30_000) / 60_000).to_string())
                }
            },
            (BudgetCeiling::UnpricedCall, ..) => ceiling_text("unpriced_call"),
            (BudgetCeiling::VerifyFailed, ..) => ceiling_text("verify_failed"),
            _ => ceiling_text("unknown"),
        }
    }
}

pub(crate) fn ceiling_text(id: &str) -> String {
    let english = stop_notices_generated::BUDGET_CEILING_SENTENCES
        .iter()
        .find(|(candidate, _)| *candidate == id)
        .map_or("", |(_, sentence)| *sentence);
    translate(english).to_string()
}

fn group_thousands(value: f64) -> String {
    let digits = format!("{value:.0}");
    let mut grouped = String::new();
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index) % 3 == 0 {
            grouped.push(',');
        }
        grouped.push(digit);
    }
    grouped
}

fn render(
    template: NoticeTemplate,
    model_selector: Option<&str>,
    source_message: Option<&str>,
    provider: Option<&KeyRejectionProvider>,
) -> TurnStopNotice {
    let provider_name = provider
        .map(|provider| provider.display_name.as_str())
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| translate("The model provider"));
    let model_action = model_selector.map_or_else(
        || translate("choose a model").to_string(),
        |selector| {
            burin_tui_util::localized_format!("choose a model with {selector}", selector = selector)
        },
    );
    let (key_location, restart_action) = if model_selector.is_some() {
        (
            provider.map_or_else(
                || "`/keys`".to_string(),
                |provider| format!("`/keys set {}`", provider.id),
            ),
            translate("Run `/restart-harn`"),
        )
    } else {
        (
            translate("the provider configuration").to_string(),
            translate("Restart the agent runtime"),
        )
    };
    let text = |value: &str| {
        translate(value)
            .replace("{modelAction}", &model_action)
            .replace("{keyLocation}", &key_location)
            .replace("{restartAction}", restart_action)
            .replace("{provider}", provider_name)
    };
    let remedy = source_message
        .map(str::trim)
        .filter(|message| template.source_message && !message.is_empty());
    TurnStopNotice {
        transcript: remedy.map_or_else(|| text(template.transcript), str::to_string),
        status: remedy.map_or_else(|| text(template.status), str::to_string),
        show_route: template.show_route,
    }
}

#[cfg(test)]
mod budget_ceiling_tests {
    use super::*;
    use serde_json::Value;

    /// The Swift test reads the same examples, so both surfaces say the same sentence.
    #[test]
    fn every_ceiling_says_the_shared_sentence() {
        let registry: Value =
            serde_json::from_str(include_str!("../../../../spec/turn-stop-notices.json")).unwrap();
        let examples = registry["budgetCeilings"]["examples"].as_array().unwrap();
        assert!(!examples.is_empty());
        for example in examples {
            let facts = BudgetCeilingFacts {
                kind: example["kind"].as_str().map(str::to_string),
                max_iterations: example["maxIterations"].as_u64(),
                limit_value: example["limitValue"].as_f64(),
                spent_usd: example["spentUsd"].as_f64(),
                wall_clock_ms: example["wallClockMs"].as_u64(),
            };
            assert_eq!(
                facts.sentence(),
                example["sentence"].as_str().unwrap(),
                "{example}"
            );
        }
    }
}
