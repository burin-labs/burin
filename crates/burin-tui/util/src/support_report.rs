//! "Report a problem": the one owner of building and saving a support report
//! from the Rust TUI.
//!
//! The report shape and limits come from `spec/support-report.json` through
//! [`crate::support_report_contract_generated`]. Every report is written to
//! `<burin home>/support-reports/<id>.json`, the same place and shape the
//! native IDE writes, and nothing is sent anywhere: the person attaches the
//! file to a GitHub issue.

use std::path::{Path, PathBuf};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

use crate::support_report_contract_generated::{
    SUPPORT_REPORTS_DIRECTORY, SUPPORT_REPORT_APP_VERSION_MAX_CHARS,
    SUPPORT_REPORT_ATTACHMENT_MAX_BYTES, SUPPORT_REPORT_BUILD_MAX_CHARS,
    SUPPORT_REPORT_MESSAGE_MAX_CHARS, SUPPORT_REPORT_OS_MAX_CHARS,
    SUPPORT_REPORT_REPLY_EMAIL_MAX_CHARS, SUPPORT_REPORT_SCHEMA_VERSION,
    SUPPORT_REPORT_SESSION_ID_MAX_CHARS,
};
use crate::{paths, product_info};

/// The surface name this crate reports as.
pub const SURFACE: &str = "tui";
/// The attachment kind the TUI offers. The contract also has `screenshot`, but
/// a terminal has no PNG of itself to attach, so the TUI never offers it.
pub const TRANSCRIPT_KIND: &str = "transcript";
/// First line of a transcript cut down to fit the attachment limit.
pub const TRUNCATION_MARKER: &str = "[earlier transcript truncated]\n";

/// What the person typed and chose to include.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SupportReportDraft {
    pub message: String,
    pub reply_email: Option<String>,
    pub session_id: Option<String>,
    /// Already redacted transcript text, or `None` when not attached.
    pub transcript: Option<String>,
}

/// The request body, field for field. Optional fields are omitted when absent
/// because the server rejects `null` and unknown fields alike.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SupportReportEnvelope {
    pub schema_version: u32,
    pub id: String,
    pub surface: String,
    pub app_version: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
    pub os: String,
    pub created_at: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_email: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    pub attachments: Vec<SupportAttachment>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SupportAttachment {
    pub kind: String,
    pub content_base64: String,
}

/// Facts about this build and machine that every report carries.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ClientIdentity {
    pub app_version: String,
    pub build: Option<String>,
    pub os: String,
}

/// This process's identity, resolved once.
pub fn client_identity() -> &'static ClientIdentity {
    static IDENTITY: std::sync::OnceLock<ClientIdentity> = std::sync::OnceLock::new();
    IDENTITY.get_or_init(|| ClientIdentity {
        app_version: truncate_chars(
            product_info::version(),
            SUPPORT_REPORT_APP_VERSION_MAX_CHARS,
        ),
        build: Some(product_info::git_sha())
            .filter(|sha| !sha.is_empty() && *sha != "unknown")
            .map(|sha| truncate_chars(sha, SUPPORT_REPORT_BUILD_MAX_CHARS)),
        os: truncate_chars(&os_description(), SUPPORT_REPORT_OS_MAX_CHARS),
    })
}

/// Fit `transcript` within the attachment limit, keeping its tail (the part
/// nearest the problem) under a first line saying the start was cut.
pub fn fit_transcript(transcript: &str) -> String {
    if transcript.len() <= SUPPORT_REPORT_ATTACHMENT_MAX_BYTES {
        return transcript.to_string();
    }
    let budget = SUPPORT_REPORT_ATTACHMENT_MAX_BYTES - TRUNCATION_MARKER.len();
    let mut start = transcript.len() - budget;
    while !transcript.is_char_boundary(start) {
        start += 1;
    }
    format!("{TRUNCATION_MARKER}{}", &transcript[start..])
}

impl SupportReportDraft {
    /// Validate the draft and build the envelope it would send now.
    pub fn envelope(&self) -> Result<SupportReportEnvelope, String> {
        self.envelope_at(
            client_identity(),
            uuid::Uuid::new_v4().to_string(),
            OffsetDateTime::now_utc(),
        )
    }

