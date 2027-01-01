//! Which transcript notices are worth a row, decided by type rather than prose.
//!
//! A warning is hidden here only because a typed row says so. The alternative —
//! matching the notice text — fails the moment Harn rewords a diagnostic, and
//! Harn owns that wording. Every notice already carries Harn's structured
//! `code` field for exactly this reason, so the classification reads the code
//! and never the message.
//!
//! A Harn code can only ever be *demoted* here. A code nobody has classified
//! renders, so the worst outcome of a missing row is noise rather than a
//! warning that silently disappeared. Absence must not read as "safe to hide".
//! Burin-owned codes may also be promoted, because there Burin is the emitter
//! and the promotion is a statement about its own output.
//!
//! The tables themselves live in `spec/transcript-density.json` and arrive here
//! through `transcript_density_generated.rs`, the same projection the IDE reads,
//! so a code hidden in the terminal is hidden in the desktop app for the same
//! recorded reason. Edit the spec, then `pnpm run codegen:transcript-density`.

use crate::timeline::{Notice, NoticeLevel};
use crate::transcript_density_generated::{DEMOTED_CODES, PROMOTABLE_PREFIX, PROMOTED_CODES};
use crate::TranscriptDensity;

pub use crate::transcript_density_generated::{
    BURIN_APPROVAL_CODE, BURIN_FIRST_RUN_CODE, BURIN_GOAL_OUTCOME_CODE, BURIN_REFERENCE_CODE,
    BURIN_REVIEW_DETAIL_CODE, BURIN_STEER_ACCEPTED_CODE, BURIN_TURN_CANCELLED_CODE,
};

/// How much a notice matters to the person reading the transcript.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum NoticeClass {
    /// The reader can and should do something about it. Never hidden, at any
    /// density.
    Actionable,
    /// True and worth knowing, but it asks nothing of the reader.
    Informational,
    /// Host or protocol bookkeeping: expected conditions, verbatim tool-side
    /// prose, handshake accounting.
    Diagnostic,
}

/// Classify one notice.
///
/// Order matters. A hard failure is `Actionable` whatever its code says, so a
/// future registry row can never hide a real error by accident.
pub fn classify(notice: &Notice) -> NoticeClass {
    if notice.level == NoticeLevel::Error {
        return NoticeClass::Actionable;
    }
    let Some(code) = notice.code.as_deref() else {
        return NoticeClass::Informational;
    };
    // The prefix is checked here, not only in a test, so a promotion that is
    // not Burin's to make is inert rather than merely discouraged.
    if let Some((_, class, _)) = PROMOTED_CODES
        .iter()
        .find(|(candidate, _, _)| *candidate == code && candidate.starts_with(PROMOTABLE_PREFIX))
    {
        return *class;
    }
    DEMOTED_CODES
        .iter()
        .find(|(candidate, _, _)| *candidate == code)
        .map(|(_, class, _)| *class)
        .unwrap_or(NoticeClass::Informational)
}

impl NoticeClass {
    /// True when a notice of this class earns a transcript row at `density`.
    pub fn is_visible_at(self, density: TranscriptDensity) -> bool {
        match self {
            NoticeClass::Actionable => true,
            NoticeClass::Informational => density > TranscriptDensity::Minimal,
            NoticeClass::Diagnostic => density >= TranscriptDensity::Full,
        }
    }
}

