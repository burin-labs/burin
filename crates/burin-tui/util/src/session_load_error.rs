//! Product wording for a failed session reload.
//!
//! The engine speaks JSON-RPC (`session/load error [-32602]: unknown session`).
//! The picker and the startup notice must not. This module is the one place
//! that translates those strings so both surfaces stay in agreement.

/// A notice a person can read, with the protocol detail kept for inspect.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionLoadNotice {
    pub user: String,
    pub protocol: String,
}

/// Translate a raw load failure into the text the primary UI may show.
pub fn notice_for_load_failure(raw: &str) -> SessionLoadNotice {
    let protocol = raw.trim().to_string();
    let user = if protocol.contains("unknown session") {
        "That conversation is no longer available.".to_string()
    } else if protocol.to_ascii_lowercase().contains("timed out") {
        "Timed out reloading the conversation.".to_string()
    } else {
        "Could not reload the previous conversation.".to_string()
    };
    SessionLoadNotice { user, protocol }
}

/// Startup fallback after `session/load` failed and `session/new` succeeded.
pub fn notice_for_resume_fallback(raw: &str) -> SessionLoadNotice {
    let mut notice = notice_for_load_failure(raw);
    notice.user = format!("{} Started a new conversation instead.", notice.user);
    notice
}

/// True when `text` still carries protocol jargon the primary UI must not show.
pub fn leaks_protocol_jargon(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower.contains("session/load")
        || lower.contains("session/new")
        || lower.contains("parentsessionid")
        || lower.contains("[-")
        || lower.contains("json-rpc")
        || lower.contains("jsonrpc")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_session_is_plain_language() {
        let notice = notice_for_load_failure(
            "session/load error [-32602]: unknown session: 01a003d0-1513-7271-90aa-4542d6059498",
        );
        assert_eq!(notice.user, "That conversation is no longer available.");
        assert!(
            !leaks_protocol_jargon(&notice.user),
            "primary UI must not show the protocol string: {}",
            notice.user
        );
        assert!(
            notice.protocol.contains("session/load"),
            "inspect keeps the method name"
        );
        assert!(notice.protocol.contains("-32602"), "inspect keeps the code");
        assert!(
            notice
                .protocol
                .contains("01a003d0-1513-7271-90aa-4542d6059498"),
            "inspect keeps the id"
        );
    }

    #[test]
    fn resume_fallback_does_not_name_parent_session_id() {
        let notice = notice_for_resume_fallback(
            "session/load error [-32602]: unknown session: 01a003d0-1513-7271-90aa-4542d6059498",
        );
        assert!(!leaks_protocol_jargon(&notice.user), "{}", notice.user);
        assert!(notice.user.contains("Started a new conversation instead."));
    }
}
