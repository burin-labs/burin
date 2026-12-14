//! The `externalActions` block of `~/.burin/config.json` is owned here, so this
//! crate holds its typed view to `spec/config-schema.json`, the registry the
//! help center's settings-file page is generated from. Add a field to
//! `UserPolicy` or a row to the registry without the other and this fails
//! naming the path.

use std::collections::BTreeSet;

use burin_tui_external_actions::UserPolicy;
use burin_tui_util::config_schema::{leaf_paths, registry_leaf_paths};

#[test]
fn external_actions_block_matches_the_registry() {
    let serialized = serde_json::to_value(UserPolicy::default()).expect("policy serializes");
    let code = leaf_paths("externalActions", &serialized);
    let registry: BTreeSet<String> = registry_leaf_paths("externalActions");
    let missing_rows: Vec<_> = code.difference(&registry).collect();
    let stale_rows: Vec<_> = registry.difference(&code).collect();
    assert!(
        missing_rows.is_empty() && stale_rows.is_empty(),
        "externalActions: code writes keys the registry lacks {missing_rows:?}; \
         registry lists keys the code never writes {stale_rows:?}. \
         Update spec/config-schema.json and run pnpm run codegen:config-reference."
    );
}
