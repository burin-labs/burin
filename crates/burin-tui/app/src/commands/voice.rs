use std::env;
use std::ffi::OsStr;
use std::fmt;
use std::path::PathBuf;

use burin_tui_util::paths::burin_home;
use serde_json::Value;

const ENABLED_ENV: &str = "BURIN_TUI_VOICE_ENABLED";
const OPENAI_API_KEY_ENV: &str = "OPENAI_API_KEY";

pub(crate) fn run_voice_command(args: &[String]) -> String {
    run_voice_command_with_runtime(args, &VoiceRuntime::from_process())
}

fn run_voice_command_with_runtime(args: &[String], runtime: &VoiceRuntime) -> String {
    if !runtime.enabled {
        return format_gated_response(runtime);
    }

    let subcommand = args.first().map(|arg| arg.to_ascii_lowercase());
    match subcommand.as_deref() {
        None | Some("") => format_enabled_response(runtime),
        Some("status" | "diag" | "diagnose") => format_voice_diagnostics(runtime),
        Some("help" | "-h" | "--help") => format_voice_help(runtime),
        Some(_) => burin_tui_util::localized_format!(
            "Usage: /voice [status|diag|diagnose]\n\n{}",
            format_voice_diagnostics(runtime)
        ),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum VoiceBackendPreference {
    Auto,
    WhisperCpp,
    OpenAiApi,
}

impl fmt::Display for VoiceBackendPreference {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Auto => "auto",
            Self::WhisperCpp => "whispercpp",
            Self::OpenAiApi => "openai-api",
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RecorderBackend {
    Sox,
    Arecord,
    Ffmpeg,
    None,
}

impl fmt::Display for RecorderBackend {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Sox => "sox",
            Self::Arecord => "arecord",
            Self::Ffmpeg => "ffmpeg",
            Self::None => "none",
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum WhisperCppBinary {
    WhisperCli,
    Whisper,
}

impl fmt::Display for WhisperCppBinary {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::WhisperCli => "whisper-cli",
            Self::Whisper => "whisper",
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct VoiceRuntime {
    enabled: bool,
    backend_preference: VoiceBackendPreference,
    recorder_backend: RecorderBackend,
    whispercpp_binary: Option<WhisperCppBinary>,
    openai_key_available: bool,
}

impl VoiceRuntime {
    fn from_process() -> Self {
        let path_env = env::var_os("PATH").or_else(|| env::var_os("Path"));
        let path_ext_env = env::var_os("PATHEXT");
        Self {
            enabled: voice_enabled_from_env(env::var_os(ENABLED_ENV).as_deref()),
            backend_preference: load_voice_backend_preference(),
            recorder_backend: probe_recorder_backend(path_env.as_deref(), path_ext_env.as_deref()),
            whispercpp_binary: locate_whispercpp_binary(
                path_env.as_deref(),
                path_ext_env.as_deref(),
            ),
            openai_key_available: env::var(OPENAI_API_KEY_ENV)
                .map(|value| !value.trim().is_empty())
                .unwrap_or(false),
        }
    }
}

fn voice_enabled_from_env(value: Option<&OsStr>) -> bool {
    let Some(value) = value.and_then(OsStr::to_str) else {
        return false;
    };
    matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "1" | "true" | "yes" | "on"
    )
}

fn load_voice_backend_preference() -> VoiceBackendPreference {
    let Some(path) = voice_config_path() else {
        return VoiceBackendPreference::Auto;
    };
    burin_tui_durable_file::read_to_string(path)
        .ok()
        .as_deref()
        .map(parse_voice_backend_preference)
        .unwrap_or(VoiceBackendPreference::Auto)
}

fn voice_config_path() -> Option<PathBuf> {
    burin_home().map(|home| home.join("config.json"))
}

fn parse_voice_backend_preference(raw: &str) -> VoiceBackendPreference {
    let Ok(value) = serde_json::from_str::<Value>(raw) else {
        return VoiceBackendPreference::Auto;
    };
    match value
        .get("voice")
        .and_then(|voice| voice.get("backend"))
        .and_then(Value::as_str)
    {
        Some("whispercpp") => VoiceBackendPreference::WhisperCpp,
        Some("openai-api") => VoiceBackendPreference::OpenAiApi,
        Some("auto") => VoiceBackendPreference::Auto,
        _ => VoiceBackendPreference::Auto,
    }
}

fn probe_recorder_backend(
    path_env: Option<&OsStr>,
    path_ext_env: Option<&OsStr>,
) -> RecorderBackend {
    if binary_on_path("sox", path_env, path_ext_env) {
        return RecorderBackend::Sox;
    }
    if binary_on_path("arecord", path_env, path_ext_env) {
        return RecorderBackend::Arecord;
    }
    if binary_on_path("ffmpeg", path_env, path_ext_env) {
        return RecorderBackend::Ffmpeg;
    }
    RecorderBackend::None
}

fn locate_whispercpp_binary(
    path_env: Option<&OsStr>,
    path_ext_env: Option<&OsStr>,
) -> Option<WhisperCppBinary> {
    if binary_on_path("whisper-cli", path_env, path_ext_env) {
        return Some(WhisperCppBinary::WhisperCli);
    }
    if binary_on_path("whisper", path_env, path_ext_env) {
        return Some(WhisperCppBinary::Whisper);
    }
    None
}

fn binary_on_path(name: &str, path_env: Option<&OsStr>, path_ext_env: Option<&OsStr>) -> bool {
    let Some(path_env) = path_env else {
        return false;
    };
    let extensions = path_extensions(path_ext_env);
    for dir in env::split_paths(path_env) {
        if dir.as_os_str().is_empty() {
            continue;
        }
        for extension in &extensions {
            if dir.join(format!("{name}{extension}")).is_file() {
                return true;
            }
        }
    }
    false
}

#[cfg(windows)]
fn path_extensions(path_ext_env: Option<&OsStr>) -> Vec<String> {
    path_ext_env
        .and_then(OsStr::to_str)
        .unwrap_or(".EXE;.CMD;.BAT")
        .split(';')
        .filter(|extension| !extension.is_empty())
        .map(str::to_string)
        .collect()
}

#[cfg(not(windows))]
fn path_extensions(_path_ext_env: Option<&OsStr>) -> Vec<String> {
    vec![String::new()]
}

fn format_voice_diagnostics(runtime: &VoiceRuntime) -> String {
    let whispercpp = runtime
        .whispercpp_binary
        .map(|binary| burin_tui_util::localized_format!("yes ({binary})", binary = binary))
        .unwrap_or_else(|| "no".to_string());
    burin_tui_util::localized_format!("/voice: backend preference = {}\n/voice: recorder backend  = {}\n/voice: whisper.cpp on PATH = {}\n/voice: OPENAI_API_KEY set  = {}",
        runtime.backend_preference,
        runtime.recorder_backend,
        whispercpp,
        yes_no(runtime.openai_key_available))
}

fn format_gated_response(runtime: &VoiceRuntime) -> String {
    [
        burin_tui_util::localization::translate("/voice (Whisper transcription input) is gated behind BURIN_TUI_VOICE_ENABLED=1.")
            .to_string(),
        String::new(),
        burin_tui_util::localization::translate("Interactive recording (hold Space, release to stop) is pending; this command currently")
            .to_string(),
        burin_tui_util::localization::translate("reports backend readiness so you can verify the environment before the overlay ships.")
            .to_string(),
        String::new(),
        format_voice_diagnostics(runtime),
        String::new(),
        burin_tui_util::localization::translate("To use the local backend, install whisper.cpp (`brew install whisper-cpp` on macOS, or build from https://github.com/ggerganov/whisper.cpp).").to_string(),
        burin_tui_util::localization::translate("To use the OpenAI backend, export OPENAI_API_KEY before launching the TUI.").to_string(),
        String::new(),
        burin_tui_util::localization::translate("Pin a backend with ~/.burin/config.json:").to_string(),
        r#"  { "voice": { "backend": "whispercpp" } }"#.to_string(),
    ]
    .join("\n")
}

fn format_enabled_response(runtime: &VoiceRuntime) -> String {
    [
        burin_tui_util::localization::translate(
            "/voice recording is enabled, but the interactive recorder overlay is still pending.",
        )
        .to_string(),
        String::new(),
        format_voice_diagnostics(runtime),
        String::new(),
        burin_tui_util::localization::translate("Use /voice status to inspect backend readiness.")
            .to_string(),
    ]
    .join("\n")
}

fn format_voice_help(runtime: &VoiceRuntime) -> String {
    [
        burin_tui_util::localization::translate("Usage: /voice [status|diag|diagnose]").to_string(),
        String::new(),
        format_voice_diagnostics(runtime),
    ]
    .join("\n")
}

fn yes_no(value: bool) -> &'static str {
    if value {
        burin_tui_util::localization::translate("yes")
    } else {
        burin_tui_util::localization::translate("no")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsString;
    use std::fs;

    #[test]
    fn the_backend_leaf_is_listed_in_the_config_registry() {
        assert_eq!(
            burin_tui_util::config_schema::registry_leaf_paths("voice")
                .into_iter()
                .collect::<Vec<_>>(),
            ["voice.backend"],
            "voice.backend is the only voice key; keep spec/config-schema.json in step"
        );
    }

    #[test]
    fn parses_voice_backend_preference_from_shared_config() {
        assert_eq!(
            parse_voice_backend_preference(r#"{ "voice": { "backend": "whispercpp" } }"#),
            VoiceBackendPreference::WhisperCpp
        );
        assert_eq!(
            parse_voice_backend_preference(r#"{ "voice": { "backend": "openai-api" } }"#),
            VoiceBackendPreference::OpenAiApi
        );
        assert_eq!(
            parse_voice_backend_preference(r#"{ "voice": { "backend": "bogus" } }"#),
            VoiceBackendPreference::Auto
        );
        assert_eq!(
            parse_voice_backend_preference("not json"),
            VoiceBackendPreference::Auto
        );
    }

    #[test]
    fn formats_gated_diagnostics_without_full_recorder_claim() {
        let runtime = VoiceRuntime {
            enabled: false,
            backend_preference: VoiceBackendPreference::Auto,
            recorder_backend: RecorderBackend::Ffmpeg,
            whispercpp_binary: Some(WhisperCppBinary::WhisperCli),
            openai_key_available: false,
        };

        let notice = run_voice_command_with_runtime(&[], &runtime);

        assert!(notice.contains("gated behind BURIN_TUI_VOICE_ENABLED=1"));
        assert!(notice.contains("/voice: recorder backend  = ffmpeg"));
        assert!(notice.contains("/voice: whisper.cpp on PATH = yes (whisper-cli)"));
        assert!(!notice.contains("not yet wired in the Rust TUI"));
    }

    #[test]
    fn enabled_status_reports_only_capabilities() {
        let runtime = VoiceRuntime {
            enabled: true,
            backend_preference: VoiceBackendPreference::OpenAiApi,
            recorder_backend: RecorderBackend::None,
            whispercpp_binary: None,
            openai_key_available: true,
        };

        let notice = run_voice_command_with_runtime(&["status".to_string()], &runtime);

        assert_eq!(
            notice,
            "/voice: backend preference = openai-api\n\
             /voice: recorder backend  = none\n\
             /voice: whisper.cpp on PATH = no\n\
             /voice: OPENAI_API_KEY set  = yes"
        );
    }

    #[test]
    fn probes_path_in_recorder_priority_order() {
        let temp = tempfile::tempdir().expect("tempdir");
        for name in ["ffmpeg", "sox", "whisper"] {
            fs::write(temp.path().join(name), "").expect("fake binary");
        }
        let path = OsString::from(temp.path().as_os_str());

        assert_eq!(
            probe_recorder_backend(Some(path.as_os_str()), None),
            RecorderBackend::Sox
        );
        assert_eq!(
            locate_whispercpp_binary(Some(path.as_os_str()), None),
            Some(WhisperCppBinary::Whisper)
        );
    }
}
