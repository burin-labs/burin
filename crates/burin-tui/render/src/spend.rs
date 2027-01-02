//! Spend-limit HUD + circuit-breaker stop card (burin#1480).
//!
//! Cline parity: a glanceable live-spend indicator during a turn, and a hard
//! "Spend limit reached" card when the cap trips. Both are pure render helpers
//! over the client's mirror of harn's spend state — the cap itself is enforced
//! by harn's `call_budget` primitive (`harn_vm::install_llm_cost_budget` /
//! `install_llm_token_budget`); the client only *configures* the cap and
//! *renders* harn's emitted usage + `budget_exhausted` events.
//!
//! - [`spend_hud_spans`] builds the status-bar HUD: cumulative USD + tokens,
//!   and — when a cap is set — a tiny gauge + the cap ceiling, colored by how
//!   close the session is to the limit (green → yellow → red).
//! - [`stop_card_request`] builds the blocking card as an [`ApprovalRequest`]
//!   so it reuses the existing HITL approval modal (no new modal system): the
//!   options are Raise limit / Stop / Review.

use ratatui::style::{Modifier, Style};
use ratatui::text::Span;

use burin_tui_session_core::{with_other_model, BudgetCeiling, BudgetCeilingFacts};
use burin_tui_state::{SpendLimits, Spent};
use burin_tui_widgets::dim_style_with;

use crate::approval::{ApprovalOption, ApprovalRequest};
use crate::RenderConfig;

/// Option id for "raise the cap and continue" on the stop card.
pub const STOP_CARD_RAISE: &str = "raise_limit";
/// Option id for "stop the turn" on the stop card.
pub const STOP_CARD_STOP: &str = "stop";
/// Option id for "review the session" on the stop card.
pub const STOP_CARD_REVIEW: &str = "review";

/// Sentinel `request_id` for the spend stop card. It is a *client-originated*
/// card (not a harn HITL waitpoint), so it carries no real harn request id; the
/// app keys on this to route the user's choice locally (raise/stop/review)
/// instead of replying over the wire.
pub const STOP_CARD_REQUEST_ID: &str = "burin_spend_limit_stop";

/// The fraction at which the HUD flips from green to yellow ("getting close").
const WARN_FRACTION: f64 = 0.75;
/// The fraction at which the HUD flips to red ("about to trip").
const DANGER_FRACTION: f64 = 0.9;

/// Build the live-spend HUD spans for the status bar.
///
/// Leads with the cumulative token rollup as a live **in/out split**
/// (`12.3k in / 1.2k out`) so the granularity of a running turn is glanceable at
/// the point of supervision, then the cumulative `$cost`. When a cap is
/// configured it appends the ceiling (` / $cap`, and `· N/cap tok` for a token
/// cap) plus a compact `[###···]` gauge of the tighter dimension, colored by
/// proximity to the limit. With no cap set the figures render dim
/// (informational only). `input_tokens` + `output_tokens` are the session
/// rollups harn streams per patch; their sum is what the token cap charges
/// against.
pub fn spend_hud_spans(
    spent: impl Into<Spent>,
    input_tokens: u64,
    output_tokens: u64,
    limits: SpendLimits,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    spend_hud_spans_with_cache(spent, input_tokens, output_tokens, 0, 0, limits, config)
}

/// Build the live-spend HUD without hiding provider cache traffic. `input_tokens`
/// is uncached input; cache reads and cache writes are separate billing/context
/// categories and remain separately labelled instead of being misleadingly
/// folded into the direct-input count.
pub fn spend_hud_spans_with_cache(
    spent: impl Into<Spent>,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    limits: SpendLimits,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    let spent = spent.into();
    let spent_usd = spent.usd;
    let total_tokens = input_tokens.saturating_add(output_tokens);
    let style = gauge_style(driving_fraction(spent_usd, total_tokens, limits), config);
    let mut spans: Vec<Span<'static>> = Vec::new();

    if total_tokens > 0
        || cache_read_tokens > 0
        || cache_write_tokens > 0
        || limits.max_tokens.is_some()
    {
        // A token cap still surfaces the total ceiling because the sum is what
        // Harn charges, while the uncapped readout preserves input/output detail.
        let mut token_text = burin_tui_util::localized_format!(
            "{} in / {} out",
            compact_token_count(input_tokens),
            compact_token_count(output_tokens)
        );
        if cache_read_tokens > 0 || cache_write_tokens > 0 {
            token_text.push_str(&burin_tui_util::localized_format!(
                ", cache {} read / {} write",
                compact_token_count(cache_read_tokens),
                compact_token_count(cache_write_tokens),
            ));
        }
        if let Some(cap) = limits.max_tokens {
            token_text.push_str(&burin_tui_util::localized_format!(
                ", {} / {} tok",
                compact_token_count(total_tokens),
                compact_token_count(cap)
            ));
        }
        spans.push(Span::styled(token_text, style));
    }

    // Cost trails the token split (`… \u{00b7} $0.0041`). No leading separator
    // when the token span self-omitted (zero tokens, no token cap).
    let sep = if spans.is_empty() { "" } else { ", " };
    spans.push(Span::styled(
        format!("{sep}{}", cost_text(spent, limits)),
        style,
    ));

    if let Some(fraction) = driving_fraction(spent_usd, total_tokens, limits) {
        spans.push(Span::styled(format!(" {}", gauge_bar(fraction)), style));
    }

    spans
}

