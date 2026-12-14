//! `/report` overlay state: what the person is writing and has chosen to
//! include. Building and saving belong to `burin_tui_util::support_report`;
//! this pane only edits a draft.

use burin_tui_util::support_report::{
    client_identity, fit_transcript, ClientIdentity, SupportReportDraft,
};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SupportReportField {
    #[default]
    Message,
    ReplyEmail,
}

/// One keystroke the report overlay understands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SupportReportKey {
    Insert(char),
    Backspace,
    NextField,
    ToggleTranscript,
    TogglePreview,
    ToggleDetails,
    Scroll(i32),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SupportReportPane {
    pub message: String,
    pub reply_email: String,
    pub focus: SupportReportField,
    pub include_transcript: bool,
    /// The redacted, size-fitted transcript exactly as it would be attached.
    /// Empty when the session has nothing to attach.
    pub transcript: String,
    pub session_id: Option<String>,
    /// The app version, build, and OS the report will carry.
    pub identity: ClientIdentity,
    /// Whether the full list of fields the report includes is expanded.
    pub details_open: bool,
    /// `Some(first visible line)` while the transcript preview is open.
    pub preview_scroll: Option<usize>,
    /// Why the last save was refused before it left the overlay.
    pub error: Option<String>,
}

impl SupportReportPane {
    /// `transcript` is the session as text; it is redacted here so the preview
    /// and the attachment are the same bytes.
    pub fn new(message: &str, transcript: &str, session_id: Option<String>) -> Self {
        let redacted = burin_tui_util::secret_redaction::redact_secret_values(transcript.trim());
        Self {
            message: message.trim().to_string(),
            transcript: fit_transcript(&redacted),
            session_id,
            identity: client_identity().clone(),
            ..Self::default()
        }
    }

    pub fn has_transcript(&self) -> bool {
        !self.transcript.is_empty()
    }

    pub fn apply_key(&mut self, key: SupportReportKey) {
        if let Some(scroll) = self.preview_scroll.as_mut() {
            match key {
                SupportReportKey::Scroll(delta) => {
                    let max = self.transcript.lines().count().saturating_sub(1);
                    *scroll = scroll.saturating_add_signed(delta as isize).min(max);
                }
                SupportReportKey::TogglePreview => self.preview_scroll = None,
                _ => {}
            }
            return;
        }
        self.error = None;
        match key {
            SupportReportKey::Insert(c) => self.focused_mut().push(c),
            SupportReportKey::Backspace => {
                self.focused_mut().pop();
            }
            SupportReportKey::NextField => {
                self.focus = match self.focus {
                    SupportReportField::Message => SupportReportField::ReplyEmail,
                    SupportReportField::ReplyEmail => SupportReportField::Message,
                }
            }
            SupportReportKey::ToggleDetails => self.details_open = !self.details_open,
            SupportReportKey::ToggleTranscript if self.has_transcript() => {
                self.include_transcript = !self.include_transcript;
            }
            SupportReportKey::TogglePreview if self.has_transcript() => {
                self.preview_scroll = Some(0);
            }
            _ => {}
        }
    }

    fn focused_mut(&mut self) -> &mut String {
        match self.focus {
            SupportReportField::Message => &mut self.message,
            SupportReportField::ReplyEmail => &mut self.reply_email,
        }
    }

    pub fn draft(&self) -> SupportReportDraft {
        SupportReportDraft {
            message: self.message.clone(),
            reply_email: Some(self.reply_email.clone()),
            session_id: self.session_id.clone(),
            transcript: self
                .include_transcript
                .then(|| self.transcript.clone())
                .filter(|text| !text.is_empty()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The attachment is the previewed text, redacted, and only when opted in.
    #[test]
    fn the_transcript_is_redacted_and_attached_only_when_opted_in() {
        let mut pane = SupportReportPane::new(
            "It froze",
            "## User\n\nFIREWORKS_API_KEY=fireworks-dotenv-secret\n",
            Some("sess-1".to_string()),
        );
        assert!(!pane.transcript.contains("fireworks-dotenv-secret"));
        assert_eq!(pane.draft().transcript, None);
        pane.apply_key(SupportReportKey::ToggleTranscript);
        assert_eq!(
            pane.draft().transcript.as_deref(),
            Some(pane.transcript.as_str())
        );

        pane.apply_key(SupportReportKey::NextField);
        for c in "me@example.com".chars() {
            pane.apply_key(SupportReportKey::Insert(c));
        }
        assert_eq!(pane.draft().reply_email.as_deref(), Some("me@example.com"));
        assert_eq!(pane.message, "It froze");
    }
}
