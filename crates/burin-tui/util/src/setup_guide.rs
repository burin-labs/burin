//! First-run provider/model setup guidance for the Rust TUI.
//!
//! Harn owns the provider catalog and provider quirks. This module only
//! projects the catalog into a user-facing setup checklist, plus a tiny
//! per-user dismissal bit.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::format::compact_count;
use crate::model_catalog::{CatalogModel, CatalogVariant, ProviderCatalog, DEFAULT_LOCAL_VARIANT};
use crate::paths::{config_dir, resolve_provider_catalog_path};
use crate::provider_env;

const CONFIG_FILE: &str = "tui-setup.json";
const CONFIG_VERSION: u32 = 1;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct SetupGuide {
    pub catalog_loaded: bool,
    pub catalog_path: PathBuf,
    pub project_dotenv_path: PathBuf,
    pub user_dotenv_path: Option<PathBuf>,
    pub dismissed: bool,
    pub active_model: Option<SetupGuideModel>,
    pub local_model: Option<SetupGuideModel>,
}

/// The provider/model the session has actually selected, passed in rather than
/// read back from `HARN_LLM_PROVIDER`/`HARN_LLM_MODEL`.
///
/// That pair is an export for the runtime child, written at the process
/// boundary once the host has resolved a selection. A host reading it back is
/// reading its own write through process-global mutable state with no owner,
/// which is what made an unrelated sibling test able to change this guide's
/// answer (bc#8870). The selection already exists as typed session state, so
/// the guide takes it as an argument and the environment keeps one direction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveSelection {
    pub provider: String,
    pub model_id: String,
}

impl ActiveSelection {
    /// A selection only when both halves are present; a half-filled pair names
    /// no model, so the guide falls through to the catalog default exactly as
    /// it did for a half-written environment pin.
    pub fn new(provider: &str, model_id: &str) -> Option<Self> {
        let provider = provider.trim();
        let model_id = model_id.trim();
        if provider.is_empty() || model_id.is_empty() {
            return None;
        }
        Some(Self {
            provider: provider.to_string(),
            model_id: model_id.to_string(),
        })
    }
}

impl SetupGuide {
    /// Build the checklist for `project_root`.
    ///
    /// `selected` is the session's live model selection, or `None` before one
    /// has been made — then the catalog's own default answers.
    pub fn load(project_root: &str, selected: Option<&ActiveSelection>) -> Self {
        let catalog_path = resolve_provider_catalog_path(project_root);
        let project_dotenv_path = Path::new(project_root).join(".env");
        let user_dotenv_path = config_dir().map(|dir| dir.join(".env"));
        let dismissed = is_dismissed();
        let Some(catalog) = ProviderCatalog::load(&catalog_path) else {
            return Self {
                catalog_path,
                project_dotenv_path,
                user_dotenv_path,
                dismissed,
                ..Self::default()
            };
        };

        let active_model = active_model(project_root, &catalog, selected);
        let local_model = local_model(project_root, &catalog);
        Self {
            catalog_loaded: true,
            catalog_path,
            project_dotenv_path,
            user_dotenv_path,
            dismissed,
            active_model,
            local_model,
        }
    }

    pub fn missing_runtime_key(&self) -> bool {
        self.active_model
            .as_ref()
            .map(SetupGuideModel::missing_runtime_key)
            .unwrap_or(false)
    }

    /// Provider that can be sent to the TUI's hidden `/keys set` flow.
    pub fn missing_key_provider(&self) -> Option<&str> {
        self.active_model
            .as_ref()
            .filter(|model| model.missing_runtime_key())
            .map(|model| model.provider.as_str())
    }

    /// Record a credential supplied by the native host's durable store.
    pub fn mark_stored_provider_key(&mut self, provider: &str) {
        for model in [&mut self.active_model, &mut self.local_model]
            .into_iter()
            .flatten()
            .filter(|model| model.provider == provider)
        {
            model.stored_key_present = true;
            model.dotenv_key_path = None;
        }
    }