    fn envelope_at(
        &self,
        identity: &ClientIdentity,
        id: String,
        now: OffsetDateTime,
    ) -> Result<SupportReportEnvelope, String> {
        let message = self.message.trim();
        if message.is_empty() {
            return Err("Describe the problem before sending.".to_string());
        }
        // The server counts UTF-16 code units, so count the same way here.
        if message.encode_utf16().count() > SUPPORT_REPORT_MESSAGE_MAX_CHARS {
            return Err(format!(
                "The description is too long; the limit is {SUPPORT_REPORT_MESSAGE_MAX_CHARS} characters."
            ));
        }
        let reply_email = non_empty(self.reply_email.as_deref());
        if let Some(email) = reply_email.as_deref() {
            if !plausible_email(email) {
                return Err("Enter a valid reply email, or leave it blank.".to_string());
            }
        }
        // A session id is a reference, so a clipped one would point at the
        // wrong session: drop an oversized one instead.
        let session_id = non_empty(self.session_id.as_deref())
            .filter(|id| id.encode_utf16().count() <= SUPPORT_REPORT_SESSION_ID_MAX_CHARS);
        let attachments = self
            .transcript
            .as_deref()
            .filter(|text| !text.trim().is_empty())
            .map(|text| SupportAttachment {
                kind: TRANSCRIPT_KIND.to_string(),
                content_base64: base64::engine::general_purpose::STANDARD
                    .encode(fit_transcript(text)),
            })
            .into_iter()
            .collect();
        let created_at = now
            .replace_nanosecond(0)
            .unwrap_or(now)
            .format(&Rfc3339)
            .map_err(|error| format!("Could not stamp the report time: {error}"))?;
        Ok(SupportReportEnvelope {
            schema_version: SUPPORT_REPORT_SCHEMA_VERSION,
            id,
            surface: SURFACE.to_string(),
            app_version: identity.app_version.clone(),
            build: identity.build.clone(),
            os: identity.os.clone(),
            created_at,
            message: message.to_string(),
            reply_email,
            session_id,
            attachments,
        })
    }
}

/// The directory reports are saved to, one `<id>.json` per report.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SupportReports {
    dir: PathBuf,
}

impl SupportReports {
    pub fn new(dir: impl Into<PathBuf>) -> Self {
        Self { dir: dir.into() }
    }

