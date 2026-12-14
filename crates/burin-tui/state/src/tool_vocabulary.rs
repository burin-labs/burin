//! Transcript wording projected from Burin's shared tool registry.

use crate::density::TranscriptDensity;
use crate::ToolAuthorization;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ToolVerb {
    pub present: &'static str,
    pub past: &'static str,
    pub noun: &'static str,
    pub plural: &'static str,
    pub phrase: &'static str,
}

include!("tool_vocabulary_generated.rs");

fn segments(name: &str) -> Vec<String> {
    name.to_ascii_lowercase()
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|segment| !segment.is_empty())
        .map(str::to_string)
        .collect()
}

fn exact_verb(name: &str) -> Option<ToolVerb> {
    CANONICAL
        .iter()
        .find(|(key, _)| *key == name)
        .map(|(_, word)| *word)
}

/// These guesses are display-only. They never classify a tool for authorization.
pub fn tool_verb(name: &str) -> Option<ToolVerb> {
    let parts = segments(name);
    let normalized = parts.join("_");
    if let Some(word) = exact_verb(&normalized) {
        return Some(word);
    }
    if let Some(word) = PRESENTATION_ALIASES
        .iter()
        .find(|(alias, _)| *alias == normalized)
        .and_then(|(_, canonical)| exact_verb(canonical))
    {
        return Some(word);
    }
    // A namespaced export retains the words of the tool it wraps.
    if let Some((_, word)) = CANONICAL.iter().find(|(key, _)| {
        normalized
            .strip_suffix(*key)
            .is_some_and(|prefix| prefix.ends_with('_'))
    }) {
        return Some(*word);
    }
    if let Some(word) = PRESENTATION_ALIASES
        .iter()
        .find(|(key, _)| {
            normalized
                .strip_suffix(*key)
                .is_some_and(|prefix| prefix.ends_with('_'))
        })
        .and_then(|(_, canonical)| exact_verb(canonical))
    {
        return Some(word);
    }
    ROOTS
        .iter()
        .find(|(roots, _)| {
            roots
                .iter()
                .any(|root| parts.iter().any(|part| part == root))
        })
        .map(|(_, word)| *word)
}

pub fn humanize(name: &str) -> String {
    let parts = segments(name);
    if parts.is_empty() {
        return name.trim().to_string();
    }
    let mut out = parts.join(" ");
    if let Some(first) = out.get_mut(0..1) {
        first.make_ascii_uppercase();
    }
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionOutcome {
    InFlight,
    Succeeded,
    Failed,
    Interrupted,
}

pub fn action_label(name: &str, outcome: ActionOutcome) -> String {
    let verb = tool_verb(name);
    let noun = || verb.map_or_else(|| humanize(name), |verb| verb.noun.to_string());
    match outcome {
        ActionOutcome::InFlight => verb.map_or_else(|| humanize(name), |verb| verb.present.into()),
        ActionOutcome::Succeeded => verb.map_or_else(|| humanize(name), |verb| verb.past.into()),
        ActionOutcome::Failed => format!("{} failed", noun()),
        ActionOutcome::Interrupted => format!("{} stopped", noun()),
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GroupPhrase {
    pub label: String,
    pub count_clause: String,
}

pub fn group_phrase(
    name: &str,
    outcome: ActionOutcome,
    count: usize,
    localize: impl Fn(&str) -> String,
) -> GroupPhrase {
    let subject = localize(plural_subject(name));
    let separator = if matches!(outcome, ActionOutcome::Failed | ActionOutcome::Interrupted) {
        ","
    } else {
        ""
    };
    GroupPhrase {
        label: localize(&action_label(name, outcome)),
        count_clause: format!("{separator} {count} {subject}"),
    }
}

pub fn plural_subject(name: &str) -> &'static str {
    tool_verb(name).map_or("calls", |verb| verb.plural)
}

pub fn activity_phrase(name: &str) -> String {
    tool_verb(name).map_or_else(|| humanize(name), |verb| verb.phrase.to_string())
}

pub fn authorization_marker(
    authorization: ToolAuthorization,
    density: TranscriptDensity,
) -> Option<&'static str> {
    match authorization {
        ToolAuthorization::AskedAndApproved => Some("you approved this"),
        ToolAuthorization::StandingRule => density
            .forces_tool_detail()
            .then_some("allowed by your standing rule"),
    }
}

pub fn group_authorization_marker(
    authorizations: impl IntoIterator<Item = Option<ToolAuthorization>>,
    density: TranscriptDensity,
) -> Option<&'static str> {
    let mut marked = 0usize;
    let mut total = 0usize;
    let mut words = None;
    for authorization in authorizations {
        total += 1;
        if let Some(marker) = authorization.and_then(|a| authorization_marker(a, density)) {
            marked += 1;
            match words {
                None => words = Some(marker),
                Some(existing) if existing != marker => words = Some("you allowed these"),
                Some(_) => {}
            }
        }
    }
    match marked {
        0 => None,
        n if n == total => words,
        _ => Some("you approved some of these"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_tool_identifier_reaches_the_progress_line_wearing_its_separators() {
        for name in [
            "wait_command",
            "run_command",
            "read_command_output",
            "get_file_outline",
            "book_test_flight",
            "mcp__linear__create_issue",
            "some.weird-tool_name",
        ] {
            let phrase = activity_phrase(name);
            assert!(
                !phrase.contains('_') && !phrase.contains("__"),
                "{name} rendered as {phrase:?}"
            );
            assert!(
                phrase
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_uppercase()),
                "{name} rendered as {phrase:?}"
            );
        }
    }

    #[test]
    fn waiting_for_a_command_is_not_reported_as_running_one() {
        assert_eq!(activity_phrase("wait_command"), "Waiting for a command");
        assert_eq!(
            action_label("wait_command", ActionOutcome::InFlight),
            "Waiting"
        );
        assert_eq!(activity_phrase("run_command"), "Running a command");
        assert_eq!(
            action_label("run_command", ActionOutcome::InFlight),
            "Running"
        );
    }

    #[test]
    fn a_namespaced_re_export_resolves_like_the_tool_it_wraps() {
        assert_eq!(
            action_label("mcp__host__wait_command", ActionOutcome::InFlight),
            "Waiting"
        );
        assert_eq!(action_label("fs.read", ActionOutcome::Succeeded), "Read");
        assert_eq!(
            activity_phrase("mcp__host__read_command_output"),
            "Reading command output"
        );
    }

    #[test]
    fn an_unknown_tool_is_humanized_rather_than_shown_raw() {
        assert_eq!(
            action_label("book_test_flight", ActionOutcome::InFlight),
            "Book test flight"
        );
        assert_eq!(plural_subject("book_test_flight"), "calls");
    }

    #[test]
    fn a_segment_root_does_not_match_a_substring() {
        assert_eq!(tool_verb("frobnicate"), None);
    }

    #[test]
    fn a_folded_run_names_what_it_folded() {
        assert_eq!(plural_subject("read_file"), "files");
        assert_eq!(plural_subject("run_command"), "commands");
    }
}
