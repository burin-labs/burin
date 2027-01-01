use super::model_catalog_selector::require_active_model;
use super::*;
use serde::Deserialize;

#[test]
fn automatic_local_resolution_reads_inventory_but_explicit_pins_do_not() {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let env = crate::test_env::EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "BURIN_LOCAL_INVENTORY_TEST_URL",
    ]);
    env.remove("HARN_LLM_PROVIDER");
    env.remove("HARN_LLM_MODEL");
    let project = tempfile::tempdir().unwrap();
    crate::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    env.set(
        "BURIN_LOCAL_INVENTORY_TEST_URL",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let mut raw: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    raw["providers"]
        .as_array_mut()
        .unwrap()
        .retain(|p| p["id"] == "ollama");
    raw["variants"] = serde_json::json!([]);
    raw["providers"][0]["endpoint"]["base_url_env"] =
        serde_json::json!("BURIN_LOCAL_INVENTORY_TEST_URL");
    let catalog: ProviderCatalog = serde_json::from_value(raw.clone()).unwrap();
    let preferred = catalog.default_model().unwrap();
    let served = catalog
        .models
        .iter()
        .find(|model| {
            model.provider == "ollama"
                && model.id != preferred.model_id
                && require_active_model(model, &model.id).is_ok()
        })
        .unwrap()
        .id
        .clone();
    let path = crate::paths::project_provider_catalog_path(project.path().to_str().unwrap());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(&path, raw.to_string()).unwrap();
    let root = project.path().to_str().unwrap();
    let explicit = resolve_model(root, Some(&format!("ollama:{}", preferred.model_id))).unwrap();
    assert_eq!(explicit.model_id, preferred.model_id);
    let served_response = served.clone();
    let server = std::thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let (mut socket, _) = loop {
            match listener.accept() {
                Ok(connection) => break connection,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(
                        std::time::Instant::now() < deadline,
                        "inventory was never requested"
                    );
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
                Err(error) => panic!("inventory listener failed: {error}"),
            }
        };
        // On macOS an accepted socket does not wait, like its listener.
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .unwrap();
        let mut request = [0; 2048];
        let read = socket.read(&mut request).unwrap();
        assert!(std::str::from_utf8(&request[..read])
            .unwrap()
            .contains("/v1/models"));
        let body = serde_json::json!({"data": [{"id": served_response}]}).to_string();
        write!(
            socket,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .unwrap();
    });
    let automatic = resolve_model(root, None).unwrap();
    server.join().unwrap();
    assert_eq!(automatic.provider, "ollama");
    assert_eq!(automatic.model_id, served);
    assert_ne!(automatic.model_id, explicit.model_id);
}

#[test]
fn automatic_execution_does_not_treat_an_unavailable_recommendation_as_installed() {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let env = crate::test_env::EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG",
        "HARN_LLM_PROVIDER",
        "HARN_LLM_MODEL",
        "BURIN_LOCAL_INVENTORY_TEST_URL",
    ]);
    env.remove("HARN_LLM_PROVIDER");
    env.remove("HARN_LLM_MODEL");
    let project = tempfile::tempdir().unwrap();
    crate::workspace_trust::declare_trusted_for_run(&project.path().to_string_lossy());
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    env.set(
        "BURIN_LOCAL_INVENTORY_TEST_URL",
        format!("http://{}", listener.local_addr().unwrap()),
    );
    let mut raw: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .unwrap();
    raw["providers"]
        .as_array_mut()
        .unwrap()
        .retain(|provider| provider["id"] == "ollama");
    raw["variants"] = serde_json::json!([]);
    raw["providers"][0]["endpoint"]["base_url_env"] =
        serde_json::json!("BURIN_LOCAL_INVENTORY_TEST_URL");
    let catalog: ProviderCatalog = serde_json::from_value(raw.clone()).unwrap();
    let preferred = catalog.default_model().unwrap();
    let path = crate::paths::project_provider_catalog_path(project.path().to_str().unwrap());
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, raw.to_string()).unwrap();
    let server = std::thread::spawn(move || {
        listener.set_nonblocking(true).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let (mut socket, _) = loop {
            match listener.accept() {
                Ok(connection) => break connection,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    assert!(
                        std::time::Instant::now() < deadline,
                        "inventory was never requested"
                    );
                    std::thread::sleep(std::time::Duration::from_millis(10));
                }
                Err(error) => panic!("inventory listener failed: {error}"),
            }
        };
        // On macOS an accepted socket does not wait, like its listener.
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(std::time::Duration::from_secs(5)))
            .unwrap();
        let mut request = [0; 2048];
        let read = socket.read(&mut request).unwrap();
        assert!(std::str::from_utf8(&request[..read])
            .unwrap()
            .contains("/v1/models"));
        let body = r#"{"data":[]}"#;
        write!(
            socket,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            body.len(),
            body
        )
        .unwrap();
    });
    let root = project.path().to_str().unwrap();
    let error = resolve_model(root, None).unwrap_err();
    server.join().unwrap();
    assert_eq!(error.code(), "model_automatic_unavailable");
    assert!(error.to_string().contains("--model"));
    // An unreachable runtime is unmeasured, and is not proof of installation.
    env.set("BURIN_LOCAL_INVENTORY_TEST_URL", "http://127.0.0.1:0");
    assert_eq!(
        resolve_model(root, None).unwrap_err().code(),
        "model_automatic_unavailable"
    );
    assert_eq!(
        resolve_model(root, Some(&format!("ollama:{}", preferred.model_id)))
            .unwrap()
            .model_id,
        preferred.model_id
    );
}