    /// `<burin home>/support-reports`, honouring `BURIN_HOME`.
    pub fn default_location() -> Option<Self> {
        paths::burin_home().map(|home| Self::new(home.join(SUPPORT_REPORTS_DIRECTORY)))
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Write `envelope` as `<id>.json`, owner-only, atomically, and return the
    /// path the person attaches to an issue.
    pub fn save(&self, envelope: &SupportReportEnvelope) -> Result<PathBuf, String> {
        burin_tui_durable_file::create_private_dir_all(&self.dir)
            .map_err(|error| format!("Could not create the reports folder: {error}"))?;
        let body = serde_json::to_vec_pretty(envelope)
            .map_err(|error| format!("Could not encode the report: {error}"))?;
        let path = self.dir.join(format!("{}.json", envelope.id));
        burin_tui_durable_file::replace_private(&path, &body)
            .map_err(|error| format!("Could not save the report: {error}"))?;
        Ok(path)
    }
}

fn non_empty(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn truncate_chars(value: &str, max: usize) -> String {
    value.chars().take(max).collect()
}

/// A local shape check so a typo is caught before the report is saved.
fn plausible_email(email: &str) -> bool {
    let Some((local, domain)) = email.split_once('@') else {
        return false;
    };
    email.len() <= SUPPORT_REPORT_REPLY_EMAIL_MAX_CHARS
        && !local.is_empty()
        && domain.contains('.')
        && !domain.starts_with('.')
        && !domain.ends_with('.')
        && !email.chars().any(char::is_whitespace)
        && !domain.contains('@')
}

/// "macOS 26.5 (arm64)", "Linux 6.8.0 (x86_64)", or "Windows (x86_64)".
fn os_description() -> String {
    let arch = match std::env::consts::ARCH {
        "aarch64" if cfg!(target_os = "macos") => "arm64",
        arch => arch,
    };
    let name = match std::env::consts::OS {
        "macos" => match macos_version() {
            Some(version) => format!("macOS {version}"),
            None => "macOS".to_string(),
        },
        "linux" => match burin_tui_durable_file::read_to_string("/proc/sys/kernel/osrelease") {
            Ok(release) => {
                let release = release.trim();
                let version = release.split(['-', '+']).next().unwrap_or(release);
                format!("Linux {version}")
            }
            Err(_) => "Linux".to_string(),
        },
        "windows" => "Windows".to_string(),
        other => other.to_string(),
    };
    format!("{name} ({arch})")
}

fn macos_version() -> Option<String> {
    let plist =
        burin_tui_durable_file::read_to_string("/System/Library/CoreServices/SystemVersion.plist")
            .ok()?;
    let after_key = plist.split("<key>ProductVersion</key>").nth(1)?;
    let value = after_key
        .split("<string>")
        .nth(1)?
        .split("</string>")
        .next()?;
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vectors() -> serde_json::Value {
        serde_json::from_str(include_str!("../../../../spec/support-report-vectors.json"))
            .expect("vectors parse")
    }

    /// Field-name parity with the server: every accepted report decodes into
    /// the envelope and re-encodes to the identical JSON.
    #[test]
    fn accepted_vectors_round_trip_through_the_envelope() {
        let vectors = vectors();
        let accepted = vectors["accepted"].as_array().expect("accepted");
        assert!(!accepted.is_empty());
        for report in accepted {
            let envelope: SupportReportEnvelope =
                serde_json::from_value(report.clone()).expect("decodes");
            assert_eq!(&serde_json::to_value(&envelope).expect("encodes"), report);
        }
    }

    #[test]
    fn a_draft_builds_the_wire_shape_and_omits_absent_fields() {
        let identity = ClientIdentity {
            app_version: "0.2.2".to_string(),
            build: None,
            os: "Linux 6.8.0 (x86_64)".to_string(),
        };
        let draft = SupportReportDraft {
            message: "  It froze.  ".to_string(),
            reply_email: Some("  ".to_string()),
            session_id: None,
            transcript: Some("user: hello\n".to_string()),
        };
        let now = OffsetDateTime::parse("2026-10-03T12:00:00.123Z", &Rfc3339).unwrap();
        let envelope = draft
            .envelope_at(
                &identity,
                "6f1c2a8e-4b1d-4f0e-9a51-3c2d7e8f9a10".into(),
                now,
            )
            .expect("valid");
        let value = serde_json::to_value(&envelope).unwrap();
        assert_eq!(value["message"], "It froze.");
        assert_eq!(value["createdAt"], "2026-10-03T12:00:00Z");
        assert_eq!(value["surface"], "tui");
        assert_eq!(value["attachments"][0]["contentBase64"], "dXNlcjogaGVsbG8K");
        for absent in ["build", "replyEmail", "sessionId"] {
            assert!(value.get(absent).is_none(), "{absent} must be omitted");
        }
        assert!(SupportReportDraft {
            message: "x".into(),
            reply_email: Some("not an address".into()),
            ..SupportReportDraft::default()
        }
        .envelope()
        .is_err());
    }

    #[test]
    fn an_oversized_transcript_keeps_its_tail_within_the_limit() {
        let head = "a".repeat(SUPPORT_REPORT_ATTACHMENT_MAX_BYTES);
        let fitted = fit_transcript(&format!("{head}THE END"));
        assert_eq!(fitted.len(), SUPPORT_REPORT_ATTACHMENT_MAX_BYTES);
        assert!(fitted.starts_with(TRUNCATION_MARKER));
        assert!(fitted.ends_with("THE END"));
    }

    #[test]
    fn a_saved_report_is_the_owner_only_envelope() {
        let dir = tempfile::tempdir().unwrap();
        let reports = SupportReports::new(dir.path().join(SUPPORT_REPORTS_DIRECTORY));
        let envelope = SupportReportDraft {
            message: "It froze.".into(),
            ..SupportReportDraft::default()
        }
        .envelope()
        .unwrap();
        let path = reports.save(&envelope).unwrap();
        assert_eq!(path, reports.dir().join(format!("{}.json", envelope.id)));
        let saved: SupportReportEnvelope =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(saved, envelope);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(&path), 0o600);
            assert_eq!(mode(reports.dir()), 0o700);
        }
    }
}
