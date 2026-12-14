//! Exercise the native engine's linked parsers for the product's JVM catalog.

use std::collections::BTreeSet;
use std::time::Duration;

use serde_json::Value;

mod common;

harn_hostlib::process_guardian_test_fixture!();

const FIXTURES: [(&str, &str, &str); 3] = [
    (
        "java",
        "Widget.java",
        "class Widget { int value() { return 7; } }\n",
    ),
    (
        "kotlin",
        "Widget.kt",
        "class Widget {\n    fun value(): Int {\n        return 7\n    }\n}\n",
    ),
    (
        "scala",
        "Widget.scala",
        "class Widget { def value(): Int = { 7 } }\n",
    ),
];

#[tokio::test(flavor = "multi_thread")]
async fn catalog_jvm_languages_parse_in_the_native_engine() {
    let catalog: Value = serde_json::from_str(include_str!(
        "../../../../spec/language-catalog/manifest.json"
    ))
    .expect("language catalog");
    let advertised: BTreeSet<_> = catalog["profiles"]
        .as_array()
        .expect("catalog profiles")
        .iter()
        .filter(|profile| {
            profile["path"]
                .as_str()
                .is_some_and(|p| p.starts_with("jvm/"))
        })
        .map(|profile| profile["id"].as_str().expect("language id"))
        .collect();
    assert!(!advertised.is_empty(), "JVM catalog must not be empty");
    assert_eq!(advertised, FIXTURES.iter().map(|(id, _, _)| *id).collect());

    // Check both target projections even when this test runs on only one OS.
    let manifest: toml::Value =
        toml::from_str(include_str!("../Cargo.toml")).expect("engine Cargo manifest");
    for target in [
        "cfg(target_os = \"macos\")",
        "cfg(not(target_os = \"macos\"))",
    ] {
        let features = manifest["target"][target]["dependencies"]["harn-hostlib"]["features"]
            .as_array()
            .expect("hostlib features");
        assert!(
            features
                .iter()
                .any(|feature| feature.as_str() == Some("grammar-jvm")),
            "{target} must link the JVM parsers"
        );
    }

    let project = tempfile::TempDir::new().expect("fixture project");
    let mut calls = Vec::new();
    for (id, name, source) in FIXTURES {
        let path = project.path().join(name);
        std::fs::write(&path, source).expect("write source fixture");
        calls.push(format!(
            "{id}: harness.ast.parse_file({{path: {}}})",
            serde_json::to_string(&path).expect("fixture path")
        ));
    }
    let invalid = project.path().join("Invalid.java");
    std::fs::write(&invalid, "public class {\n").expect("write invalid Java");
    calls.push(format!(
        "invalid: harness.ast.parse_file({{path: {}}})",
        serde_json::to_string(&invalid).expect("invalid fixture path")
    ));
    let pipeline = format!(
        "fn main(harness: Harness) {{\n\
           const result = json_stringify({{{}}})\n\
           harness.runtime.emit_response({{text: result}})\n\
           return result\n\
         }}",
        calls.join(",\n")
    );
    let (result, host_methods) = common::run_engine_probe(
        project.path().to_str().expect("project path"),
        &pipeline,
        "parse the JVM fixtures",
        Duration::from_secs(60),
    )
    .await;
    assert!(!host_methods.iter().any(|method| method == "builtin_call"));
    for (id, _, source) in FIXTURES {
        let parsed = &result[id];
        assert_eq!(parsed["language"], id, "{id}: {parsed}");
        assert_eq!(parsed["had_errors"], false, "{id}: {parsed}");
        let nodes = parsed["nodes"].as_array().expect("actual parsed nodes");
        assert!(nodes.len() > 2, "{id} must return a populated syntax tree");
        assert_eq!(nodes[0]["end_byte"], source.len(), "{id}: {parsed}");
    }
    assert_eq!(result["invalid"]["language"], "java");
    assert_eq!(
        result["invalid"]["had_errors"], true,
        "the same parser must detect malformed Java: {result}"
    );
}