/// The minimal spend HUD form used when the status/header has to collapse: the
/// cost figure alone (the token in/out split is the first thing dropped on a
/// narrow terminal — cost is the load-bearing number).
pub fn spend_hud_compact_spans(
    spent: impl Into<Spent>,
    limits: SpendLimits,
    config: &RenderConfig,
) -> Vec<Span<'static>> {
    let spent = spent.into();
    let style = gauge_style(limits.cost_fraction(spent.usd), config);
    vec![Span::styled(cost_text(spent, limits), style)]
}

/// The cost figure: `$0.0041`, `$0.12`, or `$0.12 / $1.00`. Nonzero sub-cent
/// spend keeps four decimal places so small live turns visibly advance instead
/// of sitting at `$0.00`; larger values and configured ceilings stay compact.
/// No outer padding — the status line owns separation between this cluster and
/// its neighbours.
fn cost_text(spent: Spent, limits: SpendLimits) -> String {
    let figure = match limits.max_cost_usd {
        Some(cap) => format!("{} / {}", cost_value(spent.usd), cost_value(cap)),
        None => cost_value(spent.usd),
    };
    format!("{}{figure}", spent.prefix())
}

fn cost_value(value: f64) -> String {
    burin_tui_util::usage_store::format_usd(value)
}

fn driving_fraction(spent_usd: f64, total_tokens: u64, limits: SpendLimits) -> Option<f64> {
    match (
        limits.cost_fraction(spent_usd),
        limits.token_fraction(total_tokens),
    ) {
        (Some(c), Some(t)) => Some(c.max(t)),
        (Some(c), None) => Some(c),
        (None, Some(t)) => Some(t),
        (None, None) => None,
    }
}

/// Render a tiny fixed-width gauge like `[####····]` for `fraction` in `[0,1]`.
fn gauge_bar(fraction: f64) -> String {
    const WIDTH: usize = 8;
    let filled = (fraction.clamp(0.0, 1.0) * WIDTH as f64).round() as usize;
    let filled = filled.min(WIDTH);
    let mut bar = String::with_capacity(WIDTH + 2);
    bar.push('[');
    for i in 0..WIDTH {
        bar.push(if i < filled { '#' } else { '·' }); // allow-middot: gauge fill, not a separator
    }
    bar.push(']');
    bar
}

fn compact_token_count(tokens: u64) -> String {
    // Spend lines keep exact counts until five digits.
    if tokens < 10_000 {
        tokens.to_string()
    } else {
        burin_tui_util::format::compact_count(tokens)
    }
}

/// Color the HUD by proximity to the cap: dim/gray when uncapped, green well
/// under, yellow approaching, red about to trip.
fn gauge_style(fraction: Option<f64>, config: &RenderConfig) -> Style {
    match fraction {
        None => dim_style_with(config.palette.subtle),
        Some(f) if f >= DANGER_FRACTION => Style::default()
            .fg(config.palette.danger)
            .add_modifier(Modifier::BOLD),
        Some(f) if f >= WARN_FRACTION => Style::default().fg(config.palette.warning),
        Some(_) => Style::default().fg(config.palette.success),
    }
}

/// The caps the stop card's raise option allows: each set dimension doubled
/// (the simplest sensible bump); an unset dimension stays unset.
pub fn raised_spend_limits(limits: SpendLimits) -> SpendLimits {
    SpendLimits {
        max_cost_usd: limits.max_cost_usd.map(|c| c * 2.0),
        max_tokens: limits.max_tokens.map(|t| t.saturating_mul(2)),
    }
}

