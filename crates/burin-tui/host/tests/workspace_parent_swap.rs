#![cfg(unix)]

#[path = "../../durable-file/tests/support/mod.rs"]
mod support;

use burin_tui_host::BurinHostResponder;
use burin_tui_protocol::{HostResponder, HostResponse};
use serde_json::json;
use sha2::{Digest, Sha256};

#[test]
fn workspace_edit_anchors_effects_across_parent_substitution() {
    support::run("workspace_edit_child");
}

#[test]
fn workspace_edit_child() {
    support::child(
        |path| {
            let responder = BurinHostResponder::new(path.parent().unwrap().to_path_buf());
            let response = responder.respond("host/call", &json!({
            "name": "workspace.compare_swap_text",
            "args": {
                    "path": "proof.json",
                "content": "authorized replacement",
                "expected_hash": format!("sha256:{}", hex::encode(Sha256::digest(b"original source")))
            }
        }));
            let HostResponse::Ok(value) = response else {
                panic!("host call failed: {response:?}")
            };
            if value["success"] == true {
                assert_eq!(value["result"], "applied");
                Ok(())
            } else {
                assert_eq!(value["result"], "failed");
                let applied = std::env::var("BURIN_PARENT_SWAP_PHASE").unwrap() == "publication";
                assert_eq!(
                    value["bytes_written"],
                    if applied {
                        b"authorized replacement".len()
                    } else {
                        0
                    }
                );
                assert_eq!(
                    value["after_sha256"],
                    format!(
                        "sha256:{}",
                        hex::encode(Sha256::digest(if applied {
                            b"authorized replacement".as_slice()
                        } else {
                            b"original source".as_slice()
                        }))
                    )
                );
                Err(value["message"].as_str().unwrap().to_string())
            }
        },
        false,
    );
}
