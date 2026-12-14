//! Machine-readable test-skip markers (zero-skip campaign).
//!
//! When a test cannot run its body because a required, environment-provided
//! input is absent — e.g. the pinned `harn` binary was never fetched into the
//! harn-linked CI lane — it must NOT silently `return` and report a green
//! PASS. A silent early `return` runs nothing yet reports success, so a lane
//! that is meant to exercise those tests goes green while covering nothing (a
//! false green).
//!
//! Instead the skip guard routes through [`emit_test_skip`], which prints ONE
//! stable, greppable marker line on stderr. CI greps for [`TEST_SKIP_MARKER`]
//! and fails the lane on any skip that is not on an explicit allowlist, so a
//! regressed lane turns red instead of masquerading as green.
//!
//! This is the single owner of the marker format. Both the headless
//! env-profile pipeline tests (`burin-tui-headless`) and the app slash-command
//! doctor test (`burin-tui-app`) live in different crates but share this one
//! emitter via `burin-tui-util`, so the format never drifts between them and a
//! new skip guard has one obvious helper to call.
//!
//! NOTE: libtest captures a passing test's stdout/stderr by default, so the
//! marker only reaches the CI log when the test binary runs with
//! `--nocapture` (which the harn-linked lane's test step sets).

/// Stable prefix identifying a machine-readable test-skip marker line. The
/// `Fail on unexpected test skips` gate in `.github/workflows/ci.yml`
/// (`rust-tui-harn-linked`) greps for this exact token.
pub const TEST_SKIP_MARKER: &str = "BURIN_TEST_SKIP";

/// Render the marker line for a skipped test. THE single owner of the marker's
/// shape: [`emit_test_skip`] writes this with its newline in one buffer, and the tests
/// below pin the result against the `grep -oE` pattern the CI gate actually
/// runs. Keep formatting here rather than at a call site, or the contract test
/// stops covering the string that ships.
///
/// - `test_name` is the `#[test]` function name (used for the `name=` field).
/// - `reason` is a short, space-free slug describing why the test skipped; it
///   becomes the `reason=` field the CI gate matches against its allowlist.
///   A slug containing whitespace truncates under the gate's `${marker%% *}`
///   parsing, which is why the tests below reject one.
pub fn format_test_skip(test_name: &str, reason: &str) -> String {
    format!("{TEST_SKIP_MARKER} name={test_name} reason={reason}")
}

/// Emit the shared skip marker on stderr for a test that is declining to run
/// its body because a required environment input is missing.
///
/// The emitted line is `BURIN_TEST_SKIP name=<test_name> reason=<reason>`.
pub fn emit_test_skip(test_name: &str, reason: &str) {
    write_test_skip(&mut std::io::stderr().lock(), test_name, reason)
        .expect("write test skip marker");
}

