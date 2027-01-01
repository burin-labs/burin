//! Hooks from `settings.json` run in the Mac app only. This reads which ones
//! are set up, so that the other surfaces can say that they don't run there.

use std::path::{Path, PathBuf};

use serde::Deserialize;
use serde_json::{Map, Value};

/// What the Mac app knows, and whether the event is about one tool. A matcher
/// needs a tool's name, so a hook with one never runs for the others.
const EVENTS: &[(&str, bool)] = &[
    (BEFORE_A_TOOL, true),
    ("PostToolUse", true),
    ("UserPromptSubmit", false),
    ("Stop", false),
    ("SubagentStop", false),
    ("SessionStart", false),
    ("SessionEnd", false),
];
const BEFORE_A_TOOL: &str = "PreToolUse";

#[derive(Deserialize)]
struct Settings {
    hooks: Option<Map<String, Value>>,
}

#[derive(Deserialize)]
struct Matcher {
    matcher: Option<String>,
    hooks: Option<Vec<Command>>,
}

#[derive(Deserialize)]
struct Command {
    #[serde(rename = "type")]
    kind: String,
    #[serde(rename = "command")]
    _command: String,
}

/// The events in one file that have a hook the Mac app would run, or nothing
/// if the file can't be read as settings. There, such a file counts as having
/// no hooks at all.
fn events(path: &Path) -> Option<Vec<&'static str>> {
    match std::fs::metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Some(Vec::new()),
        Ok(found) if found.is_file() => {}
        _ => return None,
    }
    let settings: Settings = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    let mut hooks = settings.hooks.unwrap_or_default();
    let mut found = Vec::new();
    for (event, names_a_tool) in EVENTS {
        let Some(matchers) = hooks.remove(*event) else {
            continue;
        };
        let matchers: Vec<Matcher> = serde_json::from_value(matchers).ok()?;
        let runs = matchers.into_iter().any(|entry| {
            let matcher = entry.matcher.unwrap_or_default();
            (*names_a_tool || matches!(matcher.trim(), "" | "*"))
                && entry
                    .hooks
                    .unwrap_or_default()
                    .iter()
                    .any(|hook| hook.kind == "command")
        });
        if runs {
            found.push(*event);
        }
    }
    Some(found)
}

fn notice(files: &[PathBuf]) -> Option<String> {
    let (mut found, mut lines) = (Vec::new(), Vec::new());
    for file in files {
        match events(file) {
            Some(events) => found.extend(events),
            None => lines.push(format!(
                "Burin can't read the settings in {}. If hooks are set up there, \
                 they don't run, in the Mac app either.",
                file.display()
            )),
        }
    }
    if found.contains(&BEFORE_A_TOOL) {
        lines.insert(
            0,
            "A hook that blocks a tool there blocks nothing here.".into(),
        );
    }
    if !found.is_empty() {
        lines.insert(
            0,
            "Hooks are set up, but they only run in the Mac app.".into(),
        );
    }
    (!lines.is_empty()).then(|| lines.join(" "))
}

fn personal() -> Vec<PathBuf> {
    crate::paths::burin_home()
        .map(|home| home.join("settings.json"))
        .into_iter()
        .collect()
}

/// What to say at the start when the person or the project has hooks. A
/// project's own count only when the folder is trusted, as in the Mac app.
#[must_use]
pub fn not_run_here_notice(project_root: &Path) -> Option<String> {
    let mut files = personal();
    if crate::workspace_trust::allows_project_programs(project_root) {
        files.push(project_root.join(".burin/settings.json"));
    }
    notice(&files)
}

/// The same when the folder has just been trusted, unless it adds nothing to
/// what the start already said.
#[must_use]
pub fn not_run_here_notice_after_trust(project_root: &Path) -> Option<String> {
    not_run_here_notice(project_root).filter(|now| Some(now) != notice(&personal()).as_ref())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_hooks_that_the_mac_app_runs_are_named() {
        let temp = tempfile::tempdir().unwrap();
        let (home, project) = (temp.path().join("home"), temp.path().join("project"));
        std::fs::create_dir_all(project.join(".burin")).unwrap();
        std::fs::create_dir_all(&home).unwrap();
        let guard = crate::test_env::EnvGuard::new(&["BURIN_HOME", "BURIN_WORKSPACE_AUTHORITY"]);
        guard.set("BURIN_HOME", &home);
        guard.remove("BURIN_WORKSPACE_AUTHORITY");
        let (own, theirs) = (
            home.join("settings.json"),
            project.join(".burin/settings.json"),
        );
        let hooks = |event: &str, matcher: &str, kind: &str| {
            format!(
                r#"{{"hooks":{{"{event}":[{{"matcher":"{matcher}","hooks":[{{"type":"{kind}","command":"exit 2"}}]}}]}}}}"#
            )
        };
        let plain = "Hooks are set up, but they only run in the Mac app.";
        let blocks = "A hook that blocks a tool there blocks nothing here.";

        assert_eq!(not_run_here_notice(&project), None);
        for nothing_runs in [
            r#"{"hooks":{}}"#.to_string(),
            "{}".into(),
            r#"{"hooks":{"PreToolUse":[{"hooks":[]}]}}"#.into(),
            hooks("PreToolUse", "", "prompt"),
            hooks("Unknown", "", "command"),
            hooks("Stop", "^run$", "command"),
        ] {
            std::fs::write(&own, &nothing_runs).unwrap();
            assert_eq!(not_run_here_notice(&project), None, "{nothing_runs}");
        }
        for broken in [
            "{ broken",
            r#"{"hooks":{"PreToolUse":[{"hooks":[{"command":"no type"}]}]}}"#,
        ] {
            std::fs::write(&own, broken).unwrap();
            let notice = not_run_here_notice(&project).unwrap();
            assert!(notice.contains(&own.display().to_string()), "{notice}");
            assert!(!notice.contains(plain), "{notice}");
        }
        std::fs::write(&own, hooks("Stop", "", "command")).unwrap();
        assert_eq!(not_run_here_notice(&project).as_deref(), Some(plain));

        // A folder without trust: the project's hooks don't run in the Mac app either.
        std::fs::write(&theirs, hooks(BEFORE_A_TOOL, "^run$", "command")).unwrap();
        assert_eq!(not_run_here_notice(&project).as_deref(), Some(plain));

        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        let all = format!("{plain} {blocks}");
        assert_eq!(not_run_here_notice(&project), Some(all.clone()));
        assert_eq!(not_run_here_notice_after_trust(&project), Some(all.clone()));

        std::fs::write(&own, hooks(BEFORE_A_TOOL, "", "command")).unwrap();
        assert_eq!(not_run_here_notice(&project), Some(all));
        assert_eq!(not_run_here_notice_after_trust(&project), None);
    }
}
