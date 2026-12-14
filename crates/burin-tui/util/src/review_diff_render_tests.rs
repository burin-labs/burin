use super::*;

const DIFF: &str = "\
diff --git a/src/lib.rs b/src/lib.rs
index 1111111..2222222 100644
--- a/src/lib.rs
+++ b/src/lib.rs
@@ -10,6 +10,7 @@ fn open(path: &str) -> Result<File> {
     let file = File::open(path)?;
-    let lock = lock_for(path);
+    let lock = lock_for(path);
+    let guard = lock.acquire();
     Ok(file)
 }
";

#[test]
fn hunk_headers_parse_and_anything_else_does_not() {
    assert_eq!(
        parse_hunk_header("@@ -10,6 +12,7 @@ fn open()"),
        Some(HunkHeader {
            old_start: 10,
            new_start: 12
        })
    );
    // A single-line range omits the count.
    assert_eq!(
        parse_hunk_header("@@ -1 +1 @@"),
        Some(HunkHeader {
            old_start: 1,
            new_start: 1
        })
    );
    // A body line that happens to begin with @@ is not a header.
    assert_eq!(parse_hunk_header("+@@ not a header"), None);
    assert_eq!(parse_hunk_header("@@ garbage @@"), None);
}

#[test]
fn every_new_side_line_carries_its_own_file_line_number() {
    let out = render(DIFF);
    // The context line the hunk opens on sits at the header's new start.
    assert!(
        out.contains("10      let file = File::open(path)?;"),
        "{out}"
    );
    // An added line advances the counter.
    assert!(out.contains("11 +    let lock = lock_for(path);"), "{out}");
    assert!(out.contains("12 +    let guard = lock.acquire();"), "{out}");
    // And the context after the additions continues from there.
    assert!(out.contains("13      Ok(file)"), "{out}");
}

#[test]
fn a_removed_line_does_not_advance_the_new_side_counter() {
    // The defect this whole shape exists to remove. `-    let lock = ...` sits
    // between two new-side lines; counting it would push every later line one
    // number too far, and a finding on the last line would land on the wrong
    // one.
    let out = render(DIFF);
    assert!(out.contains("__old hunk__"), "{out}");
    assert!(out.contains("    let lock = lock_for(path);"), "{out}");
    // The old block is unnumbered: a line that no longer exists has no line to
    // comment on.
    assert!(!out.contains("11     let lock = lock_for(path);"), "{out}");
    assert!(out.contains("13      Ok(file)"), "{out}");
}

#[test]
fn the_hunk_header_survives_verbatim() {
    // Stripping the header measurably hurts: it carries ordering as well as
    // position.
    let out = render(DIFF);
    assert!(
        out.contains("@@ -10,6 +10,7 @@ fn open(path: &str) -> Result<File> {"),
        "{out}"
    );
}

#[test]
fn file_headers_are_passed_through_and_reset_the_counter() {
    let two_files = "\
diff --git a/a.rs b/a.rs
@@ -1,1 +5,1 @@
+first
diff --git a/b.rs b/b.rs
@@ -1,1 +9,1 @@
+second
";
    let out = render(two_files);
    assert!(out.contains("diff --git a/a.rs b/a.rs"), "{out}");
    assert!(out.contains("5 +first"), "{out}");
    // The second file restarts from its own header rather than continuing the
    // first file's count.
    assert!(out.contains("9 +second"), "{out}");
}

#[test]
fn a_no_newline_marker_consumes_no_line() {
    let diff = "\
diff --git a/a.rs b/a.rs
@@ -1,1 +1,2 @@
+one
\\ No newline at end of file
+two
";
    let out = render(diff);
    assert!(out.contains("1 +one"), "{out}");
    assert!(out.contains("2 +two"), "{out}");
}

#[test]
fn an_empty_diff_renders_to_nothing() {
    assert_eq!(render(""), "");
}

#[test]
fn a_body_line_that_looks_like_a_file_header_stays_numbered() {
    // Unified-diff body: an added `++ foo` is the literal line `+++ foo`.
    // Treating that as a `+++ b/path` header would drop the number and
    // clear `in_hunk`, so every later line in the hunk would lose its
    // anchor too.
    let diff = "\
diff --git a/x b/x
--- a/x
+++ b/x
@@ -1,1 +1,2 @@
+ok
+++ foo
";
    let out = render(diff);
    assert!(out.contains("1 +ok"), "{out}");
    // Marker `+` plus source `++ foo` prints as `+++ foo`, same as the raw
    // body line, now with a new-side number.
    assert!(out.contains("2 +++ foo"), "{out}");
    // File headers still pass through when they are actually headers.
    assert!(out.contains("+++ b/x"), "{out}");
}

#[test]
fn a_removed_line_that_looks_like_an_old_file_header_stays_in_the_old_block() {
    let diff = "\
diff --git a/x b/x
--- a/x
+++ b/x
@@ -1,2 +1,1 @@
--- bar
+ok
";
    let out = render(diff);
    assert!(out.contains("__old hunk__"), "{out}");
    assert!(out.contains("-- bar"), "{out}");
    assert!(out.contains("1 +ok"), "{out}");
}