fn write_test_skip(
    writer: &mut impl std::io::Write,
    test_name: &str,
    reason: &str,
) -> std::io::Result<()> {
    // libtest writes stdout concurrently with this stderr stream. Formatting
    // directly into the writer can split the marker from its newline, letting
    // another test's output become part of the machine-readable reason slug.
    let line = format!("{}\n", format_test_skip(test_name, reason));
    writer.write_all(line.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::path::PathBuf;
    use std::process::{Command, Stdio};

    /// The workflow that consumes the marker. Read at test time so the pattern
    /// has ONE source of truth instead of a third hand-synced copy.
    const GATE_WORKFLOW: &str = ".github/workflows/ci.yml";

    fn repo_root() -> PathBuf {
        // <repo>/crates/burin-tui/util -> <repo>
        PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("..")
            .join("..")
    }

    /// Pull the `grep -oE '<pattern>'` argument out of the CI gate steps.
    ///
    /// One source of truth is one PATTERN, not one consumer. More than one job
    /// may refuse a self-skipped arm, and the hazard they share is the same
    /// one: the emitted marker and the pattern
    /// that reads it drifting apart. So every consumer must spell the pattern
    /// identically, and that is asserted rather than assumed; the question of
    /// "which pattern ships" cannot then arise.
    ///
    /// Deliberately NOT skip-guarded. A missing workflow or a vanished pattern
    /// means the gate can no longer see the marker, which is precisely the
    /// failure this module exists to make loud — a skip here would silently
    /// stop checking the thing that silently stops checking.
    fn ci_gate_pattern() -> String {
        let path = repo_root().join(GATE_WORKFLOW);
        let workflow = std::fs::read_to_string(&path)
            .unwrap_or_else(|e| panic!("cannot read the CI gate workflow at {path:?}: {e}"));

        let mut found: Vec<String> = Vec::new();
        for line in workflow.lines() {
            let Some(rest) = line.split_once("grep -oE ").map(|(_, r)| r) else {
                continue;
            };
            let Some(inner) = rest.strip_prefix('\'').and_then(|r| r.split('\'').next()) else {
                continue;
            };
            if inner.contains(TEST_SKIP_MARKER) {
                found.push(inner.to_string());
            }
        }

        assert!(
            !found.is_empty(),
            "no `grep -oE` over {TEST_SKIP_MARKER} in {GATE_WORKFLOW}: the gate can no longer \
             see the marker, so nothing would refuse a self-skipped arm."
        );
        let mut distinct = found.clone();
        distinct.sort();
        distinct.dedup();
        assert_eq!(
            distinct.len(),
            1,
            "every `grep -oE` over {TEST_SKIP_MARKER} in {GATE_WORKFLOW} must spell the pattern \
             identically, so there is no question which one ships; found {}: {distinct:?}. \
             A second consumer is fine; a second SPELLING is the drift this exists to catch.",
            distinct.len()
        );
        found.remove(0)
    }

    /// Run the real `grep -oE` the workflow runs, over one line of input.
    /// Using grep itself rather than a Rust regex crate keeps the test honest:
    /// no ERE-dialect translation sits between this assertion and CI.
    fn grep_oe(pattern: &str, input: &str) -> Vec<String> {
        let mut child = Command::new("grep")
            .arg("-oE")
            .arg(pattern)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn grep");
        child
            .stdin
            .take()
            .expect("grep stdin")
            .write_all(input.as_bytes())
            .expect("write to grep");
        let out = child.wait_with_output().expect("grep output");
        String::from_utf8(out.stdout)
            .expect("grep output is utf-8")
            .lines()
            .map(str::to_string)
            .collect()
    }

    #[test]
    fn emitted_marker_matches_the_ci_gate_pattern() {
        let pattern = ci_gate_pattern();
        let line = format_test_skip(
            "env_profile_write_persists_native_profile",
            "pinned-harn-not-fetched",
        );

        let matches = grep_oe(&pattern, &line);

        assert_eq!(
            matches,
            vec![line.clone()],
            "the CI gate's pattern ({pattern}) must recover the WHOLE marker line \
             emitted by format_test_skip. Got {matches:?} for {line:?}. A partial \
             match truncates the reason slug the gate compares against its allowlist; \
             no match at all makes the gate pass vacuously on a lane that skipped."
        );
    }

    #[test]
    fn gate_pattern_recovers_the_reason_slug_the_allowlist_compares() {
        // The gate derives the slug with `${marker##*reason=}` then `${marker%% *}`.
        // Model that here so a format change that keeps the line matchable but
        // moves `reason=` still fails.
        let pattern = ci_gate_pattern();
        let line = format_test_skip("some_test", "pinned-harn-not-fetched");
        let matched = grep_oe(&pattern, &line);
        let marker = matched
            .first()
            .expect("pattern must match the emitted line");

        let slug = marker
            .rsplit_once("reason=")
            .map(|(_, r)| r.split(' ').next().unwrap_or(r))
            .expect("marker must carry a reason= field");

        assert_eq!(
            slug, "pinned-harn-not-fetched",
            "the gate's allowlist compares this slug; it must survive the grep intact"
        );
    }

    /// Negative control. Without this the pair above could pass against a
    /// pattern so loose it matches anything, which is its own vacuous green.
    #[test]
    fn drifted_marker_formats_do_not_match() {
        let pattern = ci_gate_pattern();

        for drifted in [
            // renamed fields
            "BURIN_TEST_SKIP test=some_test why=pinned-harn-not-fetched",
            // separator drift
            "BURIN_TEST_SKIP name:some_test reason:pinned-harn-not-fetched",
            // renamed marker token
            "BURIN_SKIPPED_TEST name=some_test reason=pinned-harn-not-fetched",
            // reason field dropped entirely
            "BURIN_TEST_SKIP name=some_test",
        ] {
            assert!(
                grep_oe(&pattern, drifted).is_empty(),
                "the CI gate pattern must NOT match the drifted line {drifted:?}; \
                 a pattern loose enough to match it would make the guard's \
                 allowlist parsing unreliable"
            );
        }
    }

    /// A reason slug with whitespace half-matches: grep stops the `reason=`
    /// capture at the space, so the gate compares a truncated slug against its
    /// allowlist. Pin that so the emitter's "space-free slug" contract is not
    /// merely a doc comment.
    #[test]
    fn whitespace_in_a_reason_slug_truncates_under_the_gate() {
        let pattern = ci_gate_pattern();
        let line = format_test_skip("some_test", "pinned harn not fetched");
        let matched = grep_oe(&pattern, &line);

        assert_eq!(
            matched,
            vec!["BURIN_TEST_SKIP name=some_test reason=pinned".to_string()],
            "a spaced reason slug is silently truncated by the gate's pattern — \
             callers must pass a space-free slug"
        );
    }
    #[test]
    fn concurrent_test_output_cannot_extend_the_reason_slug() {
        struct InterleavedOutput(Vec<u8>);
        impl Write for InterleavedOutput {
            fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
                self.0.extend_from_slice(bytes);
                self.0.extend_from_slice(b"test another_test ... ok\n");
                Ok(bytes.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        for reason in ["os-sandbox-backend-unavailable", "unexpected-skip"] {
            let mut output = InterleavedOutput(Vec::new());
            write_test_skip(&mut output, "some_test", reason).unwrap();
            let captured = String::from_utf8(output.0).unwrap();
            assert_eq!(
                grep_oe(&ci_gate_pattern(), &captured),
                vec![format_test_skip("some_test", reason)],
                "the real CI parser must retain both allowed and unexpected reasons"
            );
        }
    }
}
