use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use anyhow::{anyhow, Context, Result};
use burin_tui_host::{BurinHostResponder, HostConfig};
use harn_serve::adapters::acp::{HostResponder as ServeHostResponder, HostResponderBinder};
use harn_serve::{
    AcpWebSocketServeOptions, ApiHttpServeOptions, ApiServer, ApiServerConfig, AuthPolicy,
    HttpTlsConfig,
};
use harn_vm::security::EnvironmentPolicyKind;
use serde_json::{json, Value};

use crate::{
    build_acp_server_config, EngineConfig, HostResponder, HostResponse, PreparedEngineLaunch,
};

/// Transport and invocation host settings; runtime authority comes from EngineConfig.
pub struct LocalAgentServerOptions {
    pub pipeline: PathBuf,
    pub bind: SocketAddr,
    pub transport: LocalAgentTransport,
    pub auth_policy: AuthPolicy,
    pub host_config: HostConfig,
}

/// The wire a local agent server speaks. Both answer host calls in-process.
pub enum LocalAgentTransport {
    AgentsApi {
        public_url: Option<String>,
    },
    /// A standard ACP editor names no environment policy, so the launcher states one.
    AcpWebSocket {
        path: String,
        session_environment: EnvironmentPolicyKind,
    },
}

struct BurinServeHostResponder(BurinHostResponder);

impl ServeHostResponder for BurinServeHostResponder {
    fn respond(&self, method: &str, params: &Value) -> Result<Value, harn_serve::AcpJsonRpcError> {
        match HostResponder::respond(&self.0, method, params) {
            HostResponse::Ok(value) => Ok(value),
            HostResponse::Err { code, message } => Err(harn_serve::AcpJsonRpcError {
                code,
                message,
                data: None,
            }),
        }
    }
}

/// One product host per session root: a session opened on another folder is
/// answered for that folder, never for the launch project.
struct BurinServeHostBinder {
    host_config: HostConfig,
    hosts: Mutex<HashMap<PathBuf, Arc<BurinServeHostResponder>>>,
}

impl BurinServeHostBinder {
    fn host(&self, session_root: &Path) -> Arc<BurinServeHostResponder> {
        self.hosts
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .entry(session_root.to_path_buf())
            .or_insert_with(|| {
                Arc::new(BurinServeHostResponder(BurinHostResponder::with_config(
                    session_root,
                    self.host_config.clone(),
                )))
            })
            .clone()
    }
}

impl HostResponderBinder for BurinServeHostBinder {
    fn bind(&self, session_root: &Path) -> Result<Arc<dyn ServeHostResponder>, String> {
        Ok(self.host(session_root))
    }
}

impl LocalAgentServerOptions {
    pub fn new(
        pipeline: PathBuf,
        bind: SocketAddr,
        transport: LocalAgentTransport,
        api_key: Option<String>,
    ) -> Self {
        let mut auth_policy = AuthPolicy::allow_all();
        if let Some(key) = api_key {
            auth_policy
                .methods
                .push(harn_serve::AuthMethodConfig::ApiKey(
                    harn_serve::ApiKeyAuthConfig {
                        keys: vec![harn_serve::ApiKeyEntry::new(key, Vec::<String>::new())],
                    },
                ));
        }
        Self {
            pipeline,
            bind,
            transport,
            auth_policy,
            host_config: HostConfig::default(),
        }
    }

    pub fn with_host_config(mut self, host_config: HostConfig) -> Self {
        self.host_config = host_config;
        self
    }
}

impl BurinServeHostResponder {
    fn self_check(&self) -> Result<()> {
        let capabilities = self
            .respond("host/capabilities", &json!({}))
            .map_err(|error| anyhow!(error.message))?;
        anyhow::ensure!(
            capabilities
                .as_object()
                .is_some_and(|value| !value.is_empty()),
            "local agent host capability manifest is absent"
        );
        let root = self
            .respond(
                "host/call",
                &json!({"name":"workspace.project_root", "args":{}}),
            )
            .map_err(|error| anyhow!(error.message))?;
        anyhow::ensure!(
            root.as_str() == self.0.project_root().to_str(),
            "local agent host workspace self-check failed"
        );
        Ok(())
    }
}

