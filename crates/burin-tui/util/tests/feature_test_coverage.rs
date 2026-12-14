//! Every feature this crate declares gates code, and that code's tests compile
//! only when the feature is on. No fast-lane consumer enables the product
//! features, so a workspace `cargo test` over the default members builds this
//! crate without them and silently skips their tests (#9543). The crate's own
//! dev-dependency on itself is the one place that turns them on for every test
//! build, so it must name every declared feature.
//!
//! Falsifier: add a `[features]` entry without adding it to the self
//! dev-dependency, and this test fails naming the feature.

use std::collections::BTreeSet;

#[test]
fn self_dev_dependency_enables_every_declared_feature() {
    let manifest: toml::Table = include_str!("../Cargo.toml")
        .parse()
        .expect("burin-tui-util Cargo.toml parses");
    let declared: BTreeSet<&str> = manifest["features"]
        .as_table()
        .expect("[features] table")
        .keys()
        .map(String::as_str)
        .filter(|name| *name != "default")
        .collect();
    let tested: BTreeSet<&str> = manifest["dev-dependencies"]["burin-tui-util"]["features"]
        .as_array()
        .expect("self dev-dependency lists features")
        .iter()
        .map(|feature| feature.as_str().expect("feature name is a string"))
        .collect();
    assert!(!declared.is_empty(), "no features read from the manifest");
    let untested: Vec<&str> = declared.difference(&tested).copied().collect();
    assert!(
        untested.is_empty(),
        "features whose gated tests no test build enables: {untested:?}; add them to the \
         burin-tui-util self dev-dependency in util/Cargo.toml"
    );
}
