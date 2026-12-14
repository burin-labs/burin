//! `/report` on the interactive TUI: open the overlay and save the report to a
//! local file the person attaches to a GitHub issue. The report itself and
//! where it is saved belong to `burin_tui_util::support_report`.

use burin_tui_state::{Overlay, TranscriptDensity};
use burin_tui_util::support_report::SupportReports;

use super::{App, SupportReportPane};

impl App {
    /// Mount the report overlay, seeded with `message`, else the composer
    /// draft, and this session's transcript as the opt-in attachment.
    pub fn open_support_report(&mut self, message: &str) {
        let message = if message.trim().is_empty() && self.pending_credential_entry.is_none() {
            self.composer.text()
        } else {
            message.to_string()
        };
        let transcript =
            burin_tui_state::transcript_markdown(self.timeline.iter(), TranscriptDensity::Full);
        self.overlay_data.support_report =
            SupportReportPane::new(&message, &transcript, self.session_id.clone());
        self.open_overlay(Overlay::SupportReport);
    }
}

/// Validate the draft, then save it. A refusal keeps the overlay open with the
/// reason; nothing is written until it passes.
pub(super) fn save_support_report(app: &mut App) {
    let pane = &mut app.overlay_data.support_report;
    let Some(reports) = SupportReports::default_location() else {
        pane.error = Some("Burin could not find its home directory to save the report.".into());
        return;
    };
    let saved = pane
        .draft()
        .envelope()
        .and_then(|envelope| reports.save(&envelope));
    match saved {
        Ok(path) => {
            app.close_overlay();
            app.set_notice(burin_tui_util::localized_format!(
                "Saved your report to {path}. Attach it to a GitHub issue.",
                path = path.display()
            ));
        }
        Err(reason) => pane.error = Some(reason),
    }
}
