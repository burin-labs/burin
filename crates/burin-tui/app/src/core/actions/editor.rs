use std::path::Path;
use std::process::Command;
use std::sync::atomic::Ordering;

use anyhow::Result;

use crate::core::app::App;

pub(super) fn launch_external_editor(app: &mut App) -> Result<()> {
    if app.pending_credential_entry.is_some() {
        app.set_ui_notice_sticky(Some(
            "Finish or cancel private entry before opening an external editor.".into(),
        ));
        return Ok(());
    }
    let initial = app.composer.text();
    let pause = app.input_pause.clone();
    let _pause_guard = InputPauseGuard::new(pause.as_deref());
    let outcome = open_in_external_editor(&initial)?;
    match outcome.text {
        Some(text) => {
            app.composer.edit_text(&text);
            app.clear_notices();
        }
        None => {
            app.set_ui_notice_sticky(Some(format!(
                "editor: {}",
                outcome
                    .error
                    .unwrap_or_else(|| "cancelled; composer preserved".to_string())
            )));
        }
    }
    Ok(())
}

pub(crate) fn edit_markdown_text(
    initial: &str,
    pause: Option<&std::sync::atomic::AtomicBool>,
) -> Result<EditorOutcome> {
    let _pause_guard = InputPauseGuard::new(pause);
    open_in_external_editor(initial)
}

pub(crate) fn edit_file_in_place(
    path: &Path,
    pause: Option<&std::sync::atomic::AtomicBool>,
) -> Result<Option<String>> {
    let _pause_guard = InputPauseGuard::new(pause);
    run_editor_on_path(path)
}

struct InputPauseGuard<'a> {
    flag: Option<&'a std::sync::atomic::AtomicBool>,
}

impl<'a> InputPauseGuard<'a> {
    fn new(flag: Option<&'a std::sync::atomic::AtomicBool>) -> Self {
        if let Some(flag) = flag {
            flag.store(true, Ordering::SeqCst);
        }
        Self { flag }
    }
}

impl Drop for InputPauseGuard<'_> {
    fn drop(&mut self) {
        if let Some(flag) = self.flag {
            flag.store(false, Ordering::SeqCst);
        }
    }
}

#[derive(Debug)]
pub(crate) struct EditorOutcome {
    pub(crate) text: Option<String>,
    pub(crate) error: Option<String>,
}

fn open_in_external_editor(initial: &str) -> Result<EditorOutcome> {
    let tmp = tempfile::Builder::new()
        .prefix("burin-compose-")
        .tempdir()?;
    let path = tmp.path().join("buffer.md");
    std::fs::write(&path, initial)?;

    match run_editor_on_path(&path)? {
        None => Ok(EditorOutcome {
            text: Some(std::fs::read_to_string(path)?),
            error: None,
        }),
        Some(error) => Ok(EditorOutcome {
            text: None,
            error: Some(error),
        }),
    }
}

fn run_editor_on_path(path: &Path) -> Result<Option<String>> {
    let editor = pick_editor();
    let raw_was_disabled = ratatui::crossterm::terminal::disable_raw_mode().is_ok();
    let _ = ratatui::crossterm::execute!(std::io::stdout(), ratatui::crossterm::cursor::Show);
    let mut command = Command::new(&editor.command);
    command.args(&editor.args).arg(path);
    // The editor owns the terminal while it runs, so its own errors belong
    // there and not in the runtime notes log (#8980).
    if let Some(stderr) = crate::runtime_stderr::stderr_for_terminal_handoff() {
        command.stderr(stderr);
    }
    let status = command.status();
    if raw_was_disabled {
        let _ = ratatui::crossterm::terminal::enable_raw_mode();
    }
    let _ = ratatui::crossterm::execute!(std::io::stdout(), ratatui::crossterm::cursor::Hide);

    match status {
        Ok(status) if status.success() => Ok(None),
        Ok(status) => Ok(Some(format!(
            "exited with code {}",
            status
                .code()
                .map(|code| code.to_string())
                .unwrap_or_else(|| "unknown".to_string())
        ))),
        Err(err) => Ok(Some(err.to_string())),
    }
}

struct EditorCommand {
    command: String,
    args: Vec<String>,
}

fn pick_editor() -> EditorCommand {
    let raw = std::env::var("VISUAL")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .or_else(|| {
            std::env::var("EDITOR")
                .ok()
                .filter(|value| !value.trim().is_empty())
        });
    if let Some(raw) = raw {
        let parts = shlex::split(&raw)
            .unwrap_or_else(|| raw.split_whitespace().map(ToString::to_string).collect());
        let mut parts = parts.into_iter();
        if let Some(command) = parts.next() {
            return EditorCommand {
                command,
                args: parts.collect(),
            };
        }
    }
    if cfg!(windows) {
        EditorCommand {
            command: "notepad".to_string(),
            args: Vec::new(),
        }
    } else {
        EditorCommand {
            command: "vi".to_string(),
            args: Vec::new(),
        }
    }
}