    pub fn should_auto_open(&self) -> bool {
        !self.dismissed && self.missing_runtime_key()
    }

    pub fn status_text(&self) -> String {
        let mut lines = Vec::new();
        if self.catalog_loaded {
            lines.push(format!(
                "Catalog: Harn provider catalog ({})",
                self.catalog_path.display()
            ));
        } else {
            lines.push(format!(
                "Catalog: not found at {}",
                self.catalog_path.display()
            ));
        }
        if let Some(model) = &self.active_model {
            lines.push(format!("Default model: {}", model.summary()));
            lines.push(format!("Runtime key: {}", model.key_status()));
        } else {
            lines.push("Default model: unavailable".to_string());
        }
        if let Some(local) = &self.local_model {
            lines.push(format!("Local fallback: {}", local.summary()));
        }
        lines.push("Remote setup:".to_string());
        lines.extend(
            self.remote_setup_steps()
                .into_iter()
                .map(|step| format!("  - {step}")),
        );
        lines.push("Local setup:".to_string());
        lines.extend(
            self.local_setup_steps()
                .into_iter()
                .map(|step| format!("  - {step}")),
        );
        lines.push(format!(
            "First-run guide: {}",
            if self.dismissed {
                "dismissed"
            } else {
                "will show when setup is incomplete"
            }
        ));
        lines.join("\n")
    }

    /// The short first-run path. Keep implementation details in
    /// [`Self::status_text`]; the overlay is a starting point, not a catalog
    /// dump.
    pub fn first_run_steps(&self) -> Vec<String> {
        let Some(active) = &self.active_model else {
            return vec![
                "1. Run /model to choose where Burin should run tasks.".to_string(),
                "2. Type a task in the prompt.".to_string(),
                "3. Press Enter to start.".to_string(),
            ];
        };

        if active.missing_runtime_key() {
            // Name the provider once, as the *selected* one rather than a
            // requirement, and put changing it on the same screen. The catalog
            // still owns which provider this is; only the framing is ours.
            return vec![
                format!(
                    "1. Press k to add an API key for the selected provider ({}). Input stays hidden.",
                    active.provider_name
                ),
                format!(
                    "2. Want a different provider or a local model? Run /model, or /keys set {}.",
                    active.provider
                ),
                "3. After storing the key, type a task and press Enter.".to_string(),
            ];
        }

        vec![
            format!("1. {} is ready.", active.provider_name),
            "2. Type a task in the prompt.".to_string(),
            "3. Press Enter to start.".to_string(),
        ]
    }

    pub fn remote_setup_steps(&self) -> Vec<String> {
        let Some(active) = &self.active_model else {
            return vec![
                "Catalog default is unavailable; open /model after catalog setup.".to_string(),
            ];
        };
        if !active.auth_required {
            return vec![format!(
                "{} does not require a runtime API key.",
                active.provider_name
            )];
        }
        let env_label = active.env_label();
        if active.process_key_present {
            return vec![format!(
                "{env_label} is already available to this TUI process."
            )];
        }
        if let Some(path) = &active.dotenv_key_path {
            return vec![format!(
                "{env_label} is already available from {}.",
                path.display()
            )];
        }

        let mut steps = vec![format!(
            "In Burin: run /keys set {}; input stays hidden and the key is available right away.",
            active.provider
        )];
        steps.push(format!(
            "Project .env: add {env_label}=... to {}.",
            self.project_dotenv_path.display()
        ));
        if let Some(path) = &self.user_dotenv_path {
            steps.push(format!(
                "Machine-wide .env: add {env_label}=... to {}.",
                path.display()
            ));
        }
        steps.push(format!(
            "Or export {env_label}=... before launch; only provider-declared keys load."
        ));
        steps
    }

