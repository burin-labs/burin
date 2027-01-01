//! Keyless startup uses catalog selection and Harn's existing recorded replay.

use std::path::PathBuf;

use anyhow::{anyhow, Context, Result};
use burin_tui_util::model_catalog::{LocalModelInventory, ProviderCatalog, ResolvedModel};

pub const DEMO_PROMPT: &str = include_str!(
    "../../../../Sources/BurinCore/Resources/pipelines/infra/offline-demo.harn.prompt"
);
const DEMO_REPLAY: &str =
    include_str!("../../../../Sources/BurinCore/Resources/pipelines/infra/offline-demo.jsonl");
const DEMO_VERIFIER: &str = include_str!(
    "../../../../Sources/BurinCore/Resources/pipelines/infra/offline-demo-verifier.harn"
);
const DEMO_README: &str =
    "# Burin Demo Project\n\nA sample file for Burin's recorded offline example.\n";
pub const DEMO_NOTICE: &str = "To ask your own question, add a provider key with /keys. Or press Enter to try the recorded sample, which changes only its sample folder.";

/// The one fixed example is the only prompt recorded in this session. Keeping
/// that boundary at submission prevents replay from pretending to answer work.
#[derive(Debug)]
pub struct OfflineDemo {
    pub root: PathBuf,
    submitted: bool,
}

impl OfflineDemo {
    pub fn replay_path(&self) -> PathBuf {
        self.root.join("demo.jsonl")
    }

    pub fn allows_prompt(&self, text: &str, block_count: usize) -> bool {
        !self.submitted && text.trim() == DEMO_PROMPT.trim() && block_count <= 1
    }

    pub fn mark_submitted(&mut self) {
        self.submitted = true;
    }
}

/// What automatic local startup settled on.
#[derive(Debug)]
pub enum LocalStartup {
    /// The recommended local model is installed and selected.
    Recommended,
    /// Another installed model is selected; the notice names the recommended
    /// one to pull.
    Installed { notice: String },
    /// Nothing supported is installed: the recorded offline demo.
    Demo(OfflineDemo),
    /// A measured unavailable local route has a keyed hosted alternative.
    Suggest { route: burin_host_core::ModelRoute },
    /// Nothing can answer yet, but the folder has a `.env` that waits for
    /// trust. The folder opens, so the person can be asked about it.
    AwaitsFolderKeys,
}

/// The notice for a session running an installed model that is not the
/// catalog's recommended local model, or `None` when it is that model.
pub fn recommended_local_notice(
    selected: &burin_tui_util::model_catalog::ResolvedModel,
    recommended: Option<&burin_tui_util::model_catalog::ResolvedModel>,
) -> Option<String> {
    let recommended = recommended?;
    if recommended.provider != selected.provider || recommended.model_id == selected.model_id {
        return None;
    }
    let pull = if recommended.provider == "ollama" {
        format!("run `ollama pull {}` to download it", recommended.model_id)
    } else {
        format!("install it in {} to use it", recommended.provider)
    };
    Some(burin_tui_util::localized_format!(
        "Using the installed {}. {} is the recommended local model; {pull}.",
        selected.model_id,
        recommended.model_id,
        pull = pull
    ))
}

