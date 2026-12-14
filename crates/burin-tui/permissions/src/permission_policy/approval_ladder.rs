// One `--approve` word, two typed fields.
//
// The product exposes a single approval ladder to the operator. Internally the
// ladder is two orthogonal questions, and collapsing them is the mechanism
// behind bc#6524:
//
// - [`ApprovalMode`] selects the RULE SET a run evaluates, i.e. which calls
//   resolve to allow, ask, or deny.
// - [`ApprovalResolver`] selects WHO answers a call that resolved to `ask`.
//
// They are orthogonal. Every pair is meaningful, and neither is a ranking of
// the other: a strict rule set answered by a reviewer is not "weaker" than a
// permissive rule set answered by nobody, it is a different run.
//
// This module owns the whole mapping as one table so a surface cannot invent
// its own spelling or its own pairing. Harn owns what a resolver then DOES
// (`ApprovalResolver` in `harn-vm`, the reviewer, and the floor it cannot
// lift); this table only decides which resolver a run asked for.

/// Who answers a call the rule set resolved to `ask`.
///
/// Deliberately not `Ord`. Ranking resolvers is how "auto-approve" became a
/// stronger form of "ask" instead of a different answerer.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ApprovalResolver {
    /// A person, through the host surface. The only resolver that can refuse
    /// to answer at all: a headless run has no person, so an `ask` is
    /// unanswerable rather than granted.
    #[default]
    Host,
    /// An adversarial LLM reviewer, in place of a person. Its verdict is
    /// fail-closed in Harn: only an explicit approval lifts the refusal.
    AutoReview,
    /// Every `ask` is answered yes without consulting anything. Does NOT lift
    /// the Harn-side floor, which refuses before any resolver is consulted.
    AllowAll,
}

impl ApprovalResolver {
    pub fn as_str(self) -> &'static str {
        match self {
            ApprovalResolver::Host => "host",
            ApprovalResolver::AutoReview => "auto_review",
            ApprovalResolver::AllowAll => "allow_all",
        }
    }
}

/// One rung of the ladder: the pair a single `--approve` word projects to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ApprovalRung {
    /// Canonical spelling, echoed back in receipts and diagnostics.
    pub name: &'static str,
    pub mode: ApprovalMode,
    pub resolver: ApprovalResolver,
    /// Whether choosing this rung is itself the operator authorizing the run
    /// envelope up front.
    ///
    /// Separate from `resolver` on purpose. Run authority asks once, before any
    /// tool runs, whether this prepared run may proceed at all; the resolver
    /// answers a per-tool `ask`. While the two were one value a fail-closed
    /// tool answer refused the entire run before a single tool call.
    pub authorizes_run_envelope: bool,
    /// One line of plain product prose, in the second person, saying what this
    /// rung does to the person choosing it.
    ///
    /// Lives on the row rather than in each surface's help string. Before this
    /// field the terminal app carried its own four-entry prose table, which is
    /// how the reviewer rung and `never` shipped as rungs no interactive user could
    /// reach or read about (bc#8752).
    pub summary: &'static str,
    /// Whether a person can select this rung from an interactive surface.
    ///
    /// Every rung is offerable today. The field exists so a rung that is only
    /// meaningful to a headless operator can be added without a surface
    /// inventing its own filter over `name`.
    pub offer_interactively: bool,
}

/// The complete ladder. Adding a rung means adding a row here and nowhere else.
///
/// The accepted spellings are listed per rung rather than normalized by a
/// fuzzy rule, so a typo is a refusal instead of a silent neighbour.
const LADDER: &[(&[&str], ApprovalRung)] = &[
    (
        &["auto"],
        ApprovalRung {
            name: "auto",
            mode: ApprovalMode::Auto,
            resolver: ApprovalResolver::Host,
            authorizes_run_envelope: true,
            summary: "Run every safe tool without asking. Catastrophic commands are still refused.",
            offer_interactively: true,
        },
    ),
    (
        &["auto-review", "auto_review", "review"],
        ApprovalRung {
            // The interactive default: `auto-edit`'s rule set with a reviewer
            // model answering first. Reads and workspace edits never reach it.
            // A call it will not approve stays an `ask`, and Harn's dispatch
            // then puts it to the host, so on an interactive surface a person
            // decides it rather than the call dying (bc#11259). Headless has
            // nobody behind the reviewer, so there the same refusal ends at
            // `approval_unavailable`.
            name: "auto-review",
            mode: DEFAULT_INTERACTIVE_APPROVAL_MODE,
            resolver: ApprovalResolver::AutoReview,
            authorizes_run_envelope: true,
            summary: "The default. Read and edit this project freely. A reviewer model approves routine commands and asks you about anything it will not approve.",
            offer_interactively: true,
        },
    ),
    (
        &["auto-edit", "auto_edit", "autoedit", "edits"],
        ApprovalRung {
            // Editing this workspace does not ask; commands, network,
            // deletes, moves, and desktop control do, and a person answers
            // every one of them -- so this rung does NOT pre-authorize the run
            // envelope the way `auto` does.
            name: "auto-edit",
            mode: ApprovalMode::AutoEdit,
            resolver: ApprovalResolver::Host,
            authorizes_run_envelope: false,
            summary: "Read and edit this project freely. Ask before commands, network access, deletes, moves and desktop control.",
            offer_interactively: true,
        },
    ),
    (
        &["prompt", "ask", "on-request", "on_request"],
        ApprovalRung {
            name: "prompt",
            mode: ApprovalMode::Prompt,
            resolver: ApprovalResolver::Host,
            authorizes_run_envelope: false,
            summary: "Ask you before each tool runs.",
            offer_interactively: true,
        },
    ),
    (
        &["prompt-writes", "prompt_writes", "writes"],
        ApprovalRung {
            name: "prompt-writes",
            mode: ApprovalMode::PromptWrites,
            resolver: ApprovalResolver::Host,
            authorizes_run_envelope: false,
            summary: "Read freely. Ask before writes, commands and network access.",
            offer_interactively: true,
        },
    ),
    (
        &["never", "yolo", "allow-all", "allow_all", "full-auto", "full_auto"],
        ApprovalRung {
            name: "never",
            mode: ApprovalMode::Auto,
            resolver: ApprovalResolver::AllowAll,
            authorizes_run_envelope: true,
            summary: "Never ask. Every request is granted without review. Catastrophic commands are still refused.",
            offer_interactively: true,
        },
    ),
];