    pub fn local_setup_steps(&self) -> Vec<String> {
        let Some(local) = &self.local_model else {
            return vec!["No local fallback is present in the provider catalog.".to_string()];
        };
        match local.provider.as_str() {
            "ollama" => vec![
                // The model id is the catalog's local default, not a
                // recommendation Burin is wedded to — say so, so the command
                // stays copy-pasteable without reading as an endorsement.
                format!(
                    "Install/start Ollama, then pull the catalog's local default: ollama pull {}",
                    local.model_id
                ),
                "Select it with /model local, or browse others with /model.".to_string(),
            ],
            "llamacpp" => vec![
                "Start the Harn-managed llama.cpp server for the listed model.".to_string(),
                "Select it with /model local.".to_string(),
            ],
            "local" => vec![
                "Start the local OpenAI-compatible server advertised by the catalog.".to_string(),
                "Select it with /model local.".to_string(),
            ],
            _ => vec![format!(
                "Prepare {} for {}, then select it with /model local.",
                local.provider_name, local.model_id
            )],
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct SetupGuideModel {
    pub selector: String,
    pub label: String,
    pub provider: String,
    pub provider_name: String,
    pub model_id: String,
    pub model_name: Option<String>,
    pub tool_format: Option<String>,
    pub context_label: Option<String>,
    pub price_label: Option<String>,
    pub auth_required: bool,
    pub auth_env_vars: Vec<String>,
    pub process_key_present: bool,
    pub stored_key_present: bool,
    pub dotenv_key_path: Option<PathBuf>,
}

impl SetupGuideModel {
    pub fn missing_runtime_key(&self) -> bool {
        self.auth_required
            && !self.process_key_present
            && !self.stored_key_present
            && self.dotenv_key_path.is_none()
    }

    pub fn summary(&self) -> String {
        let model_name = self
            .model_name
            .as_deref()
            .filter(|name| *name != self.model_id)
            .map(|name| format!(" ({name})"))
            .unwrap_or_default();
        format!(
            "{} -> {}/{}{}",
            self.label, self.provider, self.model_id, model_name
        )
    }

    pub fn key_status(&self) -> String {
        if !self.auth_required {
            return "not required".to_string();
        }
        if self.process_key_present {
            return format!("found {}", self.env_label());
        }
        if self.stored_key_present {
            return "stored in Burin".to_string();
        }
        if let Some(path) = &self.dotenv_key_path {
            return format!(
                "missing from process env; {} is present in {}",
                self.env_label(),
                path.display()
            );
        }
        format!("missing {}", self.env_label())
    }

    pub fn env_label(&self) -> String {
        match self.auth_env_vars.as_slice() {
            [] => "provider API key".to_string(),
            [one] => one.clone(),
            many => many.join(" or "),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, Deserialize, Serialize)]
struct SetupGuideConfig {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    dismissed: bool,
}

pub fn setup_config_path() -> Option<PathBuf> {
    config_dir().map(|dir| dir.join(CONFIG_FILE))
}

pub fn is_dismissed() -> bool {
    let Some(path) = setup_config_path() else {
        return false;
    };
    let Ok(text) = std::fs::read_to_string(path) else {
        return false;
    };
    serde_json::from_str::<SetupGuideConfig>(&text)
        .map(|config| config.dismissed)
        .unwrap_or(false)
}

pub fn dismiss() -> Result<PathBuf, String> {
    let path = setup_config_path()
        .ok_or_else(|| "Cannot resolve the Burin config directory for setup state.".to_string())?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|error| format!("failed to create {}: {error}", parent.display()))?;
    }
    let config = SetupGuideConfig {
        version: CONFIG_VERSION,
        dismissed: true,
    };
    let text = serde_json::to_string_pretty(&config)
        .map_err(|error| format!("failed to serialize setup state: {error}"))?;
    std::fs::write(&path, format!("{text}\n"))
        .map_err(|error| format!("failed to write {}: {error}", path.display()))?;
    Ok(path)
}

pub fn reset_dismissal() -> Result<Option<PathBuf>, String> {
    let Some(path) = setup_config_path() else {
        return Ok(None);
    };
    if path.exists() {
        std::fs::remove_file(&path)
            .map_err(|error| format!("failed to remove {}: {error}", path.display()))?;
        Ok(Some(path))
    } else {
        Ok(None)
    }
}

fn active_model(
    project_root: &str,
    catalog: &ProviderCatalog,
    selected: Option<&ActiveSelection>,
) -> Option<SetupGuideModel> {
    if let Some(selection) = selected {
        return setup_model_from_parts(
            project_root,
            catalog,
            "selected",
            "Selected model",
            &selection.provider,
            &selection.model_id,
        );
    }

    catalog
        .automatic_variant()
        .and_then(|variant| setup_model_from_variant(project_root, catalog, &variant.id))
        .or_else(|| setup_model_from_variant(project_root, catalog, DEFAULT_LOCAL_VARIANT))
        .or_else(|| local_model(project_root, catalog))
}

fn local_model(project_root: &str, catalog: &ProviderCatalog) -> Option<SetupGuideModel> {
    setup_model_from_variant(project_root, catalog, DEFAULT_LOCAL_VARIANT).or_else(|| {
        catalog
            .providers
            .iter()
            .find(|provider| {
                matches!(
                    provider.classification,
                    crate::model_catalog::ProviderClassification::Local
                )
            })
            .and_then(|provider| {
                catalog.qc_defaults.get(&provider.id).and_then(|model_id| {
                    setup_model_from_parts(
                        project_root,
                        catalog,
                        "local",
                        "Local default",
                        &provider.id,
                        model_id,
                    )
                })
            })
    })
}

fn setup_model_from_variant(
    project_root: &str,
    catalog: &ProviderCatalog,
    variant_id: &str,
) -> Option<SetupGuideModel> {
    let variant = catalog
        .variants
        .iter()
        .find(|variant| variant.id == variant_id)?;
    setup_model_from_variant_entry(project_root, catalog, variant)
}

fn setup_model_from_variant_entry(
    project_root: &str,
    catalog: &ProviderCatalog,
    variant: &CatalogVariant,
) -> Option<SetupGuideModel> {
    setup_model_from_parts(
        project_root,
        catalog,
        &variant.id,
        &variant.label,
        &variant.provider,
        &variant.model_id,
    )
}

fn setup_model_from_parts(
    project_root: &str,
    catalog: &ProviderCatalog,
    selector: &str,
    label: &str,
    provider_id: &str,
    model_id: &str,
) -> Option<SetupGuideModel> {
    let provider = catalog
        .providers
        .iter()
        .find(|provider| provider.id == provider_id);
    let model = catalog
        .models
        .iter()
        .find(|model| model.provider == provider_id && model.id == model_id);
    let provider_name = provider
        .map(|provider| provider.display_name.clone())
        .unwrap_or_else(|| provider_id.to_string());
    let auth = provider.map(|provider| &provider.auth);
    let auth_required = auth.map(|auth| auth.required).unwrap_or(false);
    let auth_env_vars = auth.map(|auth| auth.env.clone()).unwrap_or_default();
    let process_key_present = auth_env_vars.iter().any(|name| {
        std::env::var(name)
            .ok()
            .map(|value| !value.trim().is_empty())
            .unwrap_or(false)
    });
    let dotenv_key_path = if auth_required && !process_key_present {
        provider_env::dotenv_path_with_any_key(project_root, &auth_env_vars)
    } else {
        None
    };

    Some(SetupGuideModel {
        selector: selector.to_string(),
        label: label.to_string(),
        provider: provider_id.to_string(),
        provider_name,
        model_id: model_id.to_string(),
        model_name: model.map(|model| model.name.clone()),
        tool_format: model
            .map(|model| &model.tool_support)
            .and_then(|tools| tools.preferred_format.clone()),
        context_label: model.and_then(context_label),
        price_label: model.and_then(price_label),
        auth_required,
        auth_env_vars,
        process_key_present,
        stored_key_present: false,
        dotenv_key_path,
    })
}

fn context_label(model: &CatalogModel) -> Option<String> {
    let provider_window = model.context_window;
    match model.runtime_context_window {
        Some(runtime_window) if runtime_window != provider_window => Some(format!(
            "{} runtime / {} provider",
            compact_count(runtime_window),
            compact_count(provider_window)
        )),
        _ => Some(compact_count(provider_window)),
    }
}

fn price_label(model: &CatalogModel) -> Option<String> {
    let pricing = model.pricing.as_ref()?;
    Some(format!(
        "${} in / ${} out per Mtok",
        trim_price(pricing.input_per_mtok),
        trim_price(pricing.output_per_mtok)
    ))
}

fn trim_price(value: f64) -> String {
    let mut text = format!("{value:.4}");
    while text.contains('.') && text.ends_with('0') {
        text.pop();
    }
    if text.ends_with('.') {
        text.pop();
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;

    fn write_catalog(dir: &tempfile::TempDir) -> PathBuf {
        let path = dir.path().join("provider-catalog.json");
        std::fs::write(
            &path,
            serde_json::to_string(
                &crate::model_catalog::model_catalog_test_fixtures::fixture_catalog(
                    r#"{
  "providers": [
    {
      "id": "openrouter",
      "display_name": "OpenRouter",
      "classification": "hosted",
      "auth": { "required": true, "env": ["OPENROUTER_API_KEY"] }
    },
    {
      "id": "ollama",
      "display_name": "Ollama",
      "classification": "local",
      "auth": { "required": false, "env": [] }
    }
  ],
  "models": [
    {
      "provider": "openrouter",
      "id": "qwen/qwen3.6-flash",
      "name": "Qwen3.6 Flash",
      "context_window": 1000000,
      "tool_support": { "preferred_format": "native" },
      "pricing": { "input_per_mtok": 0.1875, "output_per_mtok": 1.125 }
    },
    {
      "provider": "ollama",
      "id": "gemma4:31b-nvfp4",
      "name": "Gemma 4 31B",
      "context_window": 128000,
      "tool_support": { "preferred_format": "text" }
    }
  ],
  "variants": [
    {
      "id": "balanced",
      "label": "Balanced",
      "description": "Hosted default",
      "provider": "openrouter",
      "model_id": "qwen/qwen3.6-flash",
      "automatic_eligibility": {
        "schema": "harn.automatic_model_eligibility.v1",
        "decision": "eligible",
        "receipts": [
          {
            "kind": "tool_call_fidelity",
            "source": "setup-guide-fixture",
            "observed_at": "2026-08-08",
            "harn_version": "v0.10.65",
            "passed": 3,
            "trials": 3
          },
          {
            "kind": "provider_health",
            "source": "setup-guide-fixture",
            "observed_at": "2026-08-08",
            "harn_version": "v0.10.65",
            "passed": 3,
            "trials": 3
          }
        ]
      }
    },
    {
      "id": "local",
      "label": "Local",
      "description": "Local fallback",
      "provider": "ollama",
      "model_id": "gemma4:31b-nvfp4"
    }
  ],
  "qc_defaults": { "ollama": "gemma4:31b-nvfp4" }
}"#,
                )
                .unwrap(),
            )
            .unwrap(),
        )
        .unwrap();
        path
    }

    #[test]
    fn missing_process_key_opens_setup_for_hosted_default() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = write_catalog(&dir);
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("config"));

        let mut guide = SetupGuide::load(dir.path().to_str().unwrap(), None);

        assert!(guide.catalog_loaded);
        assert!(guide.missing_runtime_key());
        assert!(guide.should_auto_open());
        assert_eq!(guide.missing_key_provider(), Some("openrouter"));
        assert!(guide
            .first_run_steps()
            .iter()
            .any(|step| step.contains("Press k") && step.contains("Input stays hidden")));
        assert!(guide
            .first_run_steps()
            .iter()
            .any(|step| step.contains("/keys set openrouter")));
        assert!(!guide
            .first_run_steps()
            .iter()
            .any(|step| step.contains("reopen")));
        assert!(guide
            .remote_setup_steps()
            .iter()
            .any(|step| step.contains("/keys set openrouter")));
        assert!(guide
            .remote_setup_steps()
            .iter()
            .any(|step| step.contains(".env") && step.contains("OPENROUTER_API_KEY")));
        assert!(guide
            .local_setup_steps()
            .iter()
            .any(|step| step.contains("ollama pull gemma4:31b-nvfp4")));
        guide.mark_stored_provider_key("openrouter");
        assert!(!guide.missing_runtime_key());
        assert_eq!(guide.missing_key_provider(), None);
        assert_eq!(
            guide.active_model.as_ref().unwrap().key_status(),
            "stored in Burin"
        );
        let active = guide.active_model.unwrap();
        assert_eq!(active.provider, "openrouter");
        assert_eq!(active.tool_format.as_deref(), Some("native"));
        assert_eq!(
            active.price_label.as_deref(),
            Some("$0.1875 in / $1.125 out per Mtok")
        );
    }