/// True when `notice` earns a transcript row at `density`.
pub fn notice_visible_at(notice: &Notice, density: TranscriptDensity) -> bool {
    classify(notice).is_visible_at(density)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn coded(code: &str) -> Notice {
        Notice {
            text: "anything at all".to_string(),
            level: NoticeLevel::Info,
            code: Some(code.to_string()),
        }
    }

    #[test]
    fn an_unregistered_code_renders_so_absence_never_reads_as_hidden() {
        let notice = coded("HARN-NEW-0001");
        assert_eq!(classify(&notice), NoticeClass::Informational);
        assert!(notice_visible_at(&notice, TranscriptDensity::Standard));
        assert!(notice_visible_at(&notice, TranscriptDensity::Full));
    }

    #[test]
    fn an_error_is_actionable_even_when_its_code_is_demoted() {
        let notice = Notice {
            text: "capability handshake failed".to_string(),
            level: NoticeLevel::Error,
            code: Some("HARN-CAP-008".to_string()),
        };
        assert_eq!(classify(&notice), NoticeClass::Actionable);
        for density in TranscriptDensity::ALL {
            assert!(
                notice_visible_at(&notice, density),
                "an error must never be hidden at {density:?}"
            );
        }
    }

    #[test]
    fn the_handshake_census_is_diagnostic_and_returns_at_full() {
        let notice = coded("HARN-CAP-008");
        assert_eq!(classify(&notice), NoticeClass::Diagnostic);
        assert!(!notice_visible_at(&notice, TranscriptDensity::Minimal));
        assert!(!notice_visible_at(&notice, TranscriptDensity::Standard));
        assert!(
            notice_visible_at(&notice, TranscriptDensity::Full),
            "full is an audit view; nothing is discarded there"
        );
    }

    #[test]
    fn reviewer_detail_prose_leaves_the_primary_transcript_but_survives() {
        let notice = coded(BURIN_REVIEW_DETAIL_CODE);
        assert_eq!(classify(&notice), NoticeClass::Diagnostic);
        assert!(!notice_visible_at(&notice, TranscriptDensity::Standard));
        assert!(notice_visible_at(&notice, TranscriptDensity::Full));
    }

    #[test]
    fn an_uncoded_info_notice_is_informational_not_diagnostic() {
        // Uncoded info notices are the TUI's own slash-command confirmations.
        // The user asked for those, so they must not fall into the bookkeeping
        // bucket just because they carry no Harn code.
        let notice = Notice {
            text: "Copied 3 code blocks.".to_string(),
            level: NoticeLevel::Info,
            code: None,
        };
        assert_eq!(classify(&notice), NoticeClass::Informational);
        assert!(notice_visible_at(&notice, TranscriptDensity::Standard));
    }

    #[test]
    fn the_demotion_table_can_only_hide() {
        for (code, class, why) in DEMOTED_CODES {
            assert_ne!(
                *class,
                NoticeClass::Actionable,
                "{code} promotes rather than demotes; this table may only hide"
            );
            assert!(
                !why.trim().is_empty(),
                "{code} must record why it is hidden"
            );
        }
    }

    #[test]
    fn only_burin_owned_codes_may_be_promoted() {
        // Promoting a Harn code would pin Burin's rendering to a vocabulary
        // Harn is free to reword, which is the failure this whole module exists
        // to prevent.
        for (code, class, why) in PROMOTED_CODES {
            assert!(
                code.starts_with(PROMOTABLE_PREFIX),
                "{code} is not Burin-owned and must not be promoted"
            );
            assert_eq!(*class, NoticeClass::Actionable);
            assert!(!why.trim().is_empty(), "{code} must record why it outranks");
        }
    }

    #[test]
    fn a_promoted_code_survives_the_quietest_density() {
        assert!(!PROMOTED_CODES.is_empty());
        for (code, _, _) in PROMOTED_CODES {
            let notice = coded(code);
            assert_eq!(classify(&notice), NoticeClass::Actionable);
            assert!(
                notice_visible_at(&notice, TranscriptDensity::Minimal),
                "{code} must be visible even at the quietest density"
            );
        }
    }

    #[test]
    fn no_code_appears_in_both_tables() {
        for (demoted, _, _) in DEMOTED_CODES {
            assert!(
                !PROMOTED_CODES
                    .iter()
                    .any(|(promoted, _, _)| promoted == demoted),
                "{demoted} is both promoted and demoted; the resolution order \
                 would silently pick one"
            );
        }
    }
}
