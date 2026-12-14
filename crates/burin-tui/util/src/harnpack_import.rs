//! Shared `.harnpack` import + run support.
//!
//! The IDE owns its native trust modal, but the backing contract is common:
//! preview the bundle with Harn, require an explicit per-bundle unsigned-pack
//! decision, run the bundle through Harn, and persist the receipt under the
//! project `.burin/receipts` directory.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use time::format_description::well_known::Rfc3339;
use time::OffsetDateTime;

use crate::harn_driver::{find_harn_binary, parse_harn_json_payload, usage_err};
use crate::paths;

const TRUST_VERSION: u32 = 1;
const UNSIGNED_KEY_ID_PREFIX: &str = "__unsigned__:";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImportPackOptions {
    pub allow_unsigned: bool,
    pub remember_unsigned: bool,
    pub trigger_id: Option<String>,
    pub event_id: Option<String>,
}

impl ImportPackOptions {
    fn allows_unsigned(&self) -> bool {
        self.allow_unsigned || self.remember_unsigned
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ImportPackRequest {
    pack: String,
    options: ImportPackOptions,
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ImportPackOutcome {
    pub bundle_id: String,
    pub bundle_version: String,
    pub workflow_id: String,
    pub workflow_version: i64,
    pub graph_digest: String,
    pub validation_valid: bool,
    pub trigger_count: usize,
    pub connector_count: usize,
    pub node_count: usize,
    pub edge_count: usize,
    pub receipt_status: String,
    pub run_id: String,
    pub executed_node_count: usize,
    pub receipt_path: String,
    pub unsigned_previously_trusted: bool,
    pub unsigned_remembered: bool,
}

/// Parse `/import-pack` / `burin headless import-pack` argv, run the shared
/// import flow, and return a structured outcome.
pub fn run_import_pack_command(project_root: &str, args: &[String]) -> Result<ImportPackOutcome> {
    let request = parse_args(args)?;
    run_import_pack(project_root, &request.pack, &request.options)
}

/// Render the outcome as a compact notice for the interactive TUI.
#[must_use]
pub fn format_import_pack_notice(outcome: &ImportPackOutcome) -> String {
    let trust = if outcome.unsigned_remembered {
        " Unsigned trust remembered for this bundle."
    } else if outcome.unsigned_previously_trusted {
        " Existing unsigned trust entry was used."
    } else {
        ""
    };
    localized_format!("Imported harnpack {} v{}, workflow {} v{}, status {}, run {}, {}/{} nodes executed. Receipt saved to {}.{}",
        outcome.bundle_id,
        outcome.bundle_version,
        outcome.workflow_id,
        outcome.workflow_version,
        outcome.receipt_status,
        outcome.run_id,
        outcome.executed_node_count,
        outcome.node_count,
        outcome.receipt_path,
        trust)
}

/// Render a usage string shared by interactive and headless surfaces.
#[must_use]
pub fn import_pack_usage() -> &'static str {
    "Usage: /import-pack <bundle.harnpack> [--allow-unsigned|--remember-unsigned] \
     [--trigger-id <id>] [--event-id <id>]"
}

fn run_import_pack(
    project_root: &str,
    pack: &str,
    options: &ImportPackOptions,
) -> Result<ImportPackOutcome> {
    let pack_path = resolve_pack_path(project_root, pack)?;
    let preview = run_harn_json(
        project_root,
        &[
            "workflow",
            "preview",
            "--bundle",
            &pack_path.to_string_lossy(),
            "--json",
        ],
    )
    .with_context(|| format!("preview {}", pack_path.display()))?;
    let summary = PreviewSummary::from_value(&preview)?;
    let trust_path = trust_file_path()?;
    let mut trust_store = HarnpackTrustFile::load(&trust_path);
    let unsigned_previously_trusted = trust_store.is_unsigned_allowed(&summary.bundle_id);
    let unsigned_remembered = if !unsigned_previously_trusted {
        if !options.allows_unsigned() {
            bail!(
                "Refusing unsigned harnpack {} (bundle {}). Re-run with \
                 --allow-unsigned to allow once or --remember-unsigned to persist trust for this bundle.",
                pack_path.display(),
                summary.bundle_id
            );
        }
        if options.remember_unsigned {
            trust_store.trust_unsigned(&summary.bundle_id);
            trust_store
                .save(&trust_path)
                .with_context(|| format!("write {}", trust_path.display()))?;
            true
        } else {
            false
        }
    } else {
        false
    };

    let receipt_path = receipt_path(project_root, &summary);
    crate::burin_dir::ensure_project_burin_subdir(project_root, "receipts")
        .with_context(|| format!("create receipt directory for {}", receipt_path.display()))?;
    let mut run_args = vec![
        "workflow".to_string(),
        "run".to_string(),
        "--bundle".to_string(),
        pack_path.to_string_lossy().into_owned(),
        "--json".to_string(),
        "--receipt-out".to_string(),
        receipt_path.to_string_lossy().into_owned(),
    ];
    if let Some(trigger_id) = options
        .trigger_id
        .as_deref()
        .filter(|value| !value.is_empty())
    {
        run_args.push("--trigger-id".to_string());
        run_args.push(trigger_id.to_string());
    }
    if let Some(event_id) = options
        .event_id
        .as_deref()
        .filter(|value| !value.is_empty())
    {
        run_args.push("--event-id".to_string());
        run_args.push(event_id.to_string());
    }
    let run_arg_refs = run_args.iter().map(String::as_str).collect::<Vec<_>>();
    let receipt = run_harn_json(project_root, &run_arg_refs)
        .with_context(|| format!("run {}", pack_path.display()))?;
    let receipt_summary = ReceiptSummary::from_value(&receipt)?;

    Ok(ImportPackOutcome {
        bundle_id: summary.bundle_id,
        bundle_version: summary.bundle_version,
        workflow_id: summary.workflow_id,
        workflow_version: summary.workflow_version,
        graph_digest: summary.graph_digest,
        validation_valid: summary.validation_valid,
        trigger_count: summary.trigger_count,
        connector_count: summary.connector_count,
        node_count: summary.node_count,
        edge_count: summary.edge_count,
        receipt_status: receipt_summary.status,
        run_id: receipt_summary.run_id,
        executed_node_count: receipt_summary.executed_node_count,
        receipt_path: receipt_path.to_string_lossy().into_owned(),
        unsigned_previously_trusted,
        unsigned_remembered,
    })
}

fn parse_args(args: &[String]) -> Result<ImportPackRequest> {
    let mut pack: Option<String> = None;
    let mut options = ImportPackOptions {
        allow_unsigned: false,
        remember_unsigned: false,
        trigger_id: None,
        event_id: None,
    };
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        match arg.as_str() {
            "--allow-unsigned" => options.allow_unsigned = true,
            "--remember-unsigned" => options.remember_unsigned = true,
            "--trigger-id" => {
                index += 1;
                let Some(value) = args.get(index) else {
                    return Err(usage_err("--trigger-id requires a value"));
                };
                options.trigger_id = Some(value.clone());
            }
            "--event-id" => {
                index += 1;
                let Some(value) = args.get(index) else {
                    return Err(usage_err("--event-id requires a value"));
                };
                options.event_id = Some(value.clone());
            }
            "--help" | "-h" => return Err(usage_err(import_pack_usage())),
            other if other.starts_with('-') => {
                return Err(usage_err(&format!("Unknown /import-pack option: {other}")));
            }
            value => {
                if pack.is_some() {
                    return Err(usage_err(
                        "Usage: /import-pack accepts exactly one bundle path",
                    ));
                }
                pack = Some(value.to_string());
            }
        }
        index += 1;
    }
    if options.allow_unsigned && options.remember_unsigned {
        return Err(usage_err(
            "Choose either --allow-unsigned or --remember-unsigned, not both",
        ));
    }
    let Some(pack) = pack else {
        return Err(usage_err(import_pack_usage()));
    };
    Ok(ImportPackRequest { pack, options })
}

fn resolve_pack_path(project_root: &str, input: &str) -> Result<PathBuf> {
    if input.starts_with("http://") || input.starts_with("https://") {
        return Err(usage_err(
            "URL imports are not supported yet; download the .harnpack and pass its local path",
        ));
    }
    let expanded = if let Some(rest) = input.strip_prefix("~/") {
        let home =
            paths::home_dir().ok_or_else(|| usage_err("Could not resolve home directory"))?;
        home.join(rest)
    } else {
        PathBuf::from(input)
    };
    let path = if expanded.is_absolute() {
        expanded
    } else {
        Path::new(project_root).join(expanded)
    };
    let normalized = path
        .canonicalize()
        .with_context(|| format!("Workflow bundle not found: {}", path.display()))?;
    if !normalized.is_file() {
        return Err(anyhow!(
            "Workflow bundle is not a file: {}",
            normalized.display()
        ));
    }
    Ok(normalized)
}

fn run_harn_json(project_root: &str, args: &[&str]) -> Result<Value> {
    let binary = find_harn_binary(project_root).ok_or_else(|| {
        anyhow!("Harn binary not found. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY.")
    })?;
    let output = crate::harn_driver::run_harn_child(
        binary
            .command()
            .args(args)
            .current_dir(project_root)
            .env("HARN_PROJECT_ROOT", project_root)
            .env(
                "HARN_STATE_DIR",
                paths::prepare_harn_state_dir(project_root),
            )
            .env("TERM", "dumb"),
        None,
    )
    .with_context(|| format!("spawn {} {}", binary.display(), args.join(" ")))?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let status = output.status.code().unwrap_or(-1);
    match parse_harn_json_payload(&stdout) {
        Ok(value) => Ok(value),
        Err(error) if !output.status.success() => Err(anyhow!(
            "harn {} exited with status {status}: {}",
            args.join(" "),
            if stderr.trim().is_empty() {
                error.to_string()
            } else {
                stderr.trim().to_string()
            }
        )),
        Err(error) => Err(error),
    }
}

#[derive(Debug, PartialEq, Eq)]
struct PreviewSummary {
    bundle_id: String,
    bundle_version: String,
    workflow_id: String,
    workflow_version: i64,
    graph_digest: String,
    validation_valid: bool,
    trigger_count: usize,
    connector_count: usize,
    node_count: usize,
    edge_count: usize,
}

impl PreviewSummary {
    fn from_value(value: &Value) -> Result<Self> {
        Ok(Self {
            bundle_id: required_string(value, "bundle_id")?,
            bundle_version: required_string(value, "bundle_version")?,
            workflow_id: required_string(value, "workflow_id")?,
            workflow_version: value
                .get("workflow_version")
                .and_then(Value::as_i64)
                .unwrap_or_default(),
            graph_digest: required_string(value, "graph_digest")?,
            validation_valid: value
                .get("validation")
                .and_then(|validation| validation.get("valid"))
                .and_then(Value::as_bool)
                .unwrap_or(false),
            trigger_count: array_len(value, "triggers"),
            connector_count: array_len(value, "connectors"),
            node_count: array_len(value, "nodes"),
            edge_count: array_len(value, "edges"),
        })
    }
}

#[derive(Debug, PartialEq, Eq)]
struct ReceiptSummary {
    status: String,
    run_id: String,
    executed_node_count: usize,
}

impl ReceiptSummary {
    fn from_value(value: &Value) -> Result<Self> {
        Ok(Self {
            status: required_string(value, "status")?,
            run_id: required_string(value, "run_id")?,
            executed_node_count: array_len(value, "executed_nodes"),
        })
    }
}

fn required_string(value: &Value, field: &str) -> Result<String> {
    value
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(ToString::to_string)
        .ok_or_else(|| anyhow!("harn JSON payload missing non-empty `{field}`"))
}

fn array_len(value: &Value, field: &str) -> usize {
    value
        .get(field)
        .and_then(Value::as_array)
        .map(Vec::len)
        .unwrap_or_default()
}

/// Must match `ReceiptStore.harnpackReceiptExtension`. The IDE reader
/// ingests `.json` as a single-object harnpack receipt (bc#6557).
const HARNPACK_RECEIPT_EXTENSION: &str = "json";

fn receipt_path(project_root: &str, summary: &PreviewSummary) -> PathBuf {
    Path::new(project_root)
        .join(".burin")
        .join("receipts")
        .join(format!(
            "harnpack-{}-{}.{}",
            summary.bundle_id,
            graph_digest_short(&summary.graph_digest),
            HARNPACK_RECEIPT_EXTENSION
        ))
}

fn graph_digest_short(graph_digest: &str) -> String {
    graph_digest
        .rsplit_once(':')
        .map(|(_, hash)| hash)
        .unwrap_or(graph_digest)
        .chars()
        .take(12)
        .collect()
}

fn trust_file_path() -> Result<PathBuf> {
    paths::burin_home()
        .map(|home| home.join("harnpack-trust.json"))
        .ok_or_else(|| anyhow!("Could not resolve Burin home directory"))
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
struct HarnpackTrustFile {
    version: u32,
    entries: Vec<HarnpackTrustEntry>,
}

impl HarnpackTrustFile {
    fn load(path: &Path) -> Self {
        let Ok(data) = fs::read(path) else {
            return Self {
                version: TRUST_VERSION,
                entries: Vec::new(),
            };
        };
        serde_json::from_slice(&data).unwrap_or(Self {
            version: TRUST_VERSION,
            entries: Vec::new(),
        })
    }

    fn is_unsigned_allowed(&self, bundle_id: &str) -> bool {
        let key_id = unsigned_key_id(bundle_id);
        self.entries
            .iter()
            .any(|entry| entry.key_id == key_id && entry.allow_unsigned)
    }

    fn trust_unsigned(&mut self, bundle_id: &str) {
        let key_id = unsigned_key_id(bundle_id);
        let now = rfc3339_now();
        if let Some(entry) = self.entries.iter_mut().find(|entry| entry.key_id == key_id) {
            entry.last_seen_at = now;
            entry.allow_unsigned = true;
            entry.bundle_id = Some(bundle_id.to_string());
            return;
        }
        self.entries.push(HarnpackTrustEntry {
            key_id,
            fingerprint: None,
            first_seen_at: now.clone(),
            last_seen_at: now,
            allow_unsigned: true,
            bundle_id: Some(bundle_id.to_string()),
            publisher_id: None,
        });
    }

    fn save(&self, path: &Path) -> Result<()> {
        let parent = path
            .parent()
            .ok_or_else(|| anyhow!("trust file path has no parent: {}", path.display()))?;
        fs::create_dir_all(parent)
            .with_context(|| format!("create trust directory {}", parent.display()))?;
        secure_dir(parent)?;
        let data = serde_json::to_vec_pretty(self)?;
        write_owner_only(path, &data)?;
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct HarnpackTrustEntry {
    key_id: String,
    fingerprint: Option<String>,
    first_seen_at: String,
    #[serde(rename = "lastUsedAt")]
    last_seen_at: String,
    allow_unsigned: bool,
    bundle_id: Option<String>,
    publisher_id: Option<String>,
}

fn unsigned_key_id(bundle_id: &str) -> String {
    format!("{UNSIGNED_KEY_ID_PREFIX}{}", bundle_id.trim())
}

fn rfc3339_now() -> String {
    OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .unwrap_or_else(|_| "1970-01-01T00:00:00Z".to_string())
}

#[cfg(unix)]
fn secure_dir(path: &Path) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;

    fs::set_permissions(path, fs::Permissions::from_mode(0o700))
        .with_context(|| format!("chmod 0700 {}", path.display()))
}

#[cfg(not(unix))]
fn secure_dir(_path: &Path) -> Result<()> {
    Ok(())
}

#[cfg(unix)]
fn write_owner_only(path: &Path, data: &[u8]) -> Result<()> {
    use std::fs::OpenOptions;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};

    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)
        .with_context(|| format!("open {}", path.display()))?;
    file.write_all(data)
        .with_context(|| format!("write {}", path.display()))?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .with_context(|| format!("chmod 0600 {}", path.display()))
}

#[cfg(not(unix))]
fn write_owner_only(path: &Path, data: &[u8]) -> Result<()> {
    fs::write(path, data).with_context(|| format!("write {}", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_args_requires_one_pack_and_known_flags() {
        parse_args(&[]).expect_err("missing pack");

        let err = parse_args(&["a.harnpack".into(), "b.harnpack".into()]).expect_err("two packs");
        assert!(err.to_string().contains("exactly one bundle path"));

        let request = parse_args(&[
            "a.harnpack".into(),
            "--allow-unsigned".into(),
            "--trigger-id".into(),
            "manual".into(),
            "--event-id".into(),
            "evt-1".into(),
        ])
        .expect("parse");
        assert_eq!(request.pack, "a.harnpack");
        assert!(request.options.allow_unsigned);
        assert_eq!(request.options.trigger_id.as_deref(), Some("manual"));
        assert_eq!(request.options.event_id.as_deref(), Some("evt-1"));
    }

    #[test]
    fn parses_direct_and_enveloped_json_payloads() {
        let direct = parse_harn_json_payload(r#"{"bundle_id":"b"}"#).expect("direct");
        assert_eq!(direct["bundle_id"], "b");
        let enveloped = parse_harn_json_payload(
            "log line\n{\"schemaVersion\":1,\"ok\":true,\"data\":{\"bundle_id\":\"b\"}}",
        )
        .expect("enveloped");
        assert_eq!(enveloped["bundle_id"], "b");
    }

    #[test]
    fn trust_file_records_per_bundle_unsigned_decision() {
        let mut trust = HarnpackTrustFile {
            version: TRUST_VERSION,
            entries: Vec::new(),
        };
        assert!(!trust.is_unsigned_allowed("pack-a"));
        trust.trust_unsigned("pack-a");
        assert!(trust.is_unsigned_allowed("pack-a"));
        assert!(!trust.is_unsigned_allowed("pack-b"));
        assert_eq!(trust.entries[0].key_id, "__unsigned__:pack-a");
        assert_eq!(trust.entries[0].bundle_id.as_deref(), Some("pack-a"));
    }

    #[cfg(unix)]
    #[test]
    fn published_executable_is_immediately_runnable() {
        let temp = tempfile::TempDir::new().expect("temp");
        let bin = temp.path().join("probe");
        crate::test_exec::publish_shell_stub(&bin, "exit 0\n");
        let status = std::process::Command::new(&bin)
            .status()
            .expect("exec published probe");
        assert!(
            status.success(),
            "exec of a just-published file must not hit ETXTBSY"
        );
    }

    #[cfg(unix)]
    #[test]
    fn import_pack_invokes_preview_then_run_and_persists_trust() {
        let temp = tempfile::TempDir::new().expect("temp");
        let project = temp.path().join("project");
        fs::create_dir_all(&project).expect("project dir");
        let pack = project.join("fixture.harnpack");
        fs::write(&pack, "pack").expect("pack");
        let harn = temp.path().join("harn");
        let capture = temp.path().join("capture.txt");
        let script = format!(
            "for a in \"$@\"; do printf 'ARG:%s\\n' \"$a\" >> '{capture}'; done\n\
             printf 'END\\n' >> '{capture}'\n\
             case \"$*\" in\n\
             *\"workflow preview\"*)\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"bundle_id\":\"demo-pack\",\"bundle_version\":\"1.0.0\",\"workflow_id\":\"demo\",\"workflow_version\":2,\"graph_digest\":\"blake3:abcdef1234567890\",\"validation\":{{\"valid\":true}},\"triggers\":[{{}}],\"connectors\":[],\"nodes\":[{{}},{{}}],\"edges\":[{{}}]}}}}'\n\
               ;;\n\
             *\"workflow run\"*)\n\
               receipt=''\n\
               prev=''\n\
               for a in \"$@\"; do\n\
                 if [ \"$prev\" = '--receipt-out' ]; then receipt=\"$a\"; fi\n\
                 prev=\"$a\"\n\
               done\n\
               mkdir -p \"$(dirname \"$receipt\")\"\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-1\",\"executed_nodes\":[{{}}]}}}}' > \"$receipt\"\n\
               printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"status\":\"completed\",\"run_id\":\"run-1\",\"executed_nodes\":[{{}}]}}}}'\n\
               ;;\n\
             *) exit 64 ;;\n\
             esac\n",
            capture = capture.display()
        );
        crate::test_exec::publish_shell_stub(&harn, &script);

        let _guard =
            crate::test_env::EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY", "BURIN_HOME"]);
        std::env::set_var("BURIN_HARN_BINARY", &harn);
        std::env::set_var("BURIN_HOME", temp.path().join("burin-home"));
        let outcome = run_import_pack_command(
            &project.to_string_lossy(),
            &["fixture.harnpack".into(), "--remember-unsigned".into()],
        )
        .expect("import pack");
        assert_eq!(outcome.bundle_id, "demo-pack");
        assert_eq!(outcome.run_id, "run-1");
        assert!(outcome.unsigned_remembered);
        assert!(Path::new(&outcome.receipt_path).is_file());
        assert!(outcome
            .receipt_path
            .ends_with(".burin/receipts/harnpack-demo-pack-abcdef123456.json"));

        let trust = fs::read_to_string(temp.path().join("burin-home/harnpack-trust.json"))
            .expect("trust file");
        assert!(trust.contains("__unsigned__:demo-pack"));
        let capture = fs::read_to_string(capture).expect("capture");
        assert!(capture.contains("ARG:workflow\nARG:preview"));
        assert!(capture.contains("ARG:workflow\nARG:run"));
        assert!(capture.contains("ARG:--receipt-out"));
    }
}
