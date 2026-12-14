//! One owner for the question "may this process honor a test-only override?".
//!
//! Several security-relevant environment variables exist only so a hermetic
//! test can redirect a durable store away from the developer's real machine:
//! the permission policy and workspace-trust ledger paths, the provider
//! credential store path, and the MCP OAuth client-secret store path. Each one
//! points a security decision at a caller-supplied file, so honoring it in a
//! shipped binary would let any hostile subprocess — or a `.env` a repository
//! carries — re-aim that decision at a file it controls.
//!
//! Before the shared rule each site spelled the rule out for itself, or did not
//! spell it out at all. The rule now lives here, and the Swift owner
//! (`Sources/BurinCore/Platform/TestOnlyOverridePolicy.swift`) states the same
//! two terms in the same order.
//!
//! Deliberately NOT part of the rule: `NODE_ENV`, `VITEST`, `CI`, `TEST`, or any
//! other variable that is not Burin-namespaced. Developer shells and CI images
//! export those routinely, so keying on them would unlock a shipped binary on
//! ambient environment alone. That was the original bug.

/// The one opt-in that unlocks a test-only override in a release build.
pub const BURIN_TESTING_ENV: &str = "BURIN_TESTING";

/// The unlock decision as a pure function of its two inputs.
///
/// This is the form that can be asserted, because the ambient wrapper cannot
/// be: every test binary is a debug build, so `cfg!(debug_assertions)` is
/// always true inside a test and the ambient answer is always `true` there.
/// Passing `debug_build: false` is how a test states a claim about a *release*
/// build without producing one.
pub fn test_only_overrides_allowed_for(debug_build: bool, burin_testing: Option<&str>) -> bool {
    debug_build || burin_testing == Some("1")
}

/// The unlock decision for this process.
pub fn test_only_overrides_allowed() -> bool {
    let testing = std::env::var(BURIN_TESTING_ENV).ok();
    test_only_overrides_allowed_for(cfg!(debug_assertions), testing.as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_release_build_needs_the_explicit_burin_opt_in() {
        assert!(
            !test_only_overrides_allowed_for(false, None),
            "a release build with no opt-in must not honor a test-only override"
        );
        assert!(
            test_only_overrides_allowed_for(false, Some("1")),
            "BURIN_TESTING=1 is the deliberate release-build escape hatch"
        );
    }

    /// The exact-match rule is the point: `BURIN_TESTING` is checked for `"1"`
    /// and nothing else, so a variable that merely *exists* cannot unlock a
    /// release build.
    #[test]
    fn a_release_build_rejects_every_other_spelling_of_the_opt_in() {
        for spelling in ["", "0", "true", "yes", "on", "test", "TRUE", " 1"] {
            assert!(
                !test_only_overrides_allowed_for(false, Some(spelling)),
                "BURIN_TESTING={spelling:?} must not unlock a release build"
            );
        }
    }

    /// The decoy: the values a developer shell or CI image commonly exports are
    /// not inputs to this function at all. Nothing outside the two declared
    /// terms can reach the decision, so a release build seeing `NODE_ENV=test`
    /// and `VITEST=true` still refuses.
    #[test]
    fn ambient_non_burin_variables_are_not_inputs_to_the_decision() {
        let guard = crate::test_env::EnvGuard::new(&["NODE_ENV", "VITEST", "CI", "TEST"]);
        guard.set("NODE_ENV", "test");
        guard.set("VITEST", "true");
        guard.set("CI", "1");
        guard.set("TEST", "1");
        assert!(
            !test_only_overrides_allowed_for(false, None),
            "ambient non-Burin test sentinels must not unlock a release build"
        );
    }

    #[test]
    fn a_debug_build_is_allowed_without_any_opt_in() {
        assert!(test_only_overrides_allowed_for(true, None));
    }

    /// Compiled away in a debug build. In any release-profile test lane this is
    /// the ambient assertion the pure function stands in for.
    #[cfg(not(debug_assertions))]
    #[test]
    fn this_release_process_refuses_test_only_overrides_without_the_opt_in() {
        let guard = crate::test_env::EnvGuard::new(&[BURIN_TESTING_ENV]);
        guard.remove(BURIN_TESTING_ENV);
        assert!(!test_only_overrides_allowed());
    }
}
