//! How fast the model is answering, worded once for the terminal app and the
//! IDE. Harn measures each model call and reports it as the typed
//! `inference_speed` session update; each host copies that update's fields
//! into [`InferenceSpeedFacts`] and shows the label this module returns.

/// One speed measurement of one model call, in Harn's wire vocabulary.
#[derive(Clone, Debug, PartialEq)]
pub struct InferenceSpeedFacts {
    /// `awaiting_first_token`, `reasoning`, `responding`, `calling_tool` or
    /// `complete`.
    pub phase: String,
    pub is_final: bool,
    pub time_to_first_token_ms: Option<u64>,
    pub output_tokens: u64,
    pub output_tokens_per_second: Option<f64>,
    /// `estimated`, `provider` or `server`.
    pub token_source: String,
}

/// The speed chip's text at each width, and the longer line a tooltip or the
/// session overview shows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InferenceSpeedLabel {
    pub full: String,
    pub compact: String,
    pub detail: String,
}

/// The label for a measurement, or `None` while there is no rate to show:
/// before the first token, and for calls too short to time.
pub fn inference_speed_label(facts: &InferenceSpeedFacts) -> Option<InferenceSpeedLabel> {
    let rate = facts
        .output_tokens_per_second
        .filter(|rate| rate.is_finite() && *rate > 0.0)?;
    // Provider usage can include reasoning absent from the timed stream.
    // Only server timing establishes a rate independently of that estimate.
    let approx = if facts.token_source == "server" {
        ""
    } else {
        "~"
    };
    let count_approx = if matches!(facts.token_source.as_str(), "provider" | "server") {
        ""
    } else {
        "~"
    };
    let rate = format_rate(rate);
    let doing = match facts.phase.as_str() {
        "reasoning" => Some("thinking"),
        "calling_tool" => Some("writing a tool call"),
        _ => None,
    };
    let full = match doing {
        Some(doing) if !facts.is_final => format!("{doing} {approx}{rate} tok/s"),
        _ => format!("{approx}{rate} tok/s"),
    };
    let mut detail = vec![format!("{approx}{rate} tokens/s")];
    if let Some(ms) = facts.time_to_first_token_ms {
        detail.push(format!("first token {}", format_seconds(ms)));
    }
    if facts.output_tokens > 0 {
        detail.push(format!("{count_approx}{} tokens", facts.output_tokens));
    }
    if !facts.is_final {
        detail.push("live estimate".to_owned());
    }
    Some(InferenceSpeedLabel {
        full,
        compact: format!("{approx}{rate}/s"),
        detail: crate::metadata_line::join_metadata(&detail),
    })
}

fn format_rate(rate: f64) -> String {
    if rate < 10.0 {
        format!("{rate:.1}")
    } else {
        format!("{}", rate.round() as u64)
    }
}

fn format_seconds(ms: u64) -> String {
    if ms < 1000 {
        format!("{ms}ms")
    } else {
        format!("{:.1}s", ms as f64 / 1000.0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts(phase: &str, is_final: bool, rate: Option<f64>) -> InferenceSpeedFacts {
        InferenceSpeedFacts {
            phase: phase.to_owned(),
            is_final,
            time_to_first_token_ms: Some(812),
            output_tokens: 431,
            output_tokens_per_second: rate,
            token_source: if is_final { "provider" } else { "estimated" }.to_owned(),
        }
    }

    #[test]
    fn live_estimates_are_marked_and_settled_counts_are_not() {
        let live =
            inference_speed_label(&facts("reasoning", false, Some(141.6))).expect("a live rate");
        assert_eq!(live.full, "thinking ~142 tok/s");
        assert_eq!(live.compact, "~142/s");
        assert_eq!(
            live.detail,
            "~142 tokens/s, first token 812ms, ~431 tokens, live estimate"
        );

        let settled =
            inference_speed_label(&facts("complete", true, Some(7.26))).expect("a settled rate");
        assert_eq!(settled.full, "~7.3 tok/s");
        assert_eq!(
            settled.detail,
            "~7.3 tokens/s, first token 812ms, 431 tokens"
        );
    }

    #[test]
    fn no_rate_shows_nothing_rather_than_zero() {
        for rate in [None, Some(0.0), Some(f64::NAN)] {
            assert_eq!(
                inference_speed_label(&facts("responding", false, rate)),
                None
            );
        }
    }
}
