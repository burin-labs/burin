//! Dynamic slash commands contributed by installed extensions.
//!
//! The static [`crate::registry::COMMANDS`] table is compile-time; extensions
//! add commands at runtime. This module loads `editor.slashCommand` (and
//! `editor.command`) contributions from `~/.burin/extensions/<id>/manifest.json`
//! — the same `{ "extension": …, "contributes": [...] }` shape the IDE's
//! `ExtensionStore` writes — into owned [`DynamicSlashCommand`]s the TUI host
//! merges with the static table for completion + dispatch.
//!
//! Loading + parsing is self-contained and unit-tested here; wiring execution
//! to the contribution's `.harn` handler lives in the TUI app crate (it needs
//! the in-process harn runtime handle).

use std::path::{Path, PathBuf};

use serde_json::Value;

/// A slash command contributed by an installed extension.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DynamicSlashCommand {
    /// Canonical command word including the leading slash, e.g. `/latex-build`.
    pub name: String,
    /// One-line description shown in `/help`.
    pub summary: String,
    /// Pack-relative `.harn` handler the host runs.
    pub handler: Option<String>,
    /// Owning extension id (for `extension_id` permission scoping).
    pub extension_id: String,
    /// Absolute path to the unpacked pack directory (handler base).
    pub base_path: String,
}

const SLASH_COMMAND_KINDS: [&str; 2] = ["editor.slashCommand", "editor.command"];

/// Load dynamic slash commands from every installed extension under
/// `<home>/.burin/extensions/`. Missing/malformed manifests are skipped.
/// Disabled extensions (listed in `<home>/.burin/extensions.json`) are excluded.
pub fn load_extension_commands(home: &Path) -> Vec<DynamicSlashCommand> {
    let root = home.join(".burin").join("extensions");
    let disabled = load_disabled(home);
    let Ok(read_dir) = std::fs::read_dir(&root) else {
        return Vec::new();
    };
    let mut dirs: Vec<PathBuf> = read_dir
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.is_dir())
        .collect();
    dirs.sort();

    let mut out = Vec::new();
    for dir in dirs {
        let manifest_path = dir.join("manifest.json");
        let Ok(text) = std::fs::read_to_string(&manifest_path) else {
            continue;
        };
        let Ok(metadata) = serde_json::from_str::<Value>(&text) else {
            continue;
        };
        let id = metadata
            .get("extension")
            .and_then(|e| e.get("name"))
            .and_then(Value::as_str)
            .map(str::to_string)
            .unwrap_or_else(|| {
                dir.file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default()
            });
        if disabled.iter().any(|d| d == &id) {
            continue;
        }
        let base_path = dir.to_string_lossy().into_owned();
        let Some(contributes) = metadata.get("contributes").and_then(Value::as_array) else {
            continue;
        };
        for contribution in contributes {
            let kind = contribution
                .get("kind")
                .and_then(Value::as_str)
                .unwrap_or_default();
            if !SLASH_COMMAND_KINDS.contains(&kind) {
                continue;
            }
            let Some(cid) = contribution.get("id").and_then(Value::as_str) else {
                continue;
            };
            let title = contribution
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or(cid)
                .to_string();
            let handler = contribution
                .get("handler")
                .and_then(Value::as_str)
                .map(str::to_string);
            out.push(DynamicSlashCommand {
                name: format!("/{cid}"),
                summary: title,
                handler,
                extension_id: id.clone(),
                base_path: base_path.clone(),
            });
        }
    }
    out
}

fn load_disabled(home: &Path) -> Vec<String> {
    let path = home.join(".burin").join("extensions.json");
    let Ok(text) = std::fs::read_to_string(&path) else {
        return Vec::new();
    };
    serde_json::from_str::<Value>(&text)
        .ok()
        .and_then(|v| {
            v.get("disabled").and_then(Value::as_array).map(|a| {
                a.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A fresh, isolated temp home per test (no external tempfile dep).
    struct TempHome {
        path: PathBuf,
    }
    impl TempHome {
        fn new(label: &str) -> Self {
            let path = std::env::temp_dir().join(format!("burin-tui-ext-{label}"));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Self { path }
        }
    }
    impl Drop for TempHome {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    fn write(path: &Path, contents: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, contents).unwrap();
    }

    #[test]
    fn loads_slash_commands_from_installed_extensions() {
        let tmp = TempHome::new("loads");
        let home = tmp.path.as_path();
        write(
            &home.join(".burin/extensions/harn-latex/manifest.json"),
            r#"{
                "extension": {"name": "harn-latex"},
                "contributes": [
                    {"kind": "editor.slashCommand", "id": "latex-build", "title": "Build PDF", "handler": "commands/build.harn"},
                    {"kind": "editor.preview", "id": "p", "entry": "x.html"}
                ]
            }"#,
        );
        let commands = load_extension_commands(home);
        assert_eq!(commands.len(), 1);
        assert_eq!(commands[0].name, "/latex-build");
        assert_eq!(commands[0].summary, "Build PDF");
        assert_eq!(commands[0].handler.as_deref(), Some("commands/build.harn"));
        assert_eq!(commands[0].extension_id, "harn-latex");
    }

    #[test]
    fn excludes_disabled_extensions() {
        let tmp = TempHome::new("disabled");
        let home = tmp.path.as_path();
        write(
            &home.join(".burin/extensions/x/manifest.json"),
            r#"{"extension": {"name": "x"}, "contributes": [{"kind": "editor.command", "id": "c"}]}"#,
        );
        write(
            &home.join(".burin/extensions.json"),
            r#"{"disabled": ["x"]}"#,
        );
        assert!(load_extension_commands(home).is_empty());
    }

    #[test]
    fn empty_when_no_extensions_dir() {
        let tmp = TempHome::new("empty");
        assert!(load_extension_commands(tmp.path.as_path()).is_empty());
    }
}
