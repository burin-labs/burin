//! The registry of every key in `~/.burin/config.json`.
//!
//! `spec/config-schema.json` is the one owner of the file's shape: the help
//! center's settings-file page is generated from it, and the Rust and Swift
//! typed views are held to it by parity tests. This module is the Rust side's
//! read of the registry; it exists so those tests can ask "which leaf paths
//! does the registry list under this block?" and compare that to what a
//! fully-populated config struct serializes to.
//!
//! A config struct that gains a field without a registry row fails its crate's
//! parity test, which is the mechanism that keeps a two-writer file from
//! growing undocumented keys.

use std::collections::BTreeSet;

use serde_json::Value;

const REGISTRY: &str = include_str!("../../../../spec/config-schema.json");

/// Every dotted leaf path the registry lists whose first segment is `block`.
pub fn registry_leaf_paths(block: &str) -> BTreeSet<String> {
    let registry: Value = serde_json::from_str(REGISTRY).expect("spec/config-schema.json parses");
    registry["blocks"]
        .as_array()
        .expect("registry has blocks")
        .iter()
        .filter(|entry| entry["key"] == block)
        .flat_map(|entry| entry["keys"].as_array().expect("block has keys"))
        .map(|key| key["path"].as_str().expect("key has a path").to_string())
        .collect()
}

/// Transaction-owned fields have no editable Settings row.
pub fn registry_managed_paths(block: &str) -> BTreeSet<String> {
    let registry: Value = serde_json::from_str(REGISTRY).expect("spec/config-schema.json parses");
    registry["blocks"]
        .as_array()
        .expect("registry has blocks")
        .iter()
        .filter(|entry| entry["key"] == block)
        .flat_map(|entry| entry["keys"].as_array().expect("block has keys"))
        .filter(|key| key["managed"] == true)
        .map(|key| key["path"].as_str().expect("key has a path").to_string())
        .collect()
}

/// The registry's declared default for one dotted leaf path, if it lists one.
///
/// A `null` default means "absent until written". A key whose product default
/// is a real value states it here, and the owning crate's test pins its typed
/// constant to this row so the two surfaces cannot drift to different numbers.
pub fn registry_default(path: &str) -> Option<Value> {
    let registry: Value = serde_json::from_str(REGISTRY).expect("spec/config-schema.json parses");
    registry["blocks"]
        .as_array()
        .expect("registry has blocks")
        .iter()
        .flat_map(|entry| entry["keys"].as_array().expect("block has keys"))
        .find(|key| key["path"] == path)
        .and_then(|key| key.get("default").cloned())
}

/// The values the registry admits for one enum-typed leaf path, in registry
/// order, or `None` when the path is absent or is not an enum.
///
/// This exists so an owning crate can hold its own enum to the registry's list
/// instead of the two drifting. The failure it prevents is not a compile error
/// in either direction: a product choice the code accepts and the registry does
/// not list is undocumented, and one the registry lists and the code cannot
/// parse is unreachable. bc#8381 was the second: the `review` profile had a
/// registry row and a generated mapping, and the settings list beside them
/// still offered two values.
pub fn registry_enum_values(path: &str) -> Option<Vec<String>> {
    let registry: Value = serde_json::from_str(REGISTRY).expect("spec/config-schema.json parses");
    registry["blocks"]
        .as_array()
        .expect("registry has blocks")
        .iter()
        .flat_map(|entry| entry["keys"].as_array().expect("block has keys"))
        .find(|key| key["path"] == path)
        .filter(|key| key["type"] == "enum")
        .and_then(|key| key["values"].as_array())
        .map(|values| {
            values
                .iter()
                .map(|value| {
                    value
                        .as_str()
                        .expect("an enum row's values are strings")
                        .to_string()
                })
                .collect()
        })
}

/// Dotted paths of every scalar or array leaf under `value`, rooted at `prefix`.
///
/// Arrays are leaves: `connectedServices.enabled` is one setting whose value
/// is a list, not a setting per element.
pub fn leaf_paths(prefix: &str, value: &Value) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    collect_leaves(prefix, value, &mut out);
    out
}

fn collect_leaves(prefix: &str, value: &Value, out: &mut BTreeSet<String>) {
    match value {
        Value::Object(map) if !map.is_empty() => {
            for (key, child) in map {
                collect_leaves(&format!("{prefix}.{key}"), child, out);
            }
        }
        _ => {
            out.insert(prefix.to_string());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn registry_parses_and_lists_the_shared_blocks() {
        for block in [
            "modelSelection",
            "agent",
            "notifications",
            "sessionTitles",
            "permissions",
            "connectedServices",
            "githubCliLogin",
            "externalActions",
            "tui",
        ] {
            assert!(!registry_leaf_paths(block).is_empty(), "{block} has rows");
        }
        assert!(registry_leaf_paths("noSuchBlock").is_empty());
    }

    #[test]
    fn leaves_are_scalars_and_arrays_with_dotted_paths() {
        let value = json!({"a": {"b": true, "c": [1, 2]}, "d": null});
        let paths: Vec<_> = leaf_paths("root", &value).into_iter().collect();
        assert_eq!(paths, ["root.a.b", "root.a.c", "root.d"]);
    }
}
