//! Exercise the production writer, including failed input and an absent output.

use std::{fs, path::Path, process::Command};

fn generate(catalog: &Path, output: &Path) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_generate-selector-routes"))
        .arg(catalog)
        .arg(output)
        .output()
        .expect("start selector projection writer")
}

#[test]
fn production_writer_recreates_current_bytes_and_refuses_bad_input_without_writing() {
    let resources =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Sources/BurinCore/Resources");
    let catalog = resources.join("provider-catalog/provider-catalog.json");
    let expected = fs::read(resources.join("selector-routes.generated.json"))
        .expect("read committed projection");
    let document: serde_json::Value = serde_json::from_slice(&expected).expect("projection JSON");
    assert!(
        document["routes"]
            .as_array()
            .expect("route population")
            .len()
            > 400
    );
    let scratch = tempfile::tempdir().expect("private generator fixture");
    let output = scratch.path().join("routes.json");
    assert!(!output.exists());
    let generated = generate(&catalog, &output);
    assert!(
        generated.status.success(),
        "{}",
        String::from_utf8_lossy(&generated.stderr)
    );
    assert_eq!(fs::read(&output).expect("new output"), expected);

    let malformed = scratch.path().join("malformed.json");
    fs::write(&malformed, b"not a catalog").expect("malformed fixture");
    for invalid in [scratch.path().join("missing.json"), malformed] {
        let refused = generate(&invalid, &output);
        assert!(!refused.status.success(), "invalid catalog must refuse");
        assert_eq!(fs::read(&output).expect("preserved output"), expected);
        let absent = scratch.path().join("must-not-appear.json");
        assert!(!generate(&invalid, &absent).status.success());
        assert!(!absent.exists(), "invalid input must not create an output");
    }
}
