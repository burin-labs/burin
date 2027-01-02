//! `workspace.*` builtins: the project root fact and the hash-guarded text
//! write that mirrors the Swift IDE's `handleFSCompareSwapText`.
//!
//! Split out of `lib.rs` (#6591).

use std::path::{Path, PathBuf};

use burin_tui_protocol::HostResponse;
use serde_json::{json, Value};

use super::{unsupported_host_call, BurinHostResponder};

fn content_hash_label(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    format!("sha256:{}", hex::encode(Sha256::digest(bytes)))
}

impl BurinHostResponder {
    pub(super) fn dispatch_workspace(&self, op: &str, args: &Value) -> HostResponse {
        match op {
            "project_root" => HostResponse::Ok(json!(self.project_root.to_string_lossy())),
            // The responder canonicalizes its root, so it has no other spelling.
            "project_root_aliases" => HostResponse::Ok(json!([])),
            "compare_swap_text" => self.compare_swap_text(args),
            "keep_for_review" => {
                if let Some(path) = args.get("path").and_then(Value::as_str) {
                    let mut folders = vec![self.project_root.clone()];
                    folders.extend(self.mounted_folders());
                    let written = args.get("written").and_then(Value::as_bool) == Some(true);
                    self.controls.keep_for_review(&folders, path, written);
                }
                HostResponse::Ok(Value::Null)
            }
            _ => unsupported_host_call(&format!("workspace.{op}")),
        }
    }

    /// Hash-guarded text write matching Swift `handleFSCompareSwapText` /
    /// `CoreToolExecutor.contentHashLabel` (`sha256:<hex>`).
    fn compare_swap_text(&self, args: &Value) -> HostResponse {
        let Some(path) = args.get("path").and_then(Value::as_str) else {
            return HostResponse::Ok(json!({
                "success": false,
                "result": "failed",
                "message": "missing path, content, or expected_hash",
            }));
        };
        let Some(content) = args.get("content").and_then(Value::as_str) else {
            return HostResponse::Ok(json!({
                "success": false,
                "result": "failed",
                "message": "missing path, content, or expected_hash",
            }));
        };
        let Some(expected_hash) = args.get("expected_hash").and_then(Value::as_str) else {
            return HostResponse::Ok(json!({
                "success": false,
                "result": "failed",
                "message": "missing path, content, or expected_hash",
            }));
        };

        let full_path = if Path::new(path).is_absolute() {
            PathBuf::from(path)
        } else {
            self.project_root.join(path)
        };
        // The assistant also writes inside the consented folders this session
        // mounted; nowhere else.
        let mounted = self.config.consented_folders
            && self
                .mounted_folders()
                .iter()
                .any(|folder| full_path.starts_with(folder));
        if !full_path.starts_with(&self.project_root) && !mounted {
            return HostResponse::Ok(json!({
                "success": false,
                "result": "failed",
                "message": format!("path escapes project root: {path}"),
            }));
        }

        let current_bytes = match burin_tui_durable_file::read(&full_path) {
            Ok(bytes) => bytes,
            Err(_) => {
                return HostResponse::Ok(json!({
                    "success": false,
                    "result": "failed",
                    "message": format!(
                        "Guarded edit requires an existing file at {path}. No bytes were written."
                    ),
                }));
            }
        };
        let current_hash = content_hash_label(&current_bytes);
        let after_bytes = content.as_bytes();
        let after_hash = content_hash_label(after_bytes);
        if current_hash != expected_hash {
            return HostResponse::Ok(json!({
                "success": false,
                "result": "stale_base",
                "stale_base": true,
                "current_hash": current_hash,
                "before_sha256": current_hash,
                "after_sha256": after_hash,
                "expected_hash": expected_hash,
                "bytes_written": 0,
                "message": "The file changed after the anchored read. Re-read it before retrying; no bytes were written.",
            }));
        }
        if current_bytes == after_bytes {
            return HostResponse::Ok(json!({
                "success": true,
                "result": "no_op",
                "stale_base": false,
                "current_hash": current_hash,
                "before_sha256": current_hash,
                "after_sha256": after_hash,
                "expected_hash": expected_hash,
                "bytes_written": 0,
                "message": format!("No content change for {path}"),
            }));
        }
        // `user_file` because this is the user's own source, not Burin's state:
        // a file Burin creates for them has to land at the mode their editor
        // would use, and an existing file has to keep its mode — including the
        // executable bit on a script.
        match burin_tui_durable_file::Replace::new(&full_path)
            .user_file()
            .bytes(after_bytes)
        {
            Ok(()) => HostResponse::Ok(json!({
                "success": true,
                "result": "applied",
                "stale_base": false,
                "current_hash": current_hash,
                "before_sha256": current_hash,
                "after_sha256": after_hash,
                "expected_hash": expected_hash,
                "bytes_written": after_bytes.len(),
                "message": format!("Wrote {path}"),
            })),
            Err(error) => {
                // A directory flush/identity failure happens after rename.
                // Preserve that known effect even though publication could
                // not be confirmed at the requested path.
                let applied = error.publication == burin_tui_durable_file::Publication::Applied;
                let uncertain =
                    error.publication == burin_tui_durable_file::Publication::Indeterminate;
                HostResponse::Ok(json!({
                    "success": false,
                    "result": "failed",
                    "current_hash": current_hash,
                    "before_sha256": current_hash,
                    "after_sha256": if uncertain { None } else if applied { Some(&after_hash) } else { Some(&current_hash) },
                    "expected_hash": expected_hash,
                    "bytes_written": if uncertain { None } else { Some(if applied { after_bytes.len() } else { 0 }) },
                    "message": if applied {
                        format!("Replacement applied in the original directory, but publication could not be confirmed for {path}: {error}. Re-read before retrying.")
                    } else if uncertain {
                        format!("The platform may have displaced the original file for {path}: {error}. Inspect before retrying.")
                    } else {
                        format!("failed to write {path}: {error}")
                    },
                }))
            }
        }
    }
}
