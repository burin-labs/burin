//! The in-flight row presents the current activity and the time without an
//! update together, while the header keeps a compact running state.

use super::tests::{draw_to_backend_with, ViewFixture};
use super::*;
use burin_tui_state::{AgentMode, AgentStatus};
use std::time::{Duration, Instant};

#[test]
fn quiet_activity_is_explained_where_the_current_work_is_shown() {
    let mut fixture = ViewFixture::default();
    fixture.runtime.set_status(AgentStatus::Running);
    let now = Instant::now();
    fixture
        .runtime
        .set_running_started_at(now - Duration::from_secs(90));
    fixture.runtime.set_running_tool("run");
    fixture
        .runtime
        .note_activity_at(now - Duration::from_secs(30));
    let mut model = fixture.model(Overlay::None);
    model.now = now;
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), false);
    let terminal = draw_to_backend_with(&model, &config, 160, 10);
    let screen = terminal.backend().to_string();
    let header = screen.lines().next().unwrap();
    assert!(!header.contains("nothing new"), "{screen}");
    let activity = screen
        .lines()
        .find(|line| line.contains("Running a command"))
        .unwrap();
    assert!(activity.contains("No updates for 30s"), "{screen}");
}

#[test]
fn long_silence_stays_visible_with_the_activity_and_marks_the_header() {
    let mut fixture = ViewFixture::default();
    fixture.runtime.set_status(AgentStatus::Running);
    let now = Instant::now();
    fixture
        .runtime
        .set_running_started_at(now - Duration::from_secs(95));
    // Phase first: setting it counts as activity, and the stall must be older.
    fixture.runtime.set_running_tool("wait_command");
    fixture
        .runtime
        .note_activity_at(now - Duration::from_secs(95));
    let mut model = fixture.model(Overlay::None);
    model.spinner_frame = 1;
    model.now = now;
    let config = RenderConfig::resolve(false, "auto", AgentMode::default(), false);
    let terminal = draw_to_backend_with(&model, &config, 160, 10);
    let buffer = terminal.backend().buffer();
    let header: String = (0..buffer.area.width)
        .map(|x| buffer[(x, 0)].symbol().to_string())
        .collect();
    assert!(
        header.contains("working") && !header.contains("nothing new"),
        "expected the compact state word on the header row, got:\n{header}"
    );
    // One clock, in the header; the phase is the transcript row's to say.
    assert!(
        header.contains("1:35") && !header.contains("Waiting for a command"),
        "the header carries the turn clock but not the phase, got:\n{header}"
    );
    let spinner_frames = header
        .chars()
        .filter(|c| ('\u{2800}'..='\u{28ff}').contains(c))
        .count();
    assert_eq!(
        spinner_frames, 0,
        "the header carries no animation of its own, got:\n{header}"
    );
    let screen = terminal.backend().to_string();
    let transcript_row = screen
        .lines()
        .find(|line| line.contains("Waiting for a command"))
        .unwrap_or_else(|| {
            panic!("the transcript row must still say what the turn is waiting on:\n{screen}")
        });
    assert!(
        transcript_row.contains("No updates for 1:35"),
        "the activity must explain its quiet age:\n{transcript_row}"
    );
    let working_x = header.find("working").expect("state word") as u16;
    // `find` is a byte offset; walk cells to the column instead.
    let working_col = header
        .char_indices()
        .position(|(byte, _)| byte == working_x as usize)
        .expect("Working column") as u16;
    let working_cell = &buffer[(working_col, 0)];
    assert_eq!(
        working_cell.fg, config.palette.danger,
        "the state word carries the stall color, got:\n{header}"
    );
    assert!(working_cell
        .modifier
        .contains(ratatui::style::Modifier::BOLD));
}
