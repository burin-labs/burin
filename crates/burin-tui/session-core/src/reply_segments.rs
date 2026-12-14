//! The visible reply of one provider iteration, assembled once.
//!
//! Harn reports the reply on two channels that can overlap. `call_progress`
//! updates carry a model call's text; on Harn v0.10.148 each one names the
//! call and carries its whole `visible_text`, and the delta restates the
//! cleaned text when the done sentinel is stripped. `agent_message_chunk`
//! carries the same text again on the paths that stream both. Appending every
//! delta and every chunk recorded each reply two or three times.
//!
//! The rule, shared with the interactive timeline (#9797): a call's whole text
//! replaces that call's segment; a delta from a producer that sends only deltas
//! appends to the open call segment; chunks that repeat the latest call's text
//! from its start are not recorded twice. Only the latest call is compared, and
//! only as a prefix: a chunk that merely appears inside an earlier call's text
//! ("run" after "I will run it") is new text and is kept. A path that never
//! sends `call_progress` keeps appending chunks, exactly as before.

/// Where a segment's text came from.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Source {
    /// A model call's text, keyed by its call id when Harn names one.
    Call(Option<String>),
    /// `agent_message_chunk` text with no call segment to own it.
    Chunk,
}

#[derive(Debug, Clone)]
struct Segment {
    source: Source,
    text: String,
}

/// One provider iteration's reply, built from both channels without repeats.
#[derive(Debug, Default, Clone)]
pub(crate) struct ReplySegments {
    segments: Vec<Segment>,
    /// Chunk text since the latest call segment that, so far, repeats that
    /// call's text from its start.
    echo: String,
}

impl ReplySegments {
    /// A call's whole visible text: replaces that call's open segment.
    pub(crate) fn set_call_text(&mut self, call_id: Option<&str>, text: &str) {
        let source = Source::Call(call_id.map(str::to_string));
        self.echo.clear();
        // A chunk that arrived just before this call's own text, and that the
        // call's text begins with, is the same text.
        if let Some(last) = self.segments.last() {
            if last.source == Source::Chunk
                && text.trim_start().starts_with(last.text.trim())
                && !last.text.trim().is_empty()
            {
                self.segments.pop();
            }
        }
        match self.segments.last_mut() {
            Some(last) if last.source == source => last.text = text.to_string(),
            _ => self.segments.push(Segment {
                source,
                text: text.to_string(),
            }),
        }
    }

    /// A delta from a producer that sends no whole text: appends to the open
    /// call segment.
    pub(crate) fn push_call_delta(&mut self, delta: &str) {
        self.echo.clear();
        match self.segments.last_mut() {
            Some(last) if matches!(last.source, Source::Call(_)) => last.text.push_str(delta),
            _ => self.segments.push(Segment {
                source: Source::Call(None),
                text: delta.to_string(),
            }),
        }
    }

    /// `agent_message_chunk` text: dropped while the chunks since the latest
    /// call segment repeat that call's text from its start, otherwise appended.
    pub(crate) fn push_chunk(&mut self, chunk: &str) {
        if let Some(last) = self.segments.last() {
            if matches!(last.source, Source::Call(_)) {
                let candidate = format!("{}{chunk}", self.echo);
                if last.text.trim_start().starts_with(candidate.trim_start()) {
                    self.echo = candidate;
                    return;
                }
            }
        }
        self.echo.clear();
        match self.segments.last_mut() {
            Some(last) if last.source == Source::Chunk => last.text.push_str(chunk),
            _ => self.segments.push(Segment {
                source: Source::Chunk,
                text: chunk.to_string(),
            }),
        }
    }

    /// The iteration's reply as recorded so far.
    pub(crate) fn text(&self) -> String {
        self.segments
            .iter()
            .map(|segment| segment.text.as_str())
            .collect()
    }

    pub(crate) fn clear(&mut self) {
        self.segments.clear();
        self.echo.clear();
    }
}
