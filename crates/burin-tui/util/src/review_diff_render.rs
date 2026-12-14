//! The shape a change is shown to a reviewer in.
//!
//! `git diff` prints a hunk header and then unlabelled lines, which asks the
//! model to do the `@@ -a,b +c,d @@` arithmetic in its head. It counts removed
//! lines as advancing the new-side counter, and it restarts from the wrong
//! offset after a hunk boundary. The host can do that arithmetic exactly, so it
//! does.
//!
//! Per file, per hunk:
//!
//! - the `@@` header verbatim, because stripping it measurably hurts; it
//!   carries ordering as well as position;
//! - a `__new hunk__` block where every post-image line, context and added
//!   alike, is prefixed with its absolute line number in the file at the
//!   reviewed head;
//! - a `__old hunk__` block for the removed lines, unnumbered, because a line
//!   that no longer exists has no line to comment on.
//!
//! Deliberately NOT here: whole files. The reviewer has a checkout and read
//! tools, and a model that wants a file can open one. Pasting files spends the
//! budget that expansion buys, and long context measurably degrades
//! localization.

use std::fmt::Write as _;

/// One parsed hunk header: `@@ -old_start,old_len +new_start,new_len @@ tail`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HunkHeader {
    pub old_start: usize,
    pub new_start: usize,
}

/// Parse the numbers out of a hunk header. Returns `None` for anything that is
/// not one, so a body line beginning with `@@` cannot be mistaken for a header.
pub fn parse_hunk_header(line: &str) -> Option<HunkHeader> {
    let rest = line.strip_prefix("@@ ")?;
    let (ranges, _) = rest.split_once(" @@")?;
    let mut parts = ranges.split(' ');
    let old = parts.next()?.strip_prefix('-')?;
    let new = parts.next()?.strip_prefix('+')?;
    let start = |spec: &str| -> Option<usize> { spec.split(',').next()?.parse::<usize>().ok() };
    Some(HunkHeader {
        old_start: start(old)?,
        new_start: start(new)?,
    })
}

/// Render one unified diff into the numbered, per-hunk shape.
pub fn render(diff: &str) -> String {
    let mut out = String::new();
    let mut new_line = 0usize;
    let mut old_block: Vec<String> = Vec::new();
    let mut in_hunk = false;

    let flush_old = |out: &mut String, old_block: &mut Vec<String>| {
        if old_block.is_empty() {
            return;
        }
        out.push_str("__old hunk__\n");
        for line in old_block.drain(..) {
            let _ = writeln!(out, "{line}");
        }
    };

    for line in diff.lines() {
        if let Some(header) = parse_hunk_header(line) {
            flush_old(&mut out, &mut old_block);
            let _ = writeln!(out, "\n{line}\n__new hunk__");
            new_line = header.new_start;
            in_hunk = true;
            continue;
        }
        // `diff --git` always starts a new file. The `+++` / `---` file
        // headers do not: inside a hunk the marker column has already shifted
        // the line, so an added `++ foo` arrives as the literal `+++ foo` and
        // a removed `-- foo` as `--- foo`. The receipt's `diff_line_index`
        // uses the same `!in_hunk` rule; numbering and anchoring must agree.
        if line.starts_with("diff --git ") {
            flush_old(&mut out, &mut old_block);
            in_hunk = false;
            let _ = writeln!(out, "{line}");
            continue;
        }
        if !in_hunk
            && (line.starts_with("--- ")
                || line.starts_with("+++ ")
                || line.starts_with("index ")
                || line.starts_with("new file mode")
                || line.starts_with("deleted file mode")
                || line.starts_with("rename ")
                || line.starts_with("similarity index"))
        {
            flush_old(&mut out, &mut old_block);
            let _ = writeln!(out, "{line}");
            continue;
        }
        if !in_hunk {
            let _ = writeln!(out, "{line}");
            continue;
        }
        match line.chars().next() {
            Some('+') => {
                let _ = writeln!(out, "{new_line} +{}", &line[1..]);
                new_line += 1;
            }
            Some('-') => old_block.push(line[1..].to_string()),
            Some(' ') | None => {
                let _ = writeln!(out, "{new_line}  {}", line.get(1..).unwrap_or(""));
                new_line += 1;
            }
            // `\ No newline at end of file` and anything else the format may
            // carry: passed through, and it consumes no new-side line.
            Some(_) => {
                let _ = writeln!(out, "{line}");
            }
        }
    }
    flush_old(&mut out, &mut old_block);
    out
}

#[cfg(test)]
#[path = "review_diff_render_tests.rs"]
mod tests;