/// Resolve a `--approve` word, or `None` when nothing on the ladder spells it.
///
/// `None` is load-bearing. The previous behaviour funnelled every unrecognized
/// value to `auto` through `ApprovalMode::parse`, so a misspelled strict mode
/// silently produced the most permissive rule set the product has.
pub fn approval_rung(value: &str) -> Option<ApprovalRung> {
    let needle = value.trim().to_ascii_lowercase();
    LADDER
        .iter()
        .find(|(spellings, _)| spellings.contains(&needle.as_str()))
        .map(|(_, rung)| *rung)
}

/// Every canonical rung name, for a usage message.
pub fn approval_rung_names() -> Vec<&'static str> {
    LADDER.iter().map(|(_, rung)| rung.name).collect()
}

/// Resolve a canonical rung name to its row.
///
/// Distinct from [`approval_rung`], which also accepts the aliases. A stored
/// setting or a receipt only ever holds a canonical name, and accepting an
/// alias there would let two spellings of one rung read back differently.
pub fn approval_rung_by_name(name: &str) -> Option<ApprovalRung> {
    LADDER
        .iter()
        .map(|(_, rung)| *rung)
        .find(|rung| rung.name == name)
}

/// The rungs an interactive surface offers, in ladder order.
///
/// The order is the table's: most permissive first, matching how the ladder
/// reads top to bottom. A surface that wants a different order sorts this,
/// rather than listing rungs of its own.
pub fn interactive_approval_rungs() -> Vec<ApprovalRung> {
    LADDER
        .iter()
        .map(|(_, rung)| *rung)
        .filter(|rung| rung.offer_interactively)
        .collect()
}

/// The rung an interactive session starts in when nothing is configured.
///
/// Pairs with [`DEFAULT_INTERACTIVE_APPROVAL_MODE`]. Resolving it through the
/// table rather than restating the row keeps the default a single decision:
/// moving `DEFAULT_INTERACTIVE_APPROVAL_MODE` to a mode no rung carries is a
/// panic here rather than a surface quietly picking a neighbour.
pub fn default_interactive_rung() -> ApprovalRung {
    approval_rung_by_name(DEFAULT_INTERACTIVE_APPROVAL_RUNG)
        .expect("the default interactive rung is on the ladder")
}

/// Canonical name of the rung a fresh interactive session uses.
pub const DEFAULT_INTERACTIVE_APPROVAL_RUNG: &str = "auto-review";

/// Resolve the standing approval rung a session starts in, from what
/// `~/.burin/config.json` holds under `tui.session.approvalRung`.
///
/// Returns the rung plus, when the configured value could not be used, a safe
/// rendering of it. The caller is expected to surface that: a standing choice
/// that silently reverts to the default is exactly the setting a person
/// believes is in force while it is not.
///
/// Only a canonical name is accepted. The file is written by
/// `set_standing_approval_rung`, which always writes one, so an alias here
/// means the file was hand-edited and is better reported than guessed at.
pub fn standing_approval_rung(
    configured: Option<Result<&str, String>>,
) -> (ApprovalRung, Option<String>) {
    match configured {
        None => (default_interactive_rung(), None),
        Some(Err(rendered)) => (default_interactive_rung(), Some(rendered)),
        Some(Ok(name)) => match approval_rung_by_name(name) {
            Some(rung) => (rung, None),
            None => (default_interactive_rung(), Some(name.to_string())),
        },
    }
}

/// Every rung the product spells, with the words that reach it.
///
/// The census the cross-surface vocabulary fixture is held to. `LADDER` is the
/// only place a rung is decided, but a table nothing else can enumerate cannot
/// be checked against another surface: a rung added here and nowhere else would
/// ship as a spelling only Rust knows. This accessor is what makes the fixture
/// comparison exhaustive in both directions rather than a walk of whatever the
/// fixture happens to list.
pub fn approval_ladder_rows() -> Vec<(&'static [&'static str], ApprovalRung)> {
    LADDER
        .iter()
        .map(|(spellings, rung)| (*spellings, *rung))
        .collect()
}