/// Serve through the same runtime configuration, credentials and host as the TUI.
/// Harn remains the permission-request owner on either transport.
pub fn run_local_agent_server(
    options: LocalAgentServerOptions,
    engine_config: EngineConfig,
) -> Result<()> {
    let project_root = engine_config.resolved_project_root();
    let prepared = PreparedEngineLaunch::capture(&engine_config, &project_root)?;
    let mut admitted = crate::run_authority::host_runtime_environment_names();
    admitted.extend(crate::provider_credentials::harn_provider_launch_env_keys());
    let in_process = crate::provider_credentials::harn_provider_in_process_env_keys()
        .into_iter()
        .collect::<Vec<_>>();
    let environment = prepared.declared_session_environment(&admitted, &in_process)?;
    let mock = engine_config.llm_mock.prepare()?;
    let worker = std::thread::Builder::new()
        .name("burin-local-agent-server".into())
        .stack_size(crate::HARN_ENGINE_THREAD_STACK_SIZE)
        .spawn(move || -> Result<()> {
            let PreparedEngineLaunch {
                project_root,
                launcher,
                provider_credentials,
                ..
            } = prepared;
            let binder = Arc::new(BurinServeHostBinder {
                host_config: options.host_config,
                hosts: Mutex::default(),
            });
            binder.host(&project_root).self_check()?;
            let acp = build_acp_server_config(
                Some(options.pipeline.to_string_lossy().into_owned()),
                engine_config,
                &project_root,
                provider_credentials,
                crate::inference_privacy::host_boundary()?,
                None,
                crate::transport::HarnLogs::Silenced,
            )?
            .with_launcher_environment(launcher)
            .with_host_responder(binder);
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .context("build local agent server runtime")?;
            mock.install_on_engine_thread();
            let tls = HttpTlsConfig::plain();
            runtime
                .block_on(async move {
                    match options.transport {
                        LocalAgentTransport::AgentsApi { public_url } => {
                            let mut config =
                                ApiServerConfig::for_pipeline(options.pipeline.to_string_lossy())
                                    .with_auth_policy(options.auth_policy)
                                    .with_session_environment(environment.policy);
                            config.acp = acp;
                            config.workspace_root = project_root;
                            Arc::new(ApiServer::new(config))
                                .run_http(ApiHttpServeOptions {
                                    bind: options.bind,
                                    public_url,
                                    tls,
                                })
                                .await
                        }
                        LocalAgentTransport::AcpWebSocket {
                            path,
                            session_environment,
                        } => {
                            let config = acp
                                .with_auth_policy(options.auth_policy)
                                .with_launcher_session_environment(session_environment);
                            harn_serve::run_acp_websocket_server(
                                config,
                                AcpWebSocketServeOptions {
                                    bind: options.bind,
                                    path,
                                    tls,
                                },
                            )
                            .await
                        }
                    }
                })
                .map_err(|error| anyhow!(error))
        })
        .context("start the local agent server runtime")?;
    worker
        .join()
        .map_err(|_| anyhow!("local agent server runtime panicked"))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn binder_answers_each_session_for_its_own_root() {
        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        let binder = BurinServeHostBinder {
            host_config: HostConfig::default(),
            hosts: Mutex::default(),
        };
        for root in [first.path(), second.path(), first.path()] {
            let host = binder.bind(root).unwrap();
            let answered = host
                .respond(
                    "host/call",
                    &json!({"name":"workspace.project_root", "args":{}}),
                )
                .unwrap();
            let expected = root.canonicalize().unwrap();
            assert_eq!(answered.as_str(), expected.to_str());
        }
        assert_eq!(
            binder.hosts.lock().unwrap().len(),
            2,
            "a root reuses its host"
        );
    }

    #[test]
    fn adapter_reaches_product_host_and_preserves_unsupported_refusal() {
        let project = tempfile::tempdir().unwrap();
        let responder = BurinServeHostResponder(BurinHostResponder::new(project.path()));
        responder.self_check().unwrap();
        let refusal = responder
            .respond("host/call", &json!({"name":"missing.operation", "args":{}}))
            .unwrap_err();
        assert_eq!(refusal.code, -32601);
        assert!(refusal.message.contains("missing.operation"));
        assert!(responder.respond("host/call", &json!({})).is_err());
        assert!(responder.respond("host/call", &json!({"name":17})).is_err());
    }
}