#[derive(Deserialize)]
struct Fixture {
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    provider: Option<String>,
    served: Option<Vec<String>>,
    expected: String,
}

#[test]
fn local_defaults_follow_shared_ide_inventory_contract() {
    let catalog: ProviderCatalog = serde_json::from_str(include_str!(
        "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
    ))
    .expect("canonical catalog must decode");
    let preferred = catalog.default_variant(DEFAULT_LOCAL_VARIANT).unwrap();
    let qc = catalog
        .default_model_for_provider(&preferred.provider)
        .unwrap();
    assert_ne!(
        preferred.model_id, qc.model_id,
        "variant/QC control must differ"
    );
    let other = catalog
        .providers
        .iter()
        .filter(|provider| {
            provider.id != preferred.provider
                && matches!(provider.classification, ProviderClassification::Local)
        })
        .filter_map(|provider| catalog.default_model_for_provider(&provider.id))
        .min_by(|left, right| left.provider.cmp(&right.provider))
        .expect("another catalog local runtime has a QC default");
    let untagged = catalog
        .models
        .iter()
        .find(|model| {
            model.provider == preferred.provider
                && !model.id.contains(':')
                && require_active_model(model, &model.id).is_ok()
        })
        .expect("catalog contains an active untagged local model");
    let resolve = |role: &str| match role {
        "preferred" => preferred.model_id.clone(),
        "qc" => qc.model_id.clone(),
        "other-qc" => other.model_id.clone(),
        "other-qc:latest" => format!("{}:latest", other.model_id),
        "untagged" => untagged.id.clone(),
        "untagged:latest" => format!("{}:latest", untagged.id),
        "preferred-other" => format!("{}-other", preferred.model_id),
        other => other.to_owned(),
    };
    let fixture: Fixture = serde_json::from_str(include_str!(
        "../../../../spec/local-model-default-cases.json"
    ))
    .unwrap();
    assert_eq!(fixture.cases.len(), 9);
    let provider_of = |role: Option<&str>| match role {
        Some("other" | "other-qc") => &other.provider,
        _ => &preferred.provider,
    };
    for case in fixture.cases {
        let provider = provider_of(case.provider.as_deref());
        let inventory = LocalModelInventory::new(
            case.served
                .map(|models| {
                    BTreeMap::from([(
                        provider.clone(),
                        models.iter().map(|model| resolve(model)).collect(),
                    )])
                })
                .unwrap_or_default(),
        );
        let selected = catalog.default_local_model(&inventory).unwrap();
        assert_eq!(
            &selected.provider,
            provider_of(Some(&case.expected)),
            "{}",
            case.name
        );
        assert_eq!(selected.model_id, resolve(&case.expected), "{}", case.name);
    }
}