#[cfg(test)]
mod approval_ladder_tests {
    use super::*;

    #[test]
    fn every_spelling_resolves_to_its_declared_pair() {
        for (spellings, expected) in LADDER {
            for spelling in *spellings {
                assert_eq!(
                    approval_rung(spelling),
                    Some(*expected),
                    "{spelling} must reach the {} rung",
                    expected.name
                );
            }
        }
    }

    #[test]
    fn an_unknown_word_is_refused_not_silently_permissive() {
        // The regression this table exists to kill: `--approve promt` used to
        // resolve to `auto`, the most permissive rule set in the product.
        for typo in ["promt", "auto review", "llm-review", "", "on-failure", "untrusted"] {
            assert_eq!(approval_rung(typo), None, "{typo} must not resolve");
        }
    }

    #[test]
    fn auto_review_answers_what_auto_edit_would_ask() {
        // The load-bearing negative. If auto-review ever carried `Auto`, the
        // reviewer would never be consulted, because no call would reach `ask`
        // for it to answer -- and the mode would report itself as working.
        let rung = approval_rung("auto-review").expect("auto-review is on the ladder");
        assert_ne!(rung.mode, ApprovalMode::Auto);
        assert_eq!(rung.mode, DEFAULT_INTERACTIVE_APPROVAL_MODE);
        assert_eq!(rung.resolver, ApprovalResolver::AutoReview);
    }

    #[test]
    fn never_and_auto_differ_in_the_resolver_not_only_the_rule_set() {
        let auto = approval_rung("auto").expect("auto is on the ladder");
        let never = approval_rung("never").expect("never is on the ladder");
        assert_eq!(auto.mode, never.mode);
        assert_ne!(auto.resolver, never.resolver);
    }

    #[test]
    fn interactive_rungs_do_not_authorize_the_run_envelope() {
        for word in ["prompt", "prompt-writes"] {
            assert!(
                !approval_rung(word).expect("on the ladder").authorizes_run_envelope,
                "{word} must still ask the operator for the envelope"
            );
        }
        for word in ["auto", "auto-review", "never"] {
            assert!(
                approval_rung(word).expect("on the ladder").authorizes_run_envelope,
                "{word} is the operator authorizing the envelope up front"
            );
        }
    }

    #[test]
    fn the_default_resolver_is_a_person() {
        assert_eq!(ApprovalResolver::default(), ApprovalResolver::Host);
    }

    #[test]
    fn every_rung_carries_its_own_plain_summary() {
        // The falsifier for bc#8752: a rung with no prose, or prose copied
        // from a neighbour, is a rung a surface cannot offer honestly. The
        // terminal app builds `/approve` help from this column, so an empty or
        // duplicated string ships as a menu entry that explains nothing.
        let mut seen: Vec<&str> = Vec::new();
        for (_, rung) in LADDER {
            assert!(
                !rung.summary.trim().is_empty(),
                "{} needs a summary",
                rung.name
            );
            assert!(
                rung.summary.ends_with('.'),
                "{} summary must be a sentence",
                rung.name
            );
            assert!(
                !seen.contains(&rung.summary),
                "{} repeats another rung's summary",
                rung.name
            );
            seen.push(rung.summary);
        }
    }

    #[test]
    fn the_interactive_default_rung_matches_the_interactive_default_mode() {
        // Two constants naming one decision. If they drift, a fresh session
        // reports one rung in the UI and evaluates another one's rule set.
        // The resolver is the reviewer: a fresh session asks a person only
        // what the reviewer will not approve (bc#11259).
        let rung = default_interactive_rung();
        assert_eq!(rung.mode, DEFAULT_INTERACTIVE_APPROVAL_MODE);
        assert_eq!(rung.resolver, ApprovalResolver::AutoReview);
    }

    #[test]
    fn the_reviewer_and_never_rungs_are_offered_to_a_person() {
        // The whole of bc#8752: both rungs were implemented, and neither was
        // reachable from an interactive surface. This asserts the table says
        // they are offerable, so a surface filtering on it shows them.
        let offered: Vec<&str> = interactive_approval_rungs()
            .into_iter()
            .map(|rung| rung.name)
            .collect();
        for name in ["auto-review", "never"] {
            assert!(offered.contains(&name), "{name} must be offered");
        }
        assert_eq!(offered.len(), LADDER.len());
    }

    #[test]
    fn a_canonical_name_lookup_refuses_an_alias() {
        // A stored setting holds a canonical name. Accepting `yolo` here would
        // let the config file and the UI disagree about which rung is active
        // while both are "correct".
        assert_eq!(approval_rung_by_name("never").map(|r| r.name), Some("never"));
        assert_eq!(approval_rung_by_name("yolo"), None);
        assert_eq!(approval_rung_by_name("auto_edit"), None);
    }
}