    #[test]
    fn process_key_satisfies_hosted_default() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = write_catalog(&dir);
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("config"));
        std::env::set_var("OPENROUTER_API_KEY", "test-key");

        let guide = SetupGuide::load(dir.path().to_str().unwrap(), None);

        assert!(!guide.missing_runtime_key());
        assert_eq!(guide.missing_key_provider(), None);
        assert!(!guide.should_auto_open());
        assert_eq!(
            guide.active_model.unwrap().key_status(),
            "found OPENROUTER_API_KEY"
        );
    }

    #[test]
    fn dotenv_key_satisfies_hosted_default() {
        let dir = tempfile::tempdir().unwrap();
        crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
        let catalog = write_catalog(&dir);
        std::fs::write(dir.path().join(".env"), "OPENROUTER_API_KEY=from-dotenv\n").unwrap();
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("config"));

        let guide = SetupGuide::load(dir.path().to_str().unwrap(), None);
        let active = guide.active_model.as_ref().unwrap();

        assert!(!active.missing_runtime_key());
        assert!(!guide.should_auto_open());
        assert_eq!(active.dotenv_key_path, Some(dir.path().join(".env")));
        assert!(active.key_status().contains("is present in"));
        assert!(guide.remote_setup_steps()[0].contains("is already available from"));
        assert!(std::env::var_os("OPENROUTER_API_KEY").is_none());

        let keyless_project = tempfile::tempdir().unwrap();
        let keyless_guide = SetupGuide::load(keyless_project.path().to_str().unwrap(), None);
        assert!(keyless_guide.missing_runtime_key());
        assert!(keyless_guide.should_auto_open());
    }

    /// A key present ONLY at the user-scope fallback (`~/.burin/.env`, keyed
    /// here by `BURIN_TUI_CONFIG_DIR`) must satisfy the guide: nothing is
    /// exported and the project has no `.env`, so the user-scope level is the
    /// only one that can supply it. If this ever regresses, the first-run
    /// overlay reappears for a user who configured Burin machine-wide (#6312).
    #[test]
    fn user_scope_dotenv_satisfies_hosted_default() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = write_catalog(&dir);
        let config = dir.path().join("config");
        std::fs::create_dir_all(&config).unwrap();
        std::fs::write(config.join(".env"), "OPENROUTER_API_KEY=from-user-scope\n").unwrap();
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", &config);
        // The project root is a scratch dir with no `.env`, mirroring the
        // temp-worktree run that reported the defect.
        std::env::set_var("HARN_PROJECT_ROOT", dir.path());

        let guide = SetupGuide::load(dir.path().to_str().unwrap(), None);

        assert!(!guide.missing_runtime_key());
        assert!(!guide.should_auto_open());
        assert_eq!(guide.missing_key_provider(), None);
    }

    /// The other side of the falsifier: with an isolated config dir and no key
    /// at any level, the guide must report the key missing. Together with
    /// [`user_scope_dotenv_satisfies_hosted_default`] this pins both outcomes,
    /// so a future change cannot make suppression unconditional in either
    /// direction.
    #[test]
    fn isolated_config_without_any_key_reports_missing() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = write_catalog(&dir);
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "BURIN_EVAL_ENV_FILE",
            "BURIN_EVAL_DOTENV_PATH",
            "HARN_PROJECT_ROOT",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("isolated-config"));
        std::env::set_var("HARN_PROJECT_ROOT", dir.path());

        let guide = SetupGuide::load(dir.path().to_str().unwrap(), None);

        assert!(guide.missing_runtime_key());
        assert!(guide.should_auto_open());
        assert_eq!(guide.missing_key_provider(), Some("openrouter"));
    }

    #[test]
    fn dismissal_persists_and_resets() {
        let dir = tempfile::tempdir().unwrap();
        let _env = EnvGuard::new(&["BURIN_TUI_CONFIG_DIR"]);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path());

        assert!(!is_dismissed());
        let path = dismiss().unwrap();
        assert_eq!(path, dir.path().join(CONFIG_FILE));
        assert!(is_dismissed());
        assert_eq!(reset_dismissal().unwrap(), Some(path));
        assert!(!is_dismissed());
    }

    /// The guide follows the selection it is handed, and an `HARN_LLM_*` pair
    /// naming a different model does not move it.
    ///
    /// The positive control distinguishes typed selection from the catalog
    /// default; the conflicting environment distinguishes it from ambient state.
    #[test]
    fn the_guide_follows_the_selection_it_is_handed_not_the_environment() {
        let dir = tempfile::tempdir().unwrap();
        let catalog = write_catalog(&dir);
        let _env = EnvGuard::new(&[
            "BURIN_PROVIDER_CATALOG_PATH",
            "BURIN_TUI_CONFIG_DIR",
            "HARN_LLM_PROVIDER",
            "HARN_LLM_MODEL",
            "OPENROUTER_API_KEY",
        ]);
        std::env::set_var("BURIN_PROVIDER_CATALOG_PATH", &catalog);
        std::env::set_var("BURIN_TUI_CONFIG_DIR", dir.path().join("config"));
        // The environment names the hosted route; every selection below names
        // the local one, so the two sources can never be confused.
        std::env::set_var("HARN_LLM_PROVIDER", "openrouter");
        std::env::set_var("HARN_LLM_MODEL", "qwen/qwen3.6-flash");

        let selection = ActiveSelection::new("ollama", "gemma4:31b-nvfp4").expect("a full pair");
        let guide = SetupGuide::load(dir.path().to_str().unwrap(), Some(&selection));
        let active = guide.active_model.as_ref().expect("selected model");

        assert_eq!(active.provider, "ollama");
        assert_eq!(active.model_id, "gemma4:31b-nvfp4");
        assert!(!guide.missing_runtime_key());

        // With no selection the catalog default answers, still not the pair.
        let unselected = SetupGuide::load(dir.path().to_str().unwrap(), None);
        let active = unselected.active_model.as_ref().expect("default model");
        assert_eq!(active.provider, "openrouter");
        assert_eq!(active.selector, "balanced");
    }

    /// A half-filled pair names no model, so it is not a selection.
    #[test]
    fn a_half_filled_selection_is_not_a_selection() {
        assert_eq!(ActiveSelection::new("ollama", "   "), None);
        assert_eq!(ActiveSelection::new("", "gemma4:31b-nvfp4"), None);
        assert_eq!(
            ActiveSelection::new(" ollama ", " gemma4:31b-nvfp4 "),
            Some(ActiveSelection {
                provider: "ollama".to_string(),
                model_id: "gemma4:31b-nvfp4".to_string(),
            })
        );
    }
}
