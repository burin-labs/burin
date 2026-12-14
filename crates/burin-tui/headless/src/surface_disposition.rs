//! Subcommands the parser accepts that this surface cannot serve.
//!
//! `burin headless` projects one product, and some of that product's verbs are
//! performed by machinery only another projection has: the macOS app's
//! workspace-service daemon and host callbacks, or the eval driver's selector
//! and artifact root. Before this table those verbs still dispatched here and
//! reported success over nothing (bc#7579: `setup` printed `Setup complete`
//! having created nothing, until it became the shared repository scan;
//! `teardown` said no daemon was running and deleted nothing; bc#7578: `eval` failed on a selector no code path supplies).
//!
//! This is the one place that knows which verbs those are. The runner refuses
//! them with a typed failure, each verb's `--help` renders the same reason and
//! the same alternative, and the `help`/`commands` inventory marks them
//! `unserved`, so the three readings cannot drift apart.

use serde_json::json;

use crate::command_error::CommandError;
use crate::exit;

/// The machine-readable kind on a refusal, so a caller can tell "this surface
/// does not do that" from a usage error or a failed attempt.
pub const REFUSAL_KIND: &str = "unserved_on_surface";

/// One verb this surface accepts but does not perform.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UnservedSubcommand {
    pub name: &'static str,
    /// Why not, in terms of what is missing here rather than what is wrong.
    pub reason: &'static str,
    /// What performs the verb, phrased as the thing to run or open.
    pub instead: &'static str,
}

pub const UNSERVED: &[UnservedSubcommand] = &[
    UnservedSubcommand {
        name: "eval",
        reason: "The eval pipeline needs a fixture selector, a Harn binary path, and a writable \
                 artifact root, and this surface supplies none of them, so every run stopped at \
                 `No eval selector was provided.`",
        instead: "./scripts/run-eval.sh <scenario> --model <model>",
    },
    UnservedSubcommand {
        name: "teardown",
        reason: "The workspace-service daemon teardown stops exists only in the macOS app, and \
                 removing generated project state is not implemented on this surface; it used to \
                 report that no daemon was running and delete nothing.",
        instead: "Burin for macOS; to drop generated state by hand, delete `<project>/.burin` \
                  and `<project>/.harn`",
    },
];

/// The row for `name`, if this surface does not serve it.
pub fn unserved(name: &str) -> Option<&'static UnservedSubcommand> {
    UNSERVED.iter().find(|entry| entry.name == name)
}

/// The `--help` body for an unserved verb: the same words the refusal uses.
pub fn unserved_long_about(name: &str) -> String {
    let entry = unserved(name)
        .unwrap_or_else(|| panic!("`{name}` is not in surface_disposition::UNSERVED"));
    format!(
        "Not available on this surface. {}\n\nInstead: {}",
        entry.reason, entry.instead
    )
}

/// The typed refusal the runner returns instead of dispatching.
///
/// Exit code `USAGE`: the invocation asked this surface for something it does
/// not do, the same class as an unknown flag, and distinct from an attempt that
/// ran and failed.
pub fn refusal(entry: &UnservedSubcommand) -> CommandError {
    CommandError::new(
        exit::USAGE,
        json!({
            "ok": false,
            "kind": REFUSAL_KIND,
            "subcommand": entry.name,
            "error": format!(
                "`burin headless {}` is not available on this surface. {} Instead: {}",
                entry.name, entry.reason, entry.instead
            ),
            "reason": entry.reason,
            "instead": entry.instead,
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli::{ImplStatus, SUBCOMMANDS};

    /// The inventory and this table must name the same verbs, or `commands`
    /// would list a verb as served that the runner refuses (or the reverse).
    #[test]
    fn the_inventory_and_the_disposition_table_agree_on_what_is_unserved() {
        let mut from_inventory: Vec<&str> = SUBCOMMANDS
            .iter()
            .filter(|entry| entry.status == ImplStatus::Unserved)
            .map(|entry| entry.name)
            .collect();
        let mut from_table: Vec<&str> = UNSERVED.iter().map(|entry| entry.name).collect();
        from_inventory.sort_unstable();
        from_table.sort_unstable();
        assert_eq!(from_inventory, from_table);
        assert!(!from_table.is_empty());
    }

    #[test]
    fn a_refusal_is_typed_names_the_verb_and_offers_the_alternative() {
        let entry = unserved("teardown").unwrap();
        let error = refusal(entry);
        assert_eq!(error.exit_code, exit::USAGE);
        assert_eq!(error.value["ok"], false);
        assert_eq!(error.value["kind"], REFUSAL_KIND);
        assert_eq!(error.value["subcommand"], "teardown");
        let message = error.to_string();
        assert!(
            message.contains("not available on this surface"),
            "{message}"
        );
        assert!(message.contains("Burin for macOS"), "{message}");
    }

    #[test]
    fn help_and_refusal_share_one_wording() {
        for entry in UNSERVED {
            let help = unserved_long_about(entry.name);
            assert!(help.starts_with("Not available on this surface."), "{help}");
            assert!(help.contains(entry.reason));
            assert!(help.contains(entry.instead));
            let error = refusal(entry).to_string();
            assert!(error.contains(entry.reason));
            assert!(error.contains(entry.instead));
        }
    }
}
