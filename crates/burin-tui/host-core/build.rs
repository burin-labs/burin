use std::{env, fs, path::PathBuf};

fn main() {
    let schema_path = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap())
        .join("../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.schema.json");
    println!("cargo:rerun-if-changed={}", schema_path.display());
    let schema: serde_json::Value =
        serde_json::from_slice(&fs::read(schema_path).unwrap()).unwrap();
    let properties = &schema["properties"];
    let version = u32::try_from(properties["schema_version"]["const"].as_u64().unwrap()).unwrap();
    let identity = properties["schema"]["const"].as_str().unwrap();
    let output = format!(
        "const CATALOG_SCHEMA_VERSION: u32 = {version};\nconst CATALOG_SCHEMA_ID: &str = {};\n",
        serde_json::to_string(identity).unwrap(),
    );
    fs::write(
        PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("catalog_identity.rs"),
        output,
    )
    .unwrap();
}
