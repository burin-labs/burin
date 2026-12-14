//! `xtask gallery` — render accepted `.snap` scenes to the terminal.
//!
//! Every snapshot test in the workspace captures a `ratatui::TestBackend`
//! buffer into an insta `.snap` file. This command turns that corpus into a
//! browsable visual gallery: a dev can eyeball any TUI layout in a second,
//! without launching the interactive app or writing a throwaway test. Because
//! it reads the accepted `.snap` files directly, it has zero coupling to the
//! render internals and grows automatically with every new snapshot test.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Result};

/// One discovered scene: its friendly name and the `.snap` file behind it.
struct Scene {
    name: String,
    path: PathBuf,
}

pub fn run(root: &Path, name: Option<String>, list: bool, all: bool) -> Result<()> {
    let mut scenes = discover(root);
    scenes.sort_by(|a, b| a.name.cmp(&b.name));

    if scenes.is_empty() {
        bail!("no .snap scenes found under {}", root.display());
    }

    if list || (name.is_none() && !all) {
        println!("{} scenes:\n", scenes.len());
        for scene in &scenes {
            println!("  {}", scene.name);
        }
        println!("\nRender one with: cargo xtask gallery <name-or-substring>");
        return Ok(());
    }

    if all {
        for scene in &scenes {
            render(scene)?;
            println!();
        }
        return Ok(());
    }

    let query = name.expect("name present when not listing/all");
    let matches: Vec<&Scene> = scenes.iter().filter(|s| s.name.contains(&query)).collect();
    match matches.as_slice() {
        [] => bail!("no scene matches `{query}`. List them with `cargo xtask gallery --list`."),
        [one] => render(one),
        many => {
            // Prefer an exact name match when the substring is ambiguous.
            if let Some(exact) = many.iter().find(|s| s.name == query) {
                return render(exact);
            }
            println!("`{query}` is ambiguous ({} matches):\n", many.len());
            for scene in many {
                println!("  {}", scene.name);
            }
            Ok(())
        }
    }
}

/// Walk the workspace for `**/snapshots/*.snap` files.
fn discover(root: &Path) -> Vec<Scene> {
    let mut out = Vec::new();
    collect(root, &mut out);
    out
}

fn collect(dir: &Path, out: &mut Vec<Scene>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let is_dir = entry.file_type().map(|t| t.is_dir()).unwrap_or(false);
        if is_dir {
            // Skip build output; everything else is cheap to walk.
            if path.file_name().is_some_and(|n| n == "target") {
                continue;
            }
            collect(&path, out);
        } else if path.extension().is_some_and(|e| e == "snap") {
            if let Some(name) = scene_name(&path) {
                out.push(Scene { name, path });
            }
        }
    }
}

/// Turn `burin_tui_render__approval__tests__snapshot_approval_modal.snap` into
/// the readable `render/approval/approval_modal`.
fn scene_name(path: &Path) -> Option<String> {
    let stem = path.file_stem()?.to_str()?;
    let cleaned = stem
        .strip_prefix("burin_tui_")
        .unwrap_or(stem)
        .replace("__tests__", "/")
        .replace("__", "/")
        .replace("/snapshot_", "/");
    Some(cleaned)
}

/// Parse a `.snap` file and print its buffer inside a frame.
fn render(scene: &Scene) -> Result<()> {
    let raw = fs::read_to_string(&scene.path)?;
    let rows = parse_buffer(&raw);
    let width = rows.iter().map(|r| r.chars().count()).max().unwrap_or(0);

    println!("{}  ({} x {})", scene.name, width, rows.len());
    println!("┌{}┐", "─".repeat(width));
    for row in &rows {
        let pad = width.saturating_sub(row.chars().count());
        println!("│{row}{}│", " ".repeat(pad));
    }
    println!("└{}┘", "─".repeat(width));
    Ok(())
}

/// Extract the terminal buffer rows from an insta snapshot, dropping the YAML
/// frontmatter and unquoting each captured row.
fn parse_buffer(raw: &str) -> Vec<String> {
    let mut lines = raw.lines().peekable();
    // insta frontmatter is delimited by a leading `---` and a closing `---`.
    if lines.peek() == Some(&"---") {
        lines.next();
        for line in lines.by_ref() {
            if line == "---" {
                break;
            }
        }
    }
    lines.filter(|l| !l.is_empty()).map(unquote_row).collect()
}

/// insta writes each buffer row as a quoted string; strip the quotes and undo
/// the escaping. Non-quoted lines pass through unchanged.
fn unquote_row(line: &str) -> String {
    let trimmed = line.trim_end();
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        trimmed[1..trimmed.len() - 1]
            .replace("\\\"", "\"")
            .replace("\\\\", "\\")
    } else {
        trimmed.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_frontmatter_and_rows() {
        let raw = "---\nsource: x.rs\nexpression: terminal.backend()\n---\n\"ab\"\n\"cd\"\n";
        assert_eq!(parse_buffer(raw), vec!["ab".to_string(), "cd".to_string()]);
    }

    #[test]
    fn unquotes_escaped_characters() {
        assert_eq!(unquote_row("\"a\\\"b\""), "a\"b");
        assert_eq!(unquote_row("\"back\\\\slash\""), "back\\slash");
    }

    #[test]
    fn scene_name_is_readable() {
        let p = Path::new(
            "render/src/snapshots/burin_tui_render__approval__tests__snapshot_approval_modal.snap",
        );
        assert_eq!(
            scene_name(p).as_deref(),
            Some("render/approval/approval_modal")
        );
    }
}
