//! The TUI's transcript-compaction notice, and the one reading of its
//! generated fields that builds against two Harn revisions at once.

use burin_tui_protocol::ACPTranscriptCompactedUpdateMetaHarn;

use super::App;

/// Announce a Harn transcript compaction on the timeline (burin#6265).
///
/// Automatic compaction arrives unprompted and silently replaces earlier turns
/// with a summary, so a user who is not told keeps referring to detail the
/// model can no longer see. The IDE already renders this as a card
/// (`TranscriptCompactionView`); this is the TUI's line-oriented projection of
/// the same Harn-owned facts, read off the same generated payload.
pub(super) fn apply_transcript_compacted_notice(
    app: &mut App,
    compacted: &ACPTranscriptCompactedUpdateMetaHarn,
) {
    app.timeline.push_notice(transcript_compacted_notice(
        &compacted.mode,
        &compacted.strategy,
        compacted.engine_strategy.optional(),
        compacted.archived_messages.optional(),
        compacted.estimated_tokens_before.optional(),
        compacted.estimated_tokens_after.optional(),
    ));
}

/// One reading of a generated field whose Harn revision may declare it
/// required or optional.
///
/// `main` has to compile against the pinned runtime AND against the candidate
/// the repin rehearsal builds, because the rehearsal proves a candidate against
/// `main` rather than against a branch that has already adapted to it. The
/// 0.10.141 candidate makes `engineStrategy`, `archivedMessages`,
/// `estimatedTokensBefore` and `estimatedTokensAfter` required where the
/// 0.10.140 pin has them optional, so the call site cannot name either shape
/// and still build on both (bc#9073).
///
/// Reading them through this trait leaves one shape at the call site. A
/// required field is always present; an optional one answers what it holds.
/// The generated bindings stay authoritative and untouched.
trait OptionalField {
    type Value;

    fn optional(&self) -> Option<Self::Value>;
}

// Exactly half of these four impls are dead on any given pin, and which half
// is the difference being absorbed. Named here so a future reader does not
// delete the "unused" pair and red the other pin.
#[allow(dead_code)]
impl OptionalField for String {
    type Value = String;

    fn optional(&self) -> Option<String> {
        Some(self.clone())
    }
}

#[allow(dead_code)]
impl OptionalField for Option<String> {
    type Value = String;

    fn optional(&self) -> Option<String> {
        self.clone()
    }
}

#[allow(dead_code)]
impl OptionalField for u64 {
    type Value = u64;

    fn optional(&self) -> Option<u64> {
        Some(*self)
    }
}

#[allow(dead_code)]
impl OptionalField for Option<u64> {
    type Value = u64;

    fn optional(&self) -> Option<u64> {
        *self
    }
}

/// The notice's whole text, from values already read through `OptionalField`.
///
/// Separate from the call site so the wording has one owner and can be
/// exercised for both field shapes, which no single pin's generated struct can
/// express on its own.
///
/// The engine strategy is what actually ran. When it is not the one asked for
/// (a summarized compaction served by masking, or the reverse), say so: that
/// divergence is what decides how much of the earlier context survived.
fn transcript_compacted_notice(
    mode: &str,
    strategy: &str,
    engine_strategy: Option<String>,
    archived_messages: Option<u64>,
    estimated_tokens_before: Option<u64>,
    estimated_tokens_after: Option<u64>,
) -> String {
    let applied = engine_strategy
        .as_deref()
        .filter(|engine| *engine != strategy);
    let mut notice = match applied {
        Some(applied) => {
            burin_tui_util::localized_format!(
                "Transcript compacted ({mode}, requested {strategy}, applied {applied}).",
                applied = applied,
                mode = mode,
                strategy = strategy
            )
        }
        None => burin_tui_util::localized_format!(
            "Transcript compacted ({mode}, strategy {strategy}).",
            mode = mode,
            strategy = strategy
        ),
    };
    if let Some(archived) = archived_messages {
        notice.push_str(&format!(" {archived} earlier messages archived."));
    }
    if let (Some(before), Some(after)) = (estimated_tokens_before, estimated_tokens_after) {
        notice.push_str(&format!(" Estimated tokens {before} -> {after}."));
    }
    notice.push_str(" The model now sees a summary in place of those turns.");
    notice
}

#[cfg(test)]
mod transcript_compaction_notice_tests {
    use super::{transcript_compacted_notice, OptionalField};

    /// The whole point of the trait: a pin that declares these fields required
    /// and a pin that declares them optional-and-present must produce the same
    /// notice. No single pin's generated struct can hold both shapes, so the
    /// shapes are exercised directly here.
    #[test]
    fn a_required_field_and_a_present_optional_field_read_the_same() {
        let required_engine: String = "masking".to_string();
        let optional_engine: Option<String> = Some("masking".to_string());
        assert_eq!(required_engine.optional(), optional_engine.optional());

        let required_count: u64 = 12;
        let optional_count: Option<u64> = Some(12);
        assert_eq!(required_count.optional(), optional_count.optional());

        let from_required = transcript_compacted_notice(
            "automatic",
            "summarize",
            required_engine.optional(),
            required_count.optional(),
            2_000u64.optional(),
            400u64.optional(),
        );
        let from_optional = transcript_compacted_notice(
            "automatic",
            "summarize",
            optional_engine.optional(),
            optional_count.optional(),
            Some(2_000u64).optional(),
            Some(400u64).optional(),
        );
        assert_eq!(from_required, from_optional);
        assert_eq!(
            from_required,
            concat!(
                "Transcript compacted (automatic, requested summarize, applied masking). ",
                "12 earlier messages archived. Estimated tokens 2000 -> 400. ",
                "The model now sees a summary in place of those turns."
            )
        );
    }

    /// An absent optional still reads absent, so the pin that has these fields
    /// optional keeps dropping the clauses it has nothing to say about. This is
    /// the half of the contract the required shape cannot express.
    #[test]
    fn an_absent_optional_field_drops_its_clause() {
        let absent_engine: Option<String> = None;
        let absent_count: Option<u64> = None;
        assert_eq!(absent_engine.optional(), None);
        assert_eq!(absent_count.optional(), None);

        let notice = transcript_compacted_notice(
            "automatic",
            "summarize",
            absent_engine.optional(),
            absent_count.optional(),
            absent_count.optional(),
            absent_count.optional(),
        );
        assert_eq!(
            notice,
            concat!(
                "Transcript compacted (automatic, strategy summarize). ",
                "The model now sees a summary in place of those turns."
            )
        );
    }

    /// An engine strategy equal to the requested one is not a divergence, so
    /// the notice must not report it as one under either shape.
    #[test]
    fn an_engine_strategy_matching_the_request_is_not_reported_as_applied() {
        let required_engine: String = "summarize".to_string();
        let optional_engine: Option<String> = Some("summarize".to_string());
        for engine in [required_engine.optional(), optional_engine.optional()] {
            let notice =
                transcript_compacted_notice("automatic", "summarize", engine, None, None, None);
            assert_eq!(
                notice,
                concat!(
                    "Transcript compacted (automatic, strategy summarize). ",
                    "The model now sees a summary in place of those turns."
                )
            );
        }
    }

    /// One token estimate without the other says nothing, so neither pin
    /// renders half a range.
    #[test]
    fn one_token_estimate_without_the_other_renders_no_range() {
        let notice = transcript_compacted_notice(
            "automatic",
            "summarize",
            None,
            None,
            Some(2_000u64).optional(),
            None,
        );
        assert!(!notice.contains("Estimated tokens"), "notice: {notice}");
    }
}