/// How a cap reads in the stop card and its notices: dollars when a cost cap
/// is set, else tokens.
pub fn spend_ceiling_label(limits: SpendLimits) -> String {
    match limits.max_cost_usd {
        Some(cap) => format!("${cap:.2}"),
        None => limits
            .max_tokens
            .map(|t| burin_tui_util::localized_format!("{t} tok", t = t))
            .unwrap_or_else(|| "uncapped".to_string()),
    }
}

/// Build the blocking stop card as an [`ApprovalRequest`] (burin#1480), reusing
/// the HITL approval modal surface. The card halts the turn, names the ceiling
/// in one plain sentence, and offers Stop / Review, plus Raise where a higher
/// limit can actually let the run continue.
///
/// `limits` supplies the configured cap when the event omitted its value. The
/// returned request carries the [`STOP_CARD_REQUEST_ID`] sentinel so the app
/// handles the choice locally rather than replying to a harn waitpoint.
pub fn stop_card_request(mut facts: BudgetCeilingFacts, limits: SpendLimits) -> ApprovalRequest {
    let ceiling = facts.ceiling();
    facts.limit_value = facts.limit_value.or(match ceiling {
        BudgetCeiling::Spend => limits.max_cost_usd,
        // A token cap is a whole count well inside f64's exact range.
        #[allow(clippy::cast_precision_loss)]
        BudgetCeiling::Tokens => limits.max_tokens.map(|cap| cap as f64),
        _ => None,
    });
    let summary = facts.sentence();
    // Commands wait while the card is open, so they are named once it closes.
    let mut closing = summary.clone();
    if matches!(ceiling, BudgetCeiling::Spend | BudgetCeiling::Tokens) {
        closing.push(' ');
        closing.push_str(burin_tui_util::localization::translate(
            "To change the limit, type /limit.",
        ));
    }
    if !matches!(ceiling, BudgetCeiling::Spend | BudgetCeiling::Unknown) {
        closing = with_other_model(&closing);
    }
    let title = match ceiling {
        BudgetCeiling::Iteration => "Step limit reached",
        BudgetCeiling::Time => "Time limit reached",
        BudgetCeiling::Spend | BudgetCeiling::UnpricedCall => "Spend limit reached",
        _ => "Session limit reached",
    };
    let raises = matches!(
        ceiling,
        BudgetCeiling::Spend | BudgetCeiling::Tokens | BudgetCeiling::Unknown
    );

    // Stop is first, so it is the highlighted default: raising spend has to be
    // chosen, never reached by an Enter meant for something else. The raise
    // option names the amount it will allow. It grants continuation but is
    // handled LOCALLY (bump the cap + re-arm), not replied over the wire, so it
    // is modeled as a grant for the modal's green coloring.
    let raise_label = burin_tui_util::localized_format!(
        "Raise cap to {} & continue",
        spend_ceiling_label(raised_spend_limits(limits))
    );
    let mut options = vec![
        ApprovalOption::deny(
            STOP_CARD_STOP,
            burin_tui_util::localization::translate("Stop the turn"),
        )
        .with_reason(closing.clone()),
        ApprovalOption::deny(
            STOP_CARD_REVIEW,
            burin_tui_util::localization::translate("Review session"),
        )
        .with_reason(closing),
    ];
    if raises {
        options.push(ApprovalOption::approve(STOP_CARD_RAISE, raise_label));
    }

    ApprovalRequest {
        request_id: STOP_CARD_REQUEST_ID.to_string(),
        tool_name: title.to_string(),
        action_summary: summary,
        diff_preview: None,
        execution_context: Vec::new(),
        detail: Some("A prompt you type is kept until you choose.".to_string()),
        options,
        locations: Vec::new(),
        tool_description: None,
        tool_schema_changed: false,
        risk_reason: None,
        person_only: false,
        workspace_trust_note: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::config;

    #[test]
    fn compact_token_count_promotes_before_printing_1000k() {
        assert_eq!(compact_token_count(999_499), "999k");
        assert_eq!(compact_token_count(999_999), "1M");
    }

    fn spans_text(spans: &[Span<'static>]) -> String {
        spans.iter().map(|s| s.content.as_ref()).collect()
    }

    #[test]
    fn hud_without_cap_shows_in_out_split_and_cost_dim() {
        let spans = spend_hud_spans(0.0041, 900, 30, SpendLimits::default(), &config());
        let text = spans_text(&spans);
        assert!(text.contains("$0.0041"), "shows granular cost: {text}");
        // The live readout keeps the provider's input/output distinction.
        assert!(
            text.contains("900 in / 30 out"),
            "shows in/out split: {text}"
        );
        assert!(
            !text.contains("tok"),
            "no combined-total suffix uncapped: {text}"
        );
        assert!(!text.contains('['), "no gauge without a cap: {text}");
        // Uncapped figures are muted (the resolved theme's `subtle` role). The
        // token split leads, so it is the first span.
        assert_eq!(spans[0].style.fg, Some(config().palette.subtle));
    }

    #[test]
    fn hud_labels_cache_traffic_instead_of_hiding_system_context() {
        let spans = spend_hud_spans_with_cache(
            0.0387,
            11,
            832,
            5_744,
            6_521,
            SpendLimits::default(),
            &config(),
        );
        let text = spans_text(&spans);
        assert!(
            text.contains("11 in / 832 out"),
            "direct tokens remain exact: {text}"
        );
        assert!(
            text.contains("cache 5744 read / 6521 write"),
            "cached context is visible: {text}"
        );
    }

    #[test]
    fn an_unpriced_run_renders_its_cost_as_at_least() {
        let floor = Spent {
            usd: 0.02,
            is_floor: true,
        };
        let text = spans_text(&spend_hud_compact_spans(
            floor,
            SpendLimits::default(),
            &config(),
        ));
        assert_eq!(text, "at least $0.02");
        let text = spans_text(&spend_hud_spans(
            floor,
            9,
            1,
            SpendLimits::default(),
            &config(),
        ));
        assert!(text.contains("at least $0.02"), "{text}");
    }

    #[test]
    fn hud_omits_token_split_until_tokens_or_token_cap_exist() {
        // Zero tokens, no token cap → cost only (no dangling `0 in / 0 out`).
        let spans = spend_hud_spans(0.0, 0, 0, SpendLimits::default(), &config());
        assert_eq!(spans_text(&spans), "$0.00");

        let capped = SpendLimits {
            max_cost_usd: None,
            max_tokens: Some(1000),
        };
        // A token cap surfaces the split plus the total-vs-cap ceiling.
        let text = spans_text(&spend_hud_spans(0.0, 0, 0, capped, &config()));
        assert!(text.contains("0 in / 0 out"), "split shown: {text}");
        assert!(text.contains("0 / 1000 tok"), "cap ceiling shown: {text}");
    }

    #[test]
    fn hud_compacts_large_token_counts() {
        let spans = spend_hud_spans(0.0123, 27_198, 0, SpendLimits::default(), &config());
        let text = spans_text(&spans);
        assert!(text.contains("27.2k in / 0 out"), "compact split: {text}");

        let limits = SpendLimits {
            max_cost_usd: None,
            max_tokens: Some(50_000),
        };
        let capped = spans_text(&spend_hud_spans(0.0123, 27_198, 0, limits, &config()));
        assert!(
            capped.contains("27.2k / 50k tok"),
            "shows compact cap: {capped}"
        );
    }

    #[test]
    fn hud_with_cost_cap_shows_ceiling_and_gauge() {
        let limits = SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        };
        let spans = spend_hud_spans(0.5, 100, 0, limits, &config());
        let text = spans_text(&spans);
        assert!(text.contains("$0.50 / $1.00"), "ceiling shown: {text}");
        assert!(text.contains('['), "gauge present: {text}");
    }

    #[test]
    fn hud_keeps_sub_cent_cost_cap_visible() {
        let limits = SpendLimits {
            max_cost_usd: Some(0.009),
            max_tokens: None,
        };
        let text = spans_text(&spend_hud_spans(0.0041, 0, 0, limits, &config()));
        assert_eq!(text, "$0.0041 / $0.0090 [####····]");
    }

    #[test]
    fn gauge_color_escalates_with_proximity() {
        let limits = SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        };
        // Well under → green. With zero tokens the cost span leads.
        let config = config();
        let low = spend_hud_spans(0.10, 0, 0, limits, &config);
        assert_eq!(low[0].style.fg, Some(config.palette.success));
        // Approaching → yellow.
        let warn = spend_hud_spans(0.80, 0, 0, limits, &config);
        assert_eq!(warn[0].style.fg, Some(config.palette.warning));
        // About to trip → red.
        let danger = spend_hud_spans(0.95, 0, 0, limits, &config);
        assert_eq!(danger[0].style.fg, Some(config.palette.danger));
    }

    #[test]
    fn gauge_driver_is_the_tighter_dimension() {
        // Tokens are at 95% while cost is at 10%; the gauge should track tokens
        // (red), not cost. The whole cluster shares the one proximity color.
        let limits = SpendLimits {
            max_cost_usd: Some(10.0),
            max_tokens: Some(1000),
        };
        let config = config();
        let spans = spend_hud_spans(1.0, 950, 0, limits, &config);
        assert_eq!(spans[0].style.fg, Some(config.palette.danger));
    }

    #[test]
    fn gauge_bar_fills_proportionally() {
        assert_eq!(gauge_bar(0.0), "[········]");
        assert_eq!(gauge_bar(0.5), "[####····]");
        assert_eq!(gauge_bar(1.0), "[########]");
        // Over-cap clamps to full.
        assert_eq!(gauge_bar(2.0), "[########]");
    }

    #[test]
    fn stop_card_has_raise_stop_review_options() {
        let limits = SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        };
        let card = stop_card_request(spend_stop(1.05), limits);
        assert_eq!(card.request_id, STOP_CARD_REQUEST_ID);
        assert_eq!(card.tool_name, "Spend limit reached");
        assert!(card.action_summary.contains("$1.00"), "ceiling in summary");
        assert!(card.action_summary.contains("$1.05"), "spend in summary");
        let ids: Vec<&str> = card.options.iter().map(|o| o.id.as_str()).collect();
        // Stop is the default; raising is last and names the new cap.
        assert_eq!(ids, vec![STOP_CARD_STOP, STOP_CARD_REVIEW, STOP_CARD_RAISE]);
        assert_eq!(card.options[2].label, "Raise cap to $2.00 & continue");
        // Raise = grant (green), Stop/Review = deny (red) in the modal.
        assert!(!card.options[0].grants);
        assert!(!card.options[1].grants);
        assert!(card.options[2].grants);
    }

    fn spend_stop(spent: f64) -> BudgetCeilingFacts {
        BudgetCeilingFacts {
            kind: Some("llm_cost_usd".to_string()),
            spent_usd: Some(spent),
            ..Default::default()
        }
    }

    /// Raising dollars cannot extend a step or time ceiling, so the card must
    /// not offer it, and must not call that stop a spend limit.
    #[test]
    fn step_ceiling_card_names_steps_and_offers_no_raise() {
        let card = stop_card_request(
            BudgetCeilingFacts {
                kind: Some("max_iterations".to_string()),
                max_iterations: Some(96),
                spent_usd: Some(0.4),
                ..Default::default()
            },
            SpendLimits {
                max_cost_usd: Some(1.0),
                max_tokens: None,
            },
        );
        assert_eq!(
            card.action_summary,
            "Stopped after 96 steps. Say continue to give it more."
        );
        assert_eq!(card.tool_name, "Step limit reached");
        let ids: Vec<&str> = card.options.iter().map(|o| o.id.as_str()).collect();
        assert_eq!(ids, vec![STOP_CARD_STOP, STOP_CARD_REVIEW]);
    }

    #[test]
    fn stop_card_token_cap_summary() {
        let limits = SpendLimits {
            max_cost_usd: None,
            max_tokens: Some(50_000),
        };
        let card = stop_card_request(
            BudgetCeilingFacts {
                kind: Some("llm_tokens".to_string()),
                ..Default::default()
            },
            limits,
        );
        assert_eq!(
            card.action_summary,
            "Stopped at the 50,000-token limit for one message."
        );
    }

    #[test]
    fn snapshot_stop_card_renders_via_approval_modal() {
        use crate::approval::{render, ApprovalState};
        use burin_tui_util::test_backend::terminal;
        let limits = SpendLimits {
            max_cost_usd: Some(1.0),
            max_tokens: None,
        };
        let card = stop_card_request(spend_stop(1.05), limits);
        let state = ApprovalState::new(); // highlight "Raise limit"
        let mut terminal = terminal(64, 16);
        terminal
            .draw(|f| render(f, f.area(), &card, &state, true, &config()))
            .unwrap();
        insta::assert_snapshot!(terminal.backend());
    }
}