/// Called before engine startup, only for a new automatic local session.
/// Explicit pins, resumed sessions and remote runtimes never enter this path.
pub fn configure(
    project_root: &str,
    durable: Option<&dyn burin_tui_util::provider_env::DurableCredentialSource>,
    hosted_credential: bool,
) -> Result<(ResolvedModel, LocalStartup)> {
    let catalog = ProviderCatalog::try_load_for_project(project_root)
        .map_err(|error| anyhow!("could not load the provider catalog: {error:?}"))?;
    let inventory = LocalModelInventory::probe(project_root, &catalog);
    let selected = catalog
        .default_local_model(&inventory)
        .ok_or_else(|| anyhow!("the provider catalog has no supported local model"))?;
    use burin_host_core::route_readiness::{RouteProbe, RouteReadinessState};
    use burin_tui_util::local_llama_server::{
        preflight_readiness, should_auto_start, LocalEndpointCheck,
    };
    let observed =
        match catalog.local_model_installed(&inventory, &selected.provider, &selected.model_id) {
            Some(true) => RouteProbe::Available,
            Some(false) => RouteProbe::Unavailable,
            // An explicitly enabled llama-server auto-start has not run yet.
            // Observing readiness must not start it or call it unavailable.
            None if selected.provider == "llamacpp"
                && should_auto_start(&|key| std::env::var(key).ok()) =>
            {
                RouteProbe::Unknown
            }
            None if hosted_credential => {
                match preflight_readiness(project_root, &selected.provider, &selected.model_id) {
                    Ok(LocalEndpointCheck::Verified(_)) => RouteProbe::Available,
                    Ok(LocalEndpointCheck::Skipped { .. } | LocalEndpointCheck::NotApplicable) => {
                        RouteProbe::Unknown
                    }
                    Err(_) => RouteProbe::Unavailable,
                }
            }
            None => RouteProbe::Unknown,
        };
    let readiness = catalog.route_readiness(project_root, &selected, true, observed, durable);
    if readiness.state != RouteReadinessState::Ready {
        if let Some(route) = readiness.suggestion {
            return Ok((selected, LocalStartup::Suggest { route }));
        }
        if burin_tui_util::provider_env::dotenv_awaits_trust(project_root) {
            return Ok((selected, LocalStartup::AwaitsFolderKeys));
        }
        return Ok((selected, LocalStartup::Demo(prepare_demo()?)));
    }
    let startup =
        match recommended_local_notice(&selected, catalog.recommended_local_model().as_ref()) {
            Some(notice) => LocalStartup::Installed { notice },
            None => LocalStartup::Recommended,
        };
    Ok((selected, startup))
}

fn prepare_demo() -> Result<OfflineDemo> {
    let parent = burin_tui_util::paths::burin_home()
        .ok_or_else(|| anyhow!("could not resolve the Burin home directory"))?
        .join("demo-projects");
    std::fs::create_dir_all(&parent).context("could not prepare the offline demo directory")?;
    // A fresh owned directory avoids overwriting a previous example or any
    // project files. Retain it after exit so the sample diff remains inspectable.
    let root = tempfile::Builder::new()
        .prefix("offline-")
        .tempdir_in(parent)?
        .keep();
    std::fs::write(root.join("README.md"), DEMO_README)?;
    std::fs::write(root.join("verify-README.harn"), DEMO_VERIFIER)?;
    let harn = burin_tui_util::harn_driver::find_pipeline_harn_binary(&root.to_string_lossy())?;
    if !harn.receives_provider_credentials() {
        return Err(anyhow!(
            "the offline sample requires Burin's bundled or operator-selected Harn"
        ));
    }
    let harn_entry = harn
        .path_without_env_in(&root.join(".harn-runner"))
        .context("could not prepare the offline sample verifier")?;
    let executable = harn_entry
        .to_str()
        .ok_or_else(|| anyhow!("the Harn path is not UTF-8"))?;
    // Bind one argv element as JSON; Windows paths, spaces and quotes never
    // pass through a platform shell.
    let replay = DEMO_REPLAY.replace(
        "\"__BURIN_DEMO_HARN__\"",
        &serde_json::to_string(executable)?,
    );
    std::fs::write(root.join("demo.jsonl"), replay)?;
    // Only this newly provisioned sample gets trust. The original project is
    // never passed to the trust writer, and normal tool approvals still apply.
    burin_tui_permissions::run_trust(
        &root.to_string_lossy(),
        &burin_tui_permissions::ActionArgs::default(),
    )
    .context("could not authorize the newly created offline sample workspace")?;
    Ok(OfflineDemo {
        root,
        submitted: false,
    })
}
